import HelloTemporal

/-!
The examples of the guide's page "Temporal Client". Compiled with the guide.
-/

open Temporal
open HelloTemporal

namespace GuideExamples.Client

-- ANCHOR: connectLocal
/-- The development server on `localhost:7233`, Namespace `default`. -/
def connectLocal : IO Client :=
  Client.connect
-- ANCHOR_END: connectLocal

-- ANCHOR: connectEnv
/-- The address, TLS and API key from the `temporal` CLI's environment
variables; the Namespace is an argument of its own. -/
def connectFromEnv : IO Client := do
  let connection ← ConnectionOptions.fromEnv
  let ns := (← IO.getEnv "TEMPORAL_NAMESPACE").getD "default"
  Client.connect connection ns
-- ANCHOR_END: connectEnv

-- ANCHOR: connectTls
/-- A self-hosted Temporal Service behind TLS, with a certificate signed by
the organization's own CA. -/
def connectTls : IO Client := do
  let connection : ConnectionOptions :=
    { target := "temporal.internal.example:7233"
      tls := some { serverRootCa := some (← IO.FS.readFile "ca.pem")
                    serverName := some "temporal.internal.example" } }
  Client.connect connection "orders"
-- ANCHOR_END: connectTls

-- ANCHOR: connectCloudApiKey
/-- Temporal Cloud with an API key: the region's endpoint, TLS against the
system's CA roots, and the Namespace `<namespace>.<account>`. -/
def connectCloudApiKey (apiKey : String) : IO Client :=
  Client.connect
    { target := "us-east-1.aws.api.temporal.io:7233", tls := some {}, apiKey := some apiKey }
    "my-ns.my-account"
-- ANCHOR_END: connectCloudApiKey

-- ANCHOR: connectCloudMtls
/-- Temporal Cloud with mutual TLS: the Namespace's endpoint, a client
certificate and its private key. -/
def connectCloudMtls : IO Client := do
  Client.connect
    { target := "my-ns.my-account.tmprl.cloud:7233"
      tls := some { clientCert := some (← IO.FS.readFile "client.pem")
                    clientKey := some (← IO.FS.readFile "client.key") } }
    "my-ns.my-account"
-- ANCHOR_END: connectCloudMtls

-- ANCHOR: start
/-- Starts a run of `greeting` and returns its handle at once, without
waiting for the Workflow. -/
def startGreeting (client : Client) (name : String) : IO (WorkflowHandle String) :=
  client.start greetingDef name { id := s!"greeting-{name}", taskQueue := "hello-temporal" }
-- ANCHOR_END: start

-- ANCHOR: startOptions
/-- A start with more options: limits on the time the Workflow may take, and
what happens when a run with this Workflow Id is still running. -/
def startOnce (client : Client) (orderId : String) : IO (WorkflowHandle String) :=
  client.start greetingDef orderId
    { id := s!"order-{orderId}"
      taskQueue := "hello-temporal"
      executionTimeoutMs := some (24 * 60 * 60 * 1000)   -- the whole Workflow Execution
      runTimeoutMs := some (60 * 60 * 1000)               -- one run
      onConflict := .useExisting }                        -- the running run's handle
-- ANCHOR_END: startOptions

-- ANCHOR: result
/-- Waits for the Workflow to close: its result, or the `Failure` it failed
with, timed out with, or was canceled or terminated with. -/
def printResult (h : WorkflowHandle String) : IO Unit := do
  match ← h.result with
  | .ok greeting => IO.println s!"{h.workflowId}: {greeting}"
  | .error f => IO.eprintln s!"{h.workflowId} failed: {f}"
-- ANCHOR_END: result

-- ANCHOR: execute
/-- Starts the Workflow and waits for its result, in one call. -/
def greet (client : Client) (name : String) : IO (Except Failure String) :=
  client.execute greetingDef name { id := s!"greeting-{name}", taskQueue := "hello-temporal" }
-- ANCHOR_END: execute

-- ANCHOR: handle
/-- A handle to a Workflow started elsewhere, by its Workflow Id; without a
Run Id it refers to the latest run. -/
def resultOf (client : Client) (workflowId : String) : IO (Except Failure String) :=
  (client.handle greetingDef workflowId).result
-- ANCHOR_END: handle

-- ANCHOR: describe
/-- The run's status, Workflow Type, Task Queue, times and history length. -/
def printStatus (h : WorkflowHandle String) : IO Unit := do
  let d ← h.describe
  IO.println s!"{d.workflowId} ({d.workflowType}): {repr d.status}, {d.historyLength} events"
-- ANCHOR_END: describe

-- ANCHOR: list
/-- The running greetings, and how many there are. -/
def printRunning (client : Client) : IO Unit := do
  let query := "WorkflowType = 'greeting' AND ExecutionStatus = 'Running'"
  IO.println s!"{← client.count query} running"
  for d in ← client.list query (limit := 100) do
    IO.println s!"{d.workflowId} {d.runId}, started at {d.startTimeMs} ms"
-- ANCHOR_END: list

-- ANCHOR: listPage
/-- All runs of `greeting`, one page of 50 at a time. -/
partial def forEachGreeting (client : Client) (f : WorkflowDescription → IO Unit) : IO Unit := do
  let rec go (token : ByteArray) : IO Unit := do
    let page ← client.listPage "WorkflowType = 'greeting'" (pageSize := 50) (pageToken := token)
    page.workflows.forM f
    unless page.nextPageToken.isEmpty do go page.nextPageToken
  go ByteArray.empty
-- ANCHOR_END: listPage

-- ANCHOR: cancel
/-- Asks the Workflow to cancel; its code decides how to end. -/
def cancelGreeting (client : Client) (workflowId : String) : IO Unit :=
  (client.handle greetingDef workflowId).cancel (reason := "no longer needed")
-- ANCHOR_END: cancel

-- ANCHOR: terminate
/-- Ends every running greeting at once, without running its code. -/
def terminateAll (client : Client) : IO Unit := do
  for d in ← client.list "WorkflowType = 'greeting' AND ExecutionStatus = 'Running'" do
    (client.handle greetingDef d.workflowId d.runId).terminate (reason := "cleanup")
-- ANCHOR_END: terminate

end GuideExamples.Client
