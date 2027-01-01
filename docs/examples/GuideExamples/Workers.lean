import HelloTemporal

/-!
The examples of the guide's page "Run a Worker". Compiled with the guide.
-/

open Temporal
open HelloTemporal

namespace GuideExamples.Workers

-- ANCHOR: register
/-- Every worker on a task queue registers the same workflows and
activities: a task for a type the worker does not know fails. -/
def workflows : Array Workflow := #[greeting]
def activities : Array Activity := #[composeGreeting]
-- ANCHOR_END: register

-- ANCHOR: options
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
-- ANCHOR_END: options

-- ANCHOR: cloud
/-- Temporal Cloud with an API key: TLS against the system's CA roots. -/
def cloudConnection (apiKey : String) : ConnectionOptions :=
  { target := "us-east-1.aws.api.temporal.io:7233", tls := some {}, apiKey := some apiKey }

/-- Temporal Cloud with mutual TLS: the namespace's endpoint, a client
certificate and its key. -/
def mtlsConnection : IO ConnectionOptions := do
  return { target := "my-ns.my-account.tmprl.cloud:7233"
           tls := some { clientCert := some (← IO.FS.readFile "client.pem")
                         clientKey := some (← IO.FS.readFile "client.key") } }
-- ANCHOR_END: cloud

-- ANCHOR: versioned
/-- Version `2026-12-30.1` of the deployment `hello`. Runs of `greeting`
stay on the version they started on. -/
def runVersioned : IO Unit :=
  runWorker
    { taskQueue := "hello-temporal"
      deployment := some { deploymentName := "hello", buildId := "2026-12-30.1",
                           defaultBehavior := .autoUpgrade } }
    #[{ greeting with versioning := .pinned }] activities
-- ANCHOR_END: versioned

end GuideExamples.Workers
