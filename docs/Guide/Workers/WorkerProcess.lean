import VersoManual

open Verso.Genre Manual
open Verso.Code.External

set_option verso.exampleProject "examples"
set_option verso.exampleModule "GuideExamples.Workers"

#doc (Manual) "Run a Worker" =>
%%%
tag := "worker-process"
file := "worker-process"
htmlSplit := .never
%%%

# Create and run a Worker

A Worker is an executable of your package: its `main` calls `runWorker` with
the Worker's options and the Workflows and Activities it runs. The
{ref "quickstart"}[Quickstart]'s Worker is the smallest one:

```anchor worker (module := Worker)
/-- Polls the task queue `hello-temporal` and runs the workflow and the
activity, until stopped with Ctrl-C. -/
def main : IO Unit := do
  -- localhost:7233 unless TEMPORAL_ADDRESS (and TLS or an API key) are set,
  -- as for the `temporal` CLI.
  let connection ← ConnectionOptions.fromEnv
  IO.println "Worker started on task queue hello-temporal; Ctrl-C to stop."
  runWorker { connection, taskQueue := "hello-temporal" } #[greeting] #[composeGreeting]
```

Executables that import `Temporal` link the SDK's Rust bridge; Lake builds
and links it, so the package needs no link options of its own. The Worker
runs Workflow tasks on its main thread and each Activity on a thread of its
own.

# Register Workflows and Activities

All Workers that poll a Task Queue must register the same Workflows and
Activities. A Worker that gets a task for a type it does not know fails the
task, and Temporal retries it, possibly on the same Worker.

```anchor register
/-- Every worker on a task queue registers the same workflows and
activities: a task for a type the worker does not know fails. -/
def workflows : Array Workflow := #[greeting]
def activities : Array Activity := #[composeGreeting]
```

# Configure Worker options

`WorkerOptions` has the Task Queue and the connection, and these options:

```anchor options
/-- A worker with its options spelled out. -/
def runTuned : IO Unit := do
  runWorker
    { connection := "localhost:7233"     -- or `← ConnectionOptions.fromEnv`
      taskQueue := "hello-temporal"
      identity := "hello-worker-1"
      maxCachedWorkflows := 500           -- runs kept in memory between tasks
      maxConcurrentActivities := 20       -- activities at once, each on its own thread
      verbose := true }                   -- print each activation to stderr
    workflows activities
```

* `maxCachedWorkflows` (default 1000): Workflow runs kept in memory between
  their tasks. A run that is not cached is replayed from its history on its
  next task.
* `maxConcurrentActivities` (default 100): Activities the Worker runs at the
  same time.
* `identity`: the Worker's name in the Event History and the Web UI.
* The field `«namespace»`: the Namespace, `default` unless set.
* `codecs`: payload codecs such as encryption, the same chain as the Clients'.

See Temporal's [Worker performance](https://docs.temporal.io/develop/worker-performance)
for tuning.

# Connect to Temporal Cloud

Workers and Clients take `ConnectionOptions`: the address, TLS, and an API
key. `ConnectionOptions.fromEnv` reads the `temporal` CLI's environment
variables (`TEMPORAL_ADDRESS`, `TEMPORAL_API_KEY`, `TEMPORAL_TLS_CERT_PATH`,
`TEMPORAL_TLS_KEY_PATH` and the others), so the Quickstart's programs run
against [Temporal Cloud](https://docs.temporal.io/cloud/get-started) without
a change but the Namespace:

```
export TEMPORAL_ADDRESS=<region>.<cloud-provider>.api.temporal.io:7233
export TEMPORAL_API_KEY=<key>
lake exe worker
```

The options can also be built in code. With an
[API key](https://docs.temporal.io/cloud/api-keys), TLS is on and the system's
CA roots check the server; with mutual TLS, the address is the Namespace's
endpoint, and the client certificate and key are given:

```anchor cloud
/-- Temporal Cloud with an API key: TLS against the system's CA roots. -/
def cloudConnection (apiKey : String) : ConnectionOptions :=
  { target := "us-east-1.aws.api.temporal.io:7233", tls := some {}, apiKey := some apiKey }

/-- Temporal Cloud with mutual TLS: the namespace's endpoint, a client
certificate and its key. -/
def mtlsConnection : IO ConnectionOptions := do
  return { target := "my-ns.my-account.tmprl.cloud:7233"
           tls := some { clientCert := some (← IO.FS.readFile "client.pem")
                         clientKey := some (← IO.FS.readFile "client.key") } }
```

A Cloud Namespace is named `<namespace>.<account>`: set it in the Worker's
options (field `«namespace»`) and as the second argument of `Client.connect`.
Certificates and keys are never logged. The
{ref "temporal-client"}[Temporal Client] page has the details: TLS for a
self-hosted Temporal Service, all environment variables, and the Cloud
endpoints.

# Run a versioned Worker

With Worker Deployment Versioning, each Worker runs one version of a
deployment, the server routes each run's tasks to a version, and which version
new runs start on is set on the server
(`temporal worker deployment set-current-version`). Each Workflow Type says
what happens to its open runs when a new version becomes current: `pinned`
runs finish on their version, `autoUpgrade` runs move to the new one.

```anchor versioned
/-- Version `2026-12-30.1` of the deployment `hello`. Runs of `greeting`
stay on the version they started on. -/
def runVersioned : IO Unit :=
  runWorker
    { taskQueue := "hello-temporal"
      deployment := some { deploymentName := "hello", buildId := "2026-12-30.1",
                           defaultBehavior := .autoUpgrade } }
    #[{ greeting with versioning := .pinned }] activities
```

A Workflow Type without a behavior gets the deployment's `defaultBehavior`;
with neither, the Worker refuses to start. See Temporal's
[Worker Versioning](https://docs.temporal.io/worker-versioning).

# Shut down a Worker

`runWorker` runs until the process ends, for example with Ctrl-C or a
`SIGTERM` from a process manager. Temporal treats tasks of a stopped Worker
as timed out and gives them to another Worker; Workflows lose nothing, and an
Activity that was running is retried. A graceful shutdown, which stops
polling and lets running tasks finish, is not supported yet.
