import VersoManual

open Verso.Genre Manual
open Verso.Code.External

set_option verso.exampleProject "examples"
set_option verso.exampleModule "GuideExamples.Client"

#doc (Manual) "Temporal Client" =>
%%%
tag := "temporal-client"
file := "temporal-client"
htmlSplit := .never
%%%

A Temporal Client (`Temporal.Client`) connects to the Temporal Service and
starts Workflow Executions, waits for their results, describes and lists
them, and cancels or terminates them. Its calls are typed by the same
Workflow definitions that the Workers register, so the input and the result
are checked by Lean on both sides.

A Client is `IO` code. Workflow code cannot create or use one, because a
`Wf` program does no `IO`; an Activity can, for example to start another
Workflow.

# Connect to a development Temporal Service

`Client.connect` without arguments connects to `localhost:7233`, the address
of the development server that `temporal server start-dev` runs, and uses the
Namespace `default`:

```anchor connectLocal
/-- The development server on `localhost:7233`, Namespace `default`. -/
def connectLocal : IO Client :=
  Client.connect
```

`Client.connect` takes a `ConnectionOptions` (the address, TLS, and an API
key), the Namespace, the Client's identity in the Event History, and payload
codecs. A plain address string converts to a `ConnectionOptions`, so
`Client.connect "localhost:7233"` works too.

`ConnectionOptions.fromEnv` reads the environment variables of the `temporal`
CLI, so a program runs against another Temporal Service without a change:

```anchor connectEnv
/-- The address, TLS and API key from the `temporal` CLI's environment
variables; the Namespace is an argument of its own. -/
def connectFromEnv : IO Client := do
  let connection ← ConnectionOptions.fromEnv
  let ns := (← IO.getEnv "TEMPORAL_NAMESPACE").getD "default"
  Client.connect connection ns
```

These are the variables it reads:

* `TEMPORAL_ADDRESS`: `host:port` or a URL (default `localhost:7233`).
* `TEMPORAL_TLS`: `true` or `false`; by default on if any other TLS variable
  or an API key is set.
* `TEMPORAL_TLS_CA_PATH`: a PEM file of the CA that signed the server's
  certificate (default: the system's CA roots).
* `TEMPORAL_TLS_SERVER_NAME`: the name to check the server's certificate
  against (default: the address's host).
* `TEMPORAL_TLS_CERT_PATH`, `TEMPORAL_TLS_KEY_PATH`: PEM files of a client
  certificate and its private key, for mutual TLS.
* `TEMPORAL_API_KEY`: an API key, sent as `Authorization: Bearer …`.

`fromEnv` does not read `TEMPORAL_NAMESPACE`: the Namespace is an argument of
`Client.connect` and an option of the Worker, so read it yourself as above.
Configuration files with profiles, which the `temporal` CLI and some SDKs
read, are not supported.

# Connect with TLS

A self-hosted Temporal Service behind TLS needs `tls := some …` in the
options. Without a CA, the system's CA roots check the server's certificate;
a certificate signed by your own CA needs that CA's PEM, and a server name if
the certificate does not name the address's host:

```anchor connectTls
/-- A self-hosted Temporal Service behind TLS, with a certificate signed by
the organization's own CA. -/
def connectTls : IO Client := do
  let connection : ConnectionOptions :=
    { target := "temporal.internal.example:7233"
      tls := some { serverRootCa := some (← IO.FS.readFile "ca.pem")
                    serverName := some "temporal.internal.example" } }
  Client.connect connection "orders"
```

For mutual TLS, add the client certificate and its private key
(`clientCert`, `clientKey`), as for Temporal Cloud below. The options hold
the PEM text, not file names; read the files yourself, or let `fromEnv` read
them. Certificates, keys and API keys are passed to the connection only and
never logged: `toString` on a `ConnectionOptions` names which are set, not
their content.

# Connect to Temporal Cloud

A [Temporal Cloud](https://docs.temporal.io/cloud/get-started) Namespace is
named `<namespace>.<account>`, for example `my-ns.my-account`. It accepts an
[API key](https://docs.temporal.io/cloud/api-keys) or a
[client certificate](https://docs.temporal.io/cloud/certificates), depending
on how it is set up.

With an API key, connect to the regional endpoint that the Namespace's page in
the Cloud UI shows. TLS is on, and the system's CA roots check the server:

```anchor connectCloudApiKey
/-- Temporal Cloud with an API key: the region's endpoint, TLS against the
system's CA roots, and the Namespace `<namespace>.<account>`. -/
def connectCloudApiKey (apiKey : String) : IO Client :=
  Client.connect
    { target := "us-east-1.aws.api.temporal.io:7233", tls := some {}, apiKey := some apiKey }
    "my-ns.my-account"
```

With mutual TLS, connect to the Namespace's own endpoint and give the client
certificate and its private key:

```anchor connectCloudMtls
/-- Temporal Cloud with mutual TLS: the Namespace's endpoint, a client
certificate and its private key. -/
def connectCloudMtls : IO Client := do
  Client.connect
    { target := "my-ns.my-account.tmprl.cloud:7233"
      tls := some { clientCert := some (← IO.FS.readFile "client.pem")
                    clientKey := some (← IO.FS.readFile "client.key") } }
    "my-ns.my-account"
```

With `fromEnv`, the same comes from the environment:

```
export TEMPORAL_NAMESPACE=my-ns.my-account
# With an API key:
export TEMPORAL_ADDRESS=<region>.<cloud-provider>.api.temporal.io:7233
export TEMPORAL_API_KEY=<key>
# Or with mutual TLS:
export TEMPORAL_ADDRESS=my-ns.my-account.tmprl.cloud:7233
export TEMPORAL_TLS_CERT_PATH=client.pem TEMPORAL_TLS_KEY_PATH=client.key
```

The SDK's repository has a smoke test that runs a Worker and a Client against
your own Cloud Namespace with these variables (`scripts/cloud-smoke-test.sh`).
Workers connect the same way: {ref "worker-process"}[Run a Worker].

# Start a Workflow Execution

`client.start` starts a Workflow Execution from the Workflow's definition,
its input, and `StartOptions`, and returns a `WorkflowHandle` as soon as the
server has recorded the start. It does not wait for the Workflow:

```anchor start
/-- Starts a run of `greeting` and returns its handle at once, without
waiting for the Workflow. -/
def startGreeting (client : Client) (name : String) : IO (WorkflowHandle String) :=
  client.start greetingDef name { id := s!"greeting-{name}", taskQueue := "hello-temporal" }
```

The definition types the call: the input is encoded with its input codec, and
the handle's result will be decoded with its output codec. A Workflow
written in another SDK can be started the same way, from a definition with
its Workflow Type's name and codecs that match the other side.

## Set the Task Queue

`taskQueue` is required: the Workflow's tasks go to this Task Queue, and a
Worker must poll it for the Workflow to make progress. Until a Worker does,
the Workflow waits; starting it does not fail. See Temporal's
[Task Queues](https://docs.temporal.io/task-queue).

## Set the Workflow Id

`id` is required as well. A Workflow Id is unique among the running
Workflows of a Namespace, so choose one from your domain, such as an order
number or a customer id, rather than a random one: starting the same order
twice then finds the first run. What happens when a run with the id is still
running is `onConflict`:

* `.fail` (the default): the start throws an `IO` error with the gRPC status
  `ALREADY_EXISTS`.
* `.useExisting`: the start returns a handle to the running run.
* `.terminateExisting`: the running run is terminated, and a new one starts.

After earlier runs have closed, the id can be used again; with
`allowDuplicate := false`, only if the last run did not complete
successfully.

## Other start options

```anchor startOptions
/-- A start with more options: limits on the time the Workflow may take, and
what happens when a run with this Workflow Id is still running. -/
def startOnce (client : Client) (orderId : String) : IO (WorkflowHandle String) :=
  client.start greetingDef orderId
    { id := s!"order-{orderId}"
      taskQueue := "hello-temporal"
      executionTimeoutMs := some (24 * 60 * 60 * 1000)   -- the whole Workflow Execution
      runTimeoutMs := some (60 * 60 * 1000)               -- one run
      onConflict := .useExisting }                        -- the running run's handle
```

* `executionTimeoutMs`, `runTimeoutMs`, `taskTimeoutMs`: limits on the whole
  Workflow Execution (retries and continue-as-new included), on one run, and
  on one Workflow Task. None is set by default, and Temporal generally
  recommends against setting them, because Workflows are meant to run long;
  a durable timer in the Workflow is usually the better tool. See Temporal's
  [Detecting Workflow failures](https://docs.temporal.io/encyclopedia/detecting-workflow-failures).
* `retry`: a retry policy for the whole Workflow. By default a Workflow is
  not retried.
* `memo`, `searchAttributes` and `headers`: data that goes with the run.

# Get Workflow results

`h.result` waits until the Workflow closes. It gives the result, decoded
with the definition's output codec, or the `Failure` that the Workflow
failed, timed out, or was canceled or terminated with:

```anchor result
/-- Waits for the Workflow to close: its result, or the `Failure` it failed
with, timed out with, or was canceled or terminated with. -/
def printResult (h : WorkflowHandle String) : IO Unit := do
  match ← h.result with
  | .ok greeting => IO.println s!"{h.workflowId}: {greeting}"
  | .error f => IO.eprintln s!"{h.workflowId} failed: {f}"
```

`result` follows the Workflow through its runs: when a run continues as new
or is retried, it waits for the next one. A result that does not decode gives
a `Failure` of type `DecodeError`. A call that the server rejects, or that
cannot reach it, throws an `IO` error instead, whose message names the gRPC
status.

`client.execute` starts the Workflow and waits for its result in one call:

```anchor execute
/-- Starts the Workflow and waits for its result, in one call. -/
def greet (client : Client) (name : String) : IO (Except Failure String) :=
  client.execute greetingDef name { id := s!"greeting-{name}", taskQueue := "hello-temporal" }
```

A program that did not start the Workflow gets a handle from its Workflow Id
with `client.handle`. Without a Run Id, the handle refers to the Workflow's
latest run:

```anchor handle
/-- A handle to a Workflow started elsewhere, by its Workflow Id; without a
Run Id it refers to the latest run. -/
def resultOf (client : Client) (workflowId : String) : IO (Except Failure String) :=
  (client.handle greetingDef workflowId).result
```

# Describe a Workflow Execution

`h.describe` reports a run's status, Workflow Type, Task Queue, start and
close times (in milliseconds since the Unix epoch), history length, memo and
Search Attributes:

```anchor describe
/-- The run's status, Workflow Type, Task Queue, times and history length. -/
def printStatus (h : WorkflowHandle String) : IO Unit := do
  let d ← h.describe
  IO.println s!"{d.workflowId} ({d.workflowType}): {repr d.status}, {d.historyLength} events"
```

`h.fetchHistory` returns the run's whole Event History, which
{ref "replay-tests"}[replay tests] read.

# List and count Workflow Executions

`client.list` and `client.count` find runs by a
[List Filter](https://docs.temporal.io/list-filter), the query language of the
`temporal workflow list` command and of the Web UI. `list` returns the newest
runs first, at most `limit` of them (1000 by default):

```anchor list
/-- The running greetings, and how many there are. -/
def printRunning (client : Client) : IO Unit := do
  let query := "WorkflowType = 'greeting' AND ExecutionStatus = 'Running'"
  IO.println s!"{← client.count query} running"
  for d in ← client.list query (limit := 100) do
    IO.println s!"{d.workflowId} {d.runId}, started at {d.startTimeMs} ms"
```

For many runs, `client.listPage` returns one page at a time; pass each page's
`nextPageToken` to the next call until it is empty:

```anchor listPage
/-- All runs of `greeting`, one page of 50 at a time. -/
partial def forEachGreeting (client : Client) (f : WorkflowDescription → IO Unit) : IO Unit := do
  let rec go (token : ByteArray) : IO Unit := do
    let page ← client.listPage "WorkflowType = 'greeting'" (pageSize := 50) (pageToken := token)
    page.workflows.forM f
    unless page.nextPageToken.isEmpty do go page.nextPageToken
  go ByteArray.empty
```

An empty query matches every run of the Namespace. A query the server
rejects throws. Queries on your own Search Attributes need the attributes to
be registered on the server first. See Temporal's
[Visibility](https://docs.temporal.io/visibility).

# Cancel or terminate a Workflow Execution

`h.cancel` asks the Workflow to cancel. The request reaches the Workflow's
code, which decides how to end: it can clean up, for example by running an
Activity, and then close as canceled. `result` then gives a cancellation:

```anchor cancel
/-- Asks the Workflow to cancel; its code decides how to end. -/
def cancelGreeting (client : Client) (workflowId : String) : IO Unit :=
  (client.handle greetingDef workflowId).cancel (reason := "no longer needed")
```

`h.terminate` ends the Workflow at once, without running any more of its
code; `result` then gives a termination. Use it when the Workflow cannot end
by itself, for example when its code is stuck on a bug:

```anchor terminate
/-- Ends every running greeting at once, without running its code. -/
def terminateAll (client : Client) : IO Unit := do
  for d in ← client.list "WorkflowType = 'greeting' AND ExecutionStatus = 'Running'" do
    (client.handle greetingDef d.workflowId d.runId).terminate (reason := "cleanup")
```

Both act on the Workflow's latest run, so a Workflow that continued as new
is still reached. See Temporal's
[Cancellation and termination](https://docs.temporal.io/encyclopedia/workflow/cancellation-and-termination).

# Talk to a running Workflow

The handle also sends Signals, Queries and Updates to the Workflow (`h.signal`,
`h.query`, `h.update`), typed by the same definitions as the Workflow's
handlers, and `client.signalWithStart` and `client.updateWithStart` start the
Workflow if it is not running. Until this guide has a page on message passing,
the README's [feature tour](https://github.com/pklewing/lean-temporal-sdk#signals-queries-and-updates)
shows them.

# Not supported yet

The Client does not offer these features of other SDKs' Clients yet:
Schedules, Standalone Activities, completing an Activity asynchronously,
resetting a Workflow, batch operations, and managing Namespaces, Search
Attributes or Worker Deployments (use the `temporal` CLI or the Web UI for
these). Nexus is not supported.
