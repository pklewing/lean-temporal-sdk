import Temporal.Connection

/-!
# FFI bindings to the Rust bridge over Temporal Core

All calls block the calling thread. Messages are protobuf-encoded bytes
(`coresdk.*` messages); decoding and encoding happen on the Lean side.
-/

namespace Temporal.Bridge

private opaque WorkerPointed : NonemptyType

/-- A Temporal Core worker (connection, pollers, workflow cache). Freed when
the last Lean reference is dropped. -/
def Worker : Type := WorkerPointed.type

instance : Nonempty Worker := WorkerPointed.property

/-- Connect to `target` (a URL, e.g. `http://localhost:7233`) and start a
worker for workflows and activities on `taskQueue`. A non-empty
`deploymentName` turns on worker deployment versioning for version
`deploymentName`/`buildId`, with `defaultBehavior` (0 none, 1 pinned,
2 auto-upgrade) for workflows that report none; otherwise `buildId` only
identifies the worker. Core hands it at most
`maxOutstandingActivities` activity tasks at a time (must be positive).
`tls` 1 turns TLS on; then `ca`, `serverName`, `cert` and `key` (PEM text)
are used where not empty. `apiKey` is used where not empty. -/
@[extern "lean_ltb_worker_new"]
opaque Worker.newRaw (target ns taskQueue identity deploymentName buildId : @& String)
    (defaultBehavior : UInt8) (maxCachedWorkflows maxOutstandingActivities : UInt32)
    (tls : UInt8) (ca serverName cert key apiKey : @& String) : IO Worker

/-- The bridge's connection arguments: TLS flag, CA, server name, client
certificate, key, API key (empty = unset). -/
def connectionArgs (c : ConnectionOptions) : UInt8 × String × String × String × String × String :=
  let t := c.tls.getD {}
  (if c.tls.isSome then 1 else 0, t.serverRootCa.getD "", t.serverName.getD "", t.clientCert.getD "",
   t.clientKey.getD "", c.apiKey.getD "")

/-- Connect (see `ConnectionOptions`) and start a worker (see `newRaw`). -/
def Worker.new (c : ConnectionOptions) (ns taskQueue identity deploymentName buildId : String)
    (defaultBehavior : UInt8) (maxCachedWorkflows maxOutstandingActivities : UInt32) : IO Worker :=
  let (tls, ca, name, cert, key, apiKey) := connectionArgs c
  Worker.newRaw c.url ns taskQueue identity deploymentName buildId defaultBehavior
    maxCachedWorkflows maxOutstandingActivities
    tls ca name cert key apiKey

/-- A replay worker for one recorded run: `history` is an encoded
`temporal.api.history.v1.History`. It serves that history as workflow
activations without a server and shuts down once the run is replayed;
commands that do not match the history show up as an eviction with reason
`NONDETERMINISM`. Poll and complete it like a normal worker (workflows only). -/
@[extern "lean_ltb_replay_worker_new"]
opaque Worker.newReplay (taskQueue workflowId : @& String) (history : @& ByteArray) : IO Worker

private opaque ClientPointed : NonemptyType

/-- A connection to the server for client calls. Freed when the last Lean
reference is dropped. -/
def Client : Type := ClientPointed.type

instance : Nonempty Client := ClientPointed.property

/-- Connect a client to `target` (a URL); the connection arguments as in
`Worker.newRaw`. -/
@[extern "lean_ltb_client_new"]
opaque Client.newRaw (target identity : @& String) (tls : UInt8) (ca serverName cert key apiKey : @& String) :
    IO Client

/-- Connect a client (see `ConnectionOptions`). -/
def Client.new (c : ConnectionOptions) (identity : String) : IO Client :=
  let (tls, ca, name, cert, key, apiKey) := connectionArgs c
  Client.newRaw c.url identity tls ca name cert key apiKey

/-- Call the WorkflowService method `rpc` (e.g. `StartWorkflowExecution`)
with an encoded request. The result is a status byte, then the encoded
response (status 0) or, for an error (status = the gRPC code), the message's
length (4 bytes, little endian), the message and the status details. The
bridge serves `StartWorkflowExecution`, `GetWorkflowExecutionHistory`,
`DescribeWorkflowExecution`, `RequestCancelWorkflowExecution`,
`TerminateWorkflowExecution`, `SignalWorkflowExecution`, `QueryWorkflow`,
`UpdateWorkflowExecution` and `PollWorkflowExecutionUpdate`. -/
@[extern "lean_ltb_client_call"]
opaque Client.call (c : @& Client) (rpc : @& String) (request : @& ByteArray) : IO ByteArray

/-- Next encoded `coresdk.workflow_activation.WorkflowActivation`;
`none` after shutdown. -/
@[extern "lean_ltb_poll_workflow_activation"]
opaque Worker.pollWorkflowActivation (w : @& Worker) : IO (Option ByteArray)

/-- Send an encoded `coresdk.workflow_completion.WorkflowActivationCompletion`. -/
@[extern "lean_ltb_complete_workflow_activation"]
opaque Worker.completeWorkflowActivation (w : @& Worker) (completion : @& ByteArray) : IO Unit

/-- Next encoded `coresdk.activity_task.ActivityTask`; `none` after shutdown. -/
@[extern "lean_ltb_poll_activity_task"]
opaque Worker.pollActivityTask (w : @& Worker) : IO (Option ByteArray)

/-- Send an encoded `coresdk.ActivityTaskCompletion`. -/
@[extern "lean_ltb_complete_activity_task"]
opaque Worker.completeActivityTask (w : @& Worker) (completion : @& ByteArray) : IO Unit

/-- Send an encoded `coresdk.ActivityHeartbeat` (Core throttles them). A
cancellation the server reports in return arrives as an activity task with
the `cancel` variant. -/
@[extern "lean_ltb_record_activity_heartbeat"]
opaque Worker.recordActivityHeartbeat (w : @& Worker) (heartbeat : @& ByteArray) : IO Unit

/-- Begin shutdown: polls return `none` once outstanding work is done. -/
@[extern "lean_ltb_initiate_shutdown"]
opaque Worker.initiateShutdown (w : @& Worker) : IO Unit

end Temporal.Bridge
