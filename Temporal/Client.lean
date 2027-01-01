import Temporal.Bridge
import Temporal.Machine
import Temporal.PayloadCodec

/-!
# Client: start workflows, wait for results, talk to running workflows

```lean
let client ← Client.connect
let h ← client.start greetingDef "Lean" { id := "greet-1", taskQueue := "lean-greeting" }
match ← h.result with
| .ok greeting => IO.println greeting
| .error f => IO.eprintln s!"workflow failed: {f}"
```

A handle also signals, queries and updates the workflow, typed by the
definitions its handlers use (`h.signal addItem "tea"`, `h.query itemsQuery
()`, `h.update approve ()`), and cancels or terminates it.

Requests and responses are the WorkflowService protos, built and read here;
the bridge only carries the bytes (`Bridge.Client.call`), with the
connection's retries and long-poll timeouts, as in every Core-based SDK.

Errors: a workflow that fails, times out, is canceled or terminated is a
`Failure` in `result`'s `Except`; a call the server rejects (e.g. a workflow
id already in use) or that cannot reach it throws an `IO` error, whose
message names the gRPC status (`RpcError`).
-/

namespace Temporal

open temporal.api

/-- A gRPC error from the server. -/
structure RpcError where
  /-- gRPC status code (6 = already exists, 5 = not found, …). -/
  code : Nat
  msg : String
  /-- The status details as sent: an encoded `google.rpc.Status` (empty if
  none), e.g. the per-operation failures of update-with-start. -/
  details : ByteArray := ByteArray.empty

namespace RpcError

def codeName : Nat → String
  | 1 => "CANCELLED" | 2 => "UNKNOWN" | 3 => "INVALID_ARGUMENT" | 4 => "DEADLINE_EXCEEDED"
  | 5 => "NOT_FOUND" | 6 => "ALREADY_EXISTS" | 7 => "PERMISSION_DENIED"
  | 8 => "RESOURCE_EXHAUSTED" | 9 => "FAILED_PRECONDITION" | 10 => "ABORTED"
  | 11 => "OUT_OF_RANGE" | 12 => "UNIMPLEMENTED" | 13 => "INTERNAL" | 14 => "UNAVAILABLE"
  | 15 => "DATA_LOSS" | 16 => "UNAUTHENTICATED" | n => s!"code {n}"

instance : ToString RpcError := ⟨fun e => s!"{codeName e.code}: {e.msg}"⟩

/-- The details as a `google.rpc.Status`, if there are any. -/
def status? (e : RpcError) : Option google.rpc.Status :=
  if e.details.isEmpty then none else (Protobuf.decode e.details).toOption

/-- The per-operation statuses of a failed multi-operation call
(update-with-start), in the order of its operations; empty for any other
error. -/
def operationStatuses (e : RpcError) :
    Array errordetails.v1.MultiOperationExecutionFailure.OperationStatus :=
  match e.status? with
  | none => #[]
  | some s => s.details.foldl (init := #[]) fun acc a =>
    if a.type_url.endsWith "temporal.api.errordetails.v1.MultiOperationExecutionFailure" then
      match (Protobuf.decode a.value : Except Protobuf.Encoding.ProtoError errordetails.v1.MultiOperationExecutionFailure) with
      | .ok f => acc ++ f.statuses
      | .error _ => acc
    else acc

/-- For a failed multi-operation call: the error of the operation that
caused it (the others are `ABORTED` because of it); otherwise the error
itself. -/
def cause (e : RpcError) : RpcError :=
  match e.operationStatuses.find? (·.code != 10) with
  | some s => { code := s.code.toNatClampNeg, msg := s.message }
  | none => e

end RpcError

/-- A connection to a Temporal server, for one namespace. -/
structure Client where
  raw : Bridge.Client
  «namespace» : String
  identity : String
  /-- Payload codecs, as on the workers: requests are encoded (in list
  order), responses decoded (in reverse order). -/
  codecs : List PayloadCodec := []

/-- What `Client.start` does when the workflow id is taken. -/
inductive IdConflict where
  /-- Fail with `ALREADY_EXISTS` if a run with this id is still running (default). -/
  | fail
  /-- Return a handle to the running run instead of starting another. -/
  | useExisting
  /-- Terminate the running run and start a new one. -/
  | terminateExisting
  deriving Repr, BEq

/-- Options for starting a workflow. -/
structure StartOptions where
  /-- Workflow id: unique among running workflows of the namespace. -/
  id : String
  taskQueue : String
  /-- Limit on the whole execution, retries and continue-as-new included. -/
  executionTimeoutMs : Option Nat := none
  /-- Limit on a single run. -/
  runTimeoutMs : Option Nat := none
  /-- Limit on a single workflow task. -/
  taskTimeoutMs : Option Nat := none
  /-- Retries of the whole workflow; `none` = no retries (Temporal's default). -/
  retry : Option RetryPolicy := none
  /-- When a running workflow has this id. -/
  onConflict : IdConflict := .fail
  /-- Whether the id may be reused after earlier runs closed: `false` =
  only if the last run failed, was canceled or terminated. -/
  allowDuplicate : Bool := true
  /-- Shown with the run (describe, list), not indexed. -/
  memo : Memo := []
  /-- Indexed for visibility queries (`list`, `count`). -/
  searchAttributes : SearchAttributes := []
  /-- Headers of the start, passed through to the workflow unchanged. -/
  headers : Headers := []

/-- A started workflow, typed by its result. -/
structure WorkflowHandle (Out : Type) where
  client : Client
  workflowId : String
  /-- The run the handle was created for (start's run). -/
  runId : String
  output : Codec Out

/-- State of a run. -/
inductive WorkflowStatus where
  | running | completed | failed | canceled | terminated | continuedAsNew | timedOut | paused
  | unspecified
  deriving Repr, BEq, Inhabited

def WorkflowStatus.ofProto : enums.v1.WorkflowExecutionStatus → WorkflowStatus
  | .WORKFLOW_EXECUTION_STATUS_RUNNING => .running
  | .WORKFLOW_EXECUTION_STATUS_COMPLETED => .completed
  | .WORKFLOW_EXECUTION_STATUS_FAILED => .failed
  | .WORKFLOW_EXECUTION_STATUS_CANCELED => .canceled
  | .WORKFLOW_EXECUTION_STATUS_TERMINATED => .terminated
  | .WORKFLOW_EXECUTION_STATUS_CONTINUED_AS_NEW => .continuedAsNew
  | .WORKFLOW_EXECUTION_STATUS_TIMED_OUT => .timedOut
  | .WORKFLOW_EXECUTION_STATUS_PAUSED => .paused
  | _ => .unspecified

/-- What `describe` reports about a run. -/
structure WorkflowDescription where
  workflowId : String
  runId : String
  workflowType : String
  taskQueue : String
  status : WorkflowStatus
  /-- Milliseconds since the Unix epoch. -/
  startTimeMs : Nat
  /-- `none` while running. -/
  closeTimeMs : Option Nat
  historyLength : Nat
  /-- Sorted by name. -/
  searchAttributes : SearchAttributes := []
  /-- Sorted by name. -/
  memo : Memo := []

/-- A run's description from the server's `WorkflowExecutionInfo` (as in
describe and list). -/
def WorkflowDescription.ofInfo (i : workflow.v1.WorkflowExecutionInfo) : WorkflowDescription :=
  let ex := i.execution.getD {}
  { workflowId := ex.workflow_id
    runId := ex.run_id
    workflowType := (i.type.map (·.name)).getD ""
    taskQueue := i.task_queue
    status := .ofProto i.status
    startTimeMs := Machine.timestampMs i.start_time
    closeTimeMs := i.close_time.map (Machine.timestampMs ∘ some)
    historyLength := i.history_length.toInt.toNat
    searchAttributes := (i.search_attributes.map SearchAttributes.ofProto).getD []
    memo := (i.memo.map fun m => Fields.ofMap m.fields).getD [] }

/-- One page of `Client.listPage`. -/
structure WorkflowPage where
  workflows : Array WorkflowDescription
  /-- Pass to the next `listPage` call; empty on the last page. -/
  nextPageToken : ByteArray

namespace Client

/-- Connect to the server, for workflows in `namespace`. A plain address
(`"http://localhost:7233"`) is enough for the dev server; see
`ConnectionOptions` for TLS and API keys (`ConnectionOptions.fromEnv` reads
the `temporal` CLI's variables). -/
def connect (connection : ConnectionOptions := {}) («namespace» := "default")
    (identity := "lean-temporal-sdk-client") (codecs : List PayloadCodec := []) : IO Client := do
  return { raw := ← Bridge.Client.new connection identity, «namespace», identity, codecs }

private def protoErr {α : Type} (what : String) : Except Protobuf.Encoding.ProtoError α → IO α
  | .ok a => pure a
  | .error e => throw (IO.userError s!"{what}: {repr e}")

open Protobuf.Reflection (ReflectMessage messageDescriptor) in
/-- Call a WorkflowService method: the response, or the server's error. The
request's payloads are encoded with the client's codecs, and the response's
decoded (`json/protobuf` read as `binary/protobuf`), unless `decode` is
`false` (a history fetched for replay stays as the server stores it). -/
def call (c : Client) (rpc : String) {Req Res : Type} [Protobuf.ProtoMessage Req]
    [Protobuf.ProtoMessage Res] [ReflectMessage Req] [ReflectMessage Res] (req : Req)
    (decode := true) : IO (Except RpcError Res) := do
  let reqBytes ← protoErr s!"{rpc} request" (Protobuf.encode req)
  let reqBytes ← PayloadCodec.encodeMessage c.codecs (messageDescriptor Req) reqBytes
  let bytes ← Bridge.Client.call c.raw rpc reqBytes
  let status := if h : 0 < bytes.size then bytes[0].toNat else 0
  let body := bytes.extract 1 bytes.size
  if status == 0 then
    let body ← if decode then PayloadCodec.decodeMessage c.codecs (messageDescriptor Res) body else pure body
    return .ok (← protoErr s!"{rpc} response" (Protobuf.decode body))
  else
    let len := if body.size ≥ 4 then
      body[0]!.toNat + body[1]!.toNat * 256 + body[2]!.toNat * 65536 + body[3]!.toNat * 16777216 else 0
    let msg := body.extract 4 (4 + len)
    return .error { code := status, msg := String.fromUTF8? msg |>.getD "(not UTF-8)"
                    details := body.extract (4 + len) body.size }

open Protobuf.Reflection (ReflectMessage) in
/-- `call`, with the server's error thrown as an `IO` error. -/
def call! (c : Client) (rpc : String) {Req Res : Type} [Protobuf.ProtoMessage Req]
    [Protobuf.ProtoMessage Res] [ReflectMessage Req] [ReflectMessage Res] (req : Req)
    (decode := true) : IO Res := do
  match ← c.call rpc req decode with
  | .ok r => pure r
  | .error e => throw (IO.userError s!"{rpc}: {e}")

/-- A random UUID (version 4), as Temporal's request ids. -/
def uuid : IO String := do
  let b ← IO.getRandomBytes 16
  let b := (b.set! 6 ((b[6]! &&& 0x0f) ||| 0x40)).set! 8 ((b[8]! &&& 0x3f) ||| 0x80)
  let hex (i : Nat) : String :=
    let n := b[i]!.toNat
    String.ofList [Nat.digitChar (n / 16), Nat.digitChar (n % 16)]
  let part (lo hi : Nat) := String.join ((List.range (hi - lo)).map (hex <| lo + ·))
  return s!"{part 0 4}-{part 4 6}-{part 6 8}-{part 8 10}-{part 10 16}"

/-- The start request for a workflow type with encoded input. -/
def startRequest («namespace» identity : String) (workflowType : String) (input : Array Payload)
    (o : StartOptions) (requestId : String) : workflowservice.v1.StartWorkflowExecutionRequest :=
  { «namespace»
    workflow_id := o.id
    workflow_type := some { name := workflowType }
    task_queue := some { name := o.taskQueue }
    input := some { payloads := input }
    workflow_execution_timeout := o.executionTimeoutMs.map Machine.duration
    workflow_run_timeout := o.runTimeoutMs.map Machine.duration
    workflow_task_timeout := o.taskTimeoutMs.map Machine.duration
    identity
    request_id := requestId
    workflow_id_reuse_policy := if o.allowDuplicate then .WORKFLOW_ID_REUSE_POLICY_ALLOW_DUPLICATE
      else .WORKFLOW_ID_REUSE_POLICY_ALLOW_DUPLICATE_FAILED_ONLY
    workflow_id_conflict_policy := match o.onConflict with
      | .fail => .WORKFLOW_ID_CONFLICT_POLICY_FAIL
      | .useExisting => .WORKFLOW_ID_CONFLICT_POLICY_USE_EXISTING
      | .terminateExisting => .WORKFLOW_ID_CONFLICT_POLICY_TERMINATE_EXISTING
    retry_policy := o.retry.map Machine.retryPolicy
    memo := if o.memo.isEmpty then none else some (Fields.toMemo o.memo)
    search_attributes := if o.searchAttributes.isEmpty then none
      else some (SearchAttributes.toProto o.searchAttributes)
    header := if o.headers.isEmpty then none else some (Fields.toHeader o.headers) }

/-- Start a workflow by type name with encoded input. -/
def startRaw (c : Client) (workflowType : String) (input : Array Payload) (o : StartOptions) :
    IO (WorkflowHandle Payload) := do
  let res : workflowservice.v1.StartWorkflowExecutionResponse ←
    c.call! "StartWorkflowExecution" (startRequest c.namespace c.identity workflowType input o (← uuid))
  return { client := c, workflowId := o.id, runId := res.run_id, output := Codec.payload }

/-- Start a workflow; the handle's `result` decodes with the definition's codec. -/
def start {In Out : Type} (c : Client) (d : Workflow.Definition In Out) (input : In)
    (o : StartOptions) : IO (WorkflowHandle Out) := do
  let h ← c.startRaw d.name #[d.input.encode input] o
  return { h with output := d.output }

/-- The signal-with-start request: the start request's fields, plus the
signal. A conflict policy of `.fail` is left to the server's default, which
signals the running run (failing would defeat the call). -/
def signalWithStartRequest («namespace» identity : String) (workflowType : String)
    (input : Array Payload) (o : StartOptions) (requestId : String) (signalName : String)
    (signalInput : Array Payload) : workflowservice.v1.SignalWithStartWorkflowExecutionRequest :=
  let s := startRequest «namespace» identity workflowType input o requestId
  { «namespace», workflow_id := s.workflow_id, workflow_type := s.workflow_type
    task_queue := s.task_queue, input := s.input
    workflow_execution_timeout := s.workflow_execution_timeout
    workflow_run_timeout := s.workflow_run_timeout
    workflow_task_timeout := s.workflow_task_timeout
    identity, request_id := requestId
    workflow_id_reuse_policy := s.workflow_id_reuse_policy
    workflow_id_conflict_policy := if o.onConflict == .fail then .WORKFLOW_ID_CONFLICT_POLICY_UNSPECIFIED
      else s.workflow_id_conflict_policy
    signal_name := signalName, signal_input := some { payloads := signalInput }
    retry_policy := s.retry_policy, memo := s.memo, search_attributes := s.search_attributes
    header := s.header }

/-- Signal the running workflow with id `o.id`, or start it and signal it in
one step: no race between "is it running?" and "start it". The workflow
sees the signal before its first wait. The handle is for the run that got
the signal. `o.onConflict := .terminateExisting` starts a new run anyway;
`.fail` and `.useExisting` both signal the running one. -/
def signalWithStartRaw (c : Client) (workflowType : String) (input : Array Payload)
    (o : StartOptions) (signalName : String) (signalInput : Array Payload) :
    IO (WorkflowHandle Payload) := do
  let res : workflowservice.v1.SignalWithStartWorkflowExecutionResponse ←
    c.call! "SignalWithStartWorkflowExecution"
      (signalWithStartRequest c.namespace c.identity workflowType input o (← uuid) signalName signalInput)
  return { client := c, workflowId := o.id, runId := res.run_id, output := Codec.payload }

/-- `signalWithStartRaw`, typed by the workflow and signal definitions. -/
def signalWithStart {In Out SIn : Type} (c : Client) (d : Workflow.Definition In Out) (input : In)
    (o : StartOptions) (s : Signal.Definition SIn) (signalInput : SIn) : IO (WorkflowHandle Out) := do
  let h ← c.signalWithStartRaw d.name #[d.input.encode input] o s.name #[s.input.encode signalInput]
  return { h with output := d.output }

/-- A handle to an existing workflow; `runId := ""` = its latest run. -/
def handle {In Out : Type} (c : Client) (d : Workflow.Definition In Out) (workflowId : String)
    (runId := "") : WorkflowHandle Out :=
  { client := c, workflowId, runId, output := d.output }

/-- One page of the runs that match a visibility `query` (e.g.
`WorkflowType = 'greeting' AND ExecutionStatus = 'Running'`; empty = all
runs of the namespace), newest first. Start with an empty `pageToken` and
pass each page's `nextPageToken` on until it is empty. A query the server
rejects throws. -/
def listPage (c : Client) (query := "") (pageSize := 100) (pageToken := ByteArray.empty) :
    IO WorkflowPage := do
  let res : workflowservice.v1.ListWorkflowExecutionsResponse ←
    c.call! "ListWorkflowExecutions"
      ({ «namespace» := c.namespace, page_size := Int32.ofNat pageSize,
         next_page_token := pageToken, query } : workflowservice.v1.ListWorkflowExecutionsRequest)
  return { workflows := res.executions.map .ofInfo, nextPageToken := res.next_page_token }

/-- The runs that match `query` (see `listPage`), following the pages; at most
`limit` of them. Use `handle` with a run's `workflowId` and `runId` to act
on it. -/
def list (c : Client) (query := "") (limit := 1000) : IO (Array WorkflowDescription) := do
  let mut out := #[]
  let mut token := ByteArray.empty
  -- Each round fetches at least one run or stops, so `limit` rounds suffice.
  for _ in [0:limit] do
    let page ← c.listPage query (pageSize := min 1000 (limit - out.size)) token
    out := out ++ page.workflows.take (limit - out.size)
    token := page.nextPageToken
    if token.isEmpty || page.workflows.isEmpty || out.size ≥ limit then break
  return out

/-- How many runs match `query` (see `listPage`). A query the server
rejects throws. -/
def count (c : Client) (query := "") : IO Nat := do
  let res : workflowservice.v1.CountWorkflowExecutionsResponse ←
    c.call! "CountWorkflowExecutions"
      ({ «namespace» := c.namespace, query } : workflowservice.v1.CountWorkflowExecutionsRequest)
  return res.count.toInt.toNat

end Client

/-- How a run closed, read from its close event. -/
inductive Closed where
  | done (outcome : Except Failure Payload)
  /-- Continued as new, or retried / restarted (cron) as `runId`. -/
  | next (runId : String)

/-- The outcome of a run's close event; `none` for other events. A run that
continued as new, or is retried or restarted by its schedule, leads to the
next run. -/
def Closed.ofEvent (e : history.v1.HistoryEvent) : Option Closed :=
  let follow (next : String) (c : Closed) := if next.isEmpty then c else .next next
  match e.attributes with
  | some (.workflow_execution_completed_event_attributes a) =>
    let p := (a.result.map (·.payloads[0]?)).join.getD Payload.null
    some (follow a.new_execution_run_id (.done (.ok p)))
  | some (.workflow_execution_failed_event_attributes a) =>
    let f := (a.failure.map Failure.ofProto).getD { msg := "Workflow failed" }
    some (follow a.new_execution_run_id (.done (.error f)))
  | some (.workflow_execution_timed_out_event_attributes a) =>
    some (follow a.new_execution_run_id (.done (.error
      { msg := "Workflow timed out", source := "", info := .timeout .TIMEOUT_TYPE_START_TO_CLOSE })))
  | some (.workflow_execution_canceled_event_attributes a) =>
    some (.done (.error { msg := "Workflow canceled", source := ""
                          info := .canceled ((a.details.map (·.payloads)).getD #[]) }))
  | some (.workflow_execution_terminated_event_attributes a) =>
    some (.done (.error { msg := if a.reason.isEmpty then "Workflow terminated" else a.reason
                          source := "", info := .terminated }))
  | some (.workflow_execution_continued_as_new_event_attributes a) => some (.next a.new_execution_run_id)
  | _ => none

namespace WorkflowHandle

variable {Out : Type}

/-- The events of a run's history, page by page from `token`; with
`closeOnly`, waits (long-polls) for the close event and returns only it.
Payloads are decoded with the client's codecs unless `decode` is `false`. -/
def history (h : WorkflowHandle Out) (runId : String) (closeOnly : Bool) (decode := true) :
    IO (Array history.v1.HistoryEvent) := do
  let mut events := #[]
  let mut token := ByteArray.empty
  repeat
    let res : workflowservice.v1.GetWorkflowExecutionHistoryResponse ←
      h.client.call! "GetWorkflowExecutionHistory"
        ({ «namespace» := h.client.namespace
           execution := some { workflow_id := h.workflowId, run_id := runId }
           next_page_token := token
           wait_new_event := closeOnly
           history_event_filter_type := if closeOnly then .HISTORY_EVENT_FILTER_TYPE_CLOSE_EVENT
             else .HISTORY_EVENT_FILTER_TYPE_ALL_EVENT } : workflowservice.v1.GetWorkflowExecutionHistoryRequest)
        decode
    events := events ++ ((res.history.map (·.events)).getD #[])
    token := res.next_page_token
    if token.isEmpty || (closeOnly && !events.isEmpty) then break
  return events

/-- Wait for the workflow to close and return its result, following runs
that continue as new or are retried. A run that failed, timed out, was
canceled or terminated gives its `Failure`; a result that does not decode,
a `DecodeError`. -/
partial def resultRaw (h : WorkflowHandle Out) : IO (Except Failure Payload) := do
  let rec go (runId : String) : IO (Except Failure Payload) := do
    let events ← h.history runId (closeOnly := true)
    match events.findSome? Closed.ofEvent with
    | some (.done o) => return o
    | some (.next r) => go r
    | none => throw (IO.userError s!"workflow {h.workflowId}: no close event in {events.size} event(s)")
  go h.runId

/-- `resultRaw`, decoded with the handle's codec. -/
def result (h : WorkflowHandle Out) : IO (Except Failure Out) := do
  return (← h.resultRaw) >>= fun p => (h.output.decode p).mapError fun e =>
    .application s!"cannot decode result of workflow {h.workflowId}: {e}" "DecodeError"
      (nonRetryable := true)

/-- The complete history of the handle's run, as an encoded
`temporal.api.history.v1.History` (what `Replay` reads), with its payloads
as the server stores them (encoded by the codecs that wrote them). -/
def fetchHistory (h : WorkflowHandle Out) : IO ByteArray := do
  let events ← h.history h.runId (closeOnly := false) (decode := false)
  match Protobuf.encode ({ events } : history.v1.History) with
  | .ok b => pure b
  | .error e => throw (IO.userError s!"encoding history: {repr e}")

/-- Describe the handle's run. -/
def describe (h : WorkflowHandle Out) : IO WorkflowDescription := do
  let res : workflowservice.v1.DescribeWorkflowExecutionResponse ←
    h.client.call! "DescribeWorkflowExecution"
      ({ «namespace» := h.client.namespace
         execution := some { workflow_id := h.workflowId, run_id := h.runId } } :
        workflowservice.v1.DescribeWorkflowExecutionRequest)
  return .ofInfo (res.workflow_execution_info.getD {})

/-- The workflow's execution for calls that act on it: the latest run of the
chain the handle's run belongs to (so a run that continued as new is still
reached), or the latest run of the id if the handle has no run. -/
private def target (h : WorkflowHandle Out) : common.v1.WorkflowExecution × String :=
  ({ workflow_id := h.workflowId, run_id := "" }, h.runId)

/-- Ask the workflow to cancel. The request reaches the workflow as one-shot
cancellation (see `Wf.isCancelRequested`); it decides how to end, and
`result` then gives a cancellation if it closes as Canceled. -/
def cancel (h : WorkflowHandle Out) (reason := "") : IO Unit := do
  let (execution, firstRun) := h.target
  let _ : workflowservice.v1.RequestCancelWorkflowExecutionResponse ←
    h.client.call! "RequestCancelWorkflowExecution"
      ({ «namespace» := h.client.namespace, workflow_execution := some execution
         first_execution_run_id := firstRun, identity := h.client.identity
         request_id := ← Client.uuid, reason } :
        workflowservice.v1.RequestCancelWorkflowExecutionRequest)

/-- End the workflow at once, without running any of its code; `result`
then gives a termination. -/
def terminate (h : WorkflowHandle Out) (reason := "") : IO Unit := do
  let (execution, firstRun) := h.target
  let _ : workflowservice.v1.TerminateWorkflowExecutionResponse ←
    h.client.call! "TerminateWorkflowExecution"
      ({ «namespace» := h.client.namespace, workflow_execution := some execution
         first_execution_run_id := firstRun, identity := h.client.identity, reason } :
        workflowservice.v1.TerminateWorkflowExecutionRequest)

/-- Send a signal. It returns once the server has recorded the signal; the
workflow handles it at its next workflow task. Input is encoded with the
definition's codec, as the workflow's handler decodes it. -/
def signal {In : Type} (h : WorkflowHandle Out) (d : Signal.Definition In) (input : In) :
    IO Unit := do
  let (execution, _) := h.target
  let _ : workflowservice.v1.SignalWorkflowExecutionResponse ←
    h.client.call! "SignalWorkflowExecution"
      ({ «namespace» := h.client.namespace, workflow_execution := some { execution with run_id := h.runId }
         signal_name := d.name, input := some { payloads := #[d.input.encode input] }
         identity := h.client.identity, request_id := ← Client.uuid } :
        workflowservice.v1.SignalWorkflowExecutionRequest)

/-- How a query call ended, before decoding (see `query`). -/
def queryOutcome (name : String) (r : Except RpcError workflowservice.v1.QueryWorkflowResponse) :
    Except RpcError (Except Failure Payload) :=
  match r with
  | .error { code := 3, msg, .. } =>
    -- The server reports a query that the workflow failed (unknown query,
    -- handler error, input that does not decode) as INVALID_ARGUMENT, as the
    -- other SDKs read it.
    .ok (.error (.application msg "QueryFailed"))
  | .error e => .error e
  | .ok res => match res.query_rejected with
    | some r => .ok (.error (.application
        s!"query {name} rejected: workflow is {repr (WorkflowStatus.ofProto r.status)}" "QueryRejected"))
    | none => .ok (.ok (((res.query_result.map (·.payloads[0]?)).join).getD Payload.null))

/-- Ask the workflow a query and decode the answer. A query the workflow
fails (no such query, input that does not decode), or an answer that does
not decode, is a `Failure` of type `QueryFailed` or `DecodeError`. A query
needs a worker for the workflow: on a closed run, the worker replays its
history to answer. -/
def query {In R : Type} (h : WorkflowHandle Out) (d : Query.Definition In R) (input : In) :
    IO (Except Failure R) := do
  let (execution, _) := h.target
  let r ← h.client.call "QueryWorkflow"
    ({ «namespace» := h.client.namespace, execution := some { execution with run_id := h.runId }
       query := some { query_type := d.name, query_args := some { payloads := #[d.input.encode input] } } } :
      workflowservice.v1.QueryWorkflowRequest)
  match queryOutcome d.name r with
  | .error e => throw (IO.userError s!"QueryWorkflow: {e}")
  | .ok o => return o >>= fun p => (d.output.decode p).mapError fun e =>
    .application s!"cannot decode answer to query {d.name}: {e}" "DecodeError" (nonRetryable := true)

end WorkflowHandle

/-- An update sent to a workflow, typed by its result. -/
structure UpdateHandle (Out : Type) where
  client : Client
  workflowId : String
  /-- The run that accepted the update. -/
  runId : String
  updateId : String
  name : String
  output : Codec Out
  /-- The outcome, if the server returned it with the call that sent the
  update (always for a rejected update). -/
  known : Option (Except Failure Payload) := none

/-- An update's outcome: its result, or why it was rejected or failed. -/
def updateOutcome (o : update.v1.Outcome) : Option (Except Failure Payload) :=
  match o.value with
  | some (.success ps) => some (.ok (ps.payloads[0]?.getD Payload.null))
  | some (.failure f) => some (.error (Failure.ofProto f))
  | none => none

/-- Lifecycle stages in order (the enum's own numbers). -/
private def stageRank : enums.v1.UpdateWorkflowExecutionLifecycleStage → Nat
  | .UPDATE_WORKFLOW_EXECUTION_LIFECYCLE_STAGE_ADMITTED => 1
  | .UPDATE_WORKFLOW_EXECUTION_LIFECYCLE_STAGE_ACCEPTED => 2
  | .UPDATE_WORKFLOW_EXECUTION_LIFECYCLE_STAGE_COMPLETED => 3
  | _ => 0

namespace UpdateHandle

variable {Out : Type}

/-- Wait for the update's outcome (long-polling the server) without decoding. -/
partial def resultRaw (u : UpdateHandle Out) : IO (Except Failure Payload) := do
  if let some o := u.known then return o
  let req : workflowservice.v1.PollWorkflowExecutionUpdateRequest :=
    { «namespace» := u.client.namespace
      update_ref := some { workflow_execution := some { workflow_id := u.workflowId, run_id := u.runId }
                           update_id := u.updateId }
      identity := u.client.identity
      wait_policy := some { lifecycle_stage := .UPDATE_WORKFLOW_EXECUTION_LIFECYCLE_STAGE_COMPLETED } }
  let rec poll : IO (Except Failure Payload) := do
    -- The server answers without an outcome when its long poll times out.
    let res : workflowservice.v1.PollWorkflowExecutionUpdateResponse ←
      u.client.call! "PollWorkflowExecutionUpdate" req
    match res.outcome >>= updateOutcome with
    | some o => return o
    | none => poll
  poll

/-- Wait for the update's result and decode it. A rejected update (its
validator refused) or one whose handler failed gives that `Failure`. -/
def result (u : UpdateHandle Out) : IO (Except Failure Out) := do
  return (← u.resultRaw) >>= fun p => (u.output.decode p).mapError fun e =>
    .application s!"cannot decode result of update {u.name}: {e}" "DecodeError" (nonRetryable := true)

end UpdateHandle

namespace WorkflowHandle

variable {Out : Type}

/-- The update request: its id, name and input, waiting for `ACCEPTED`. -/
def updateRequest («namespace» identity : String) (execution : common.v1.WorkflowExecution)
    (firstRun : String) (updateId name : String) (input : Payload) :
    workflowservice.v1.UpdateWorkflowExecutionRequest :=
  { «namespace»
    workflow_execution := some execution
    first_execution_run_id := firstRun
    wait_policy := some { lifecycle_stage := .UPDATE_WORKFLOW_EXECUTION_LIFECYCLE_STAGE_ACCEPTED }
    request := some { «meta» := some { update_id := updateId, identity }
                      input := some { name, args := some { payloads := #[input] } } } }

/-- Send an update and return once the workflow has accepted or rejected
it; `result` gives its outcome. `updateId` names the update: sending the
same id again returns the same update instead of running it twice (default:
a fresh UUID). -/
partial def startUpdate {In R : Type} (h : WorkflowHandle Out) (d : Update.Definition In R) (input : In)
    (updateId : Option String := none) : IO (UpdateHandle R) := do
  let updateId ← match updateId with
    | some i => pure i
    | none => Client.uuid
  let (execution, firstRun) := h.target
  let req := updateRequest h.client.namespace h.client.identity execution firstRun updateId d.name (d.input.encode input)
  -- Until the update is durable (accepted, or rejected with an outcome),
  -- the server may answer early; sending it again is safe by its id.
  let rec send : IO workflowservice.v1.UpdateWorkflowExecutionResponse := do
    let res : workflowservice.v1.UpdateWorkflowExecutionResponse ←
      h.client.call! "UpdateWorkflowExecution" req
    if stageRank res.stage ≥ 2 || res.outcome.isSome then return res else send
  let res ← send
  let runId := ((res.update_ref >>= (·.workflow_execution)).map (·.run_id)).getD h.runId
  return { client := h.client, workflowId := h.workflowId, runId, updateId, name := d.name
           output := d.output, known := res.outcome >>= updateOutcome }

/-- Send an update and wait for its result (see `startUpdate`,
`UpdateHandle.result`). -/
def update {In R : Type} (h : WorkflowHandle Out) (d : Update.Definition In R) (input : In)
    (updateId : Option String := none) : IO (Except Failure R) := do
  (← h.startUpdate d input updateId).result

/-- The event types of the handle's run, in order (for tests and tools). -/
def eventTypes (h : WorkflowHandle Out) : IO (Array enums.v1.EventType) :=
  return (← h.history h.runId (closeOnly := false)).map (·.event_type)

end WorkflowHandle

namespace Client

/-- The update-with-start request: a start and an update in one call. A
conflict policy of `.fail` is sent as "use the running run" (failing would
defeat the call). -/
def updateWithStartRequest («namespace» identity : String) (workflowType : String) (input : Array Payload)
    (o : StartOptions) (requestId updateId updateName : String) (updateInput : Payload) :
    workflowservice.v1.ExecuteMultiOperationRequest :=
  let start := startRequest «namespace» identity workflowType input o requestId
  let start := { start with workflow_id_conflict_policy :=
    if o.onConflict == .fail then .WORKFLOW_ID_CONFLICT_POLICY_USE_EXISTING else start.workflow_id_conflict_policy }
  let upd := WorkflowHandle.updateRequest «namespace» identity { workflow_id := o.id } "" updateId updateName
    updateInput
  { «namespace»
    operations := #[{ operation := some (.start_workflow start) }, { operation := some (.update_workflow upd) }] }

/-- Send an update to the running workflow with id `o.id`, or start it and
send the update, in one call; return once the workflow has accepted or
rejected the update. Gives the workflow's handle, whether this call started
it, and the update's handle. A rejected update leaves a run it started
running. `o.onConflict := .terminateExisting` starts a new run anyway;
`.fail` and `.useExisting` both update the running one. A failed call
throws the error of the operation that caused it (`RpcError.cause`). -/
partial def startUpdateWithStartRaw (c : Client) (workflowType : String) (input : Array Payload)
    (o : StartOptions) (updateName : String) (updateInput : Payload) (updateId : Option String := none) :
    IO (WorkflowHandle Payload × Bool × UpdateHandle Payload) := do
  let updateId ← match updateId with
    | some i => pure i
    | none => uuid
  let req := updateWithStartRequest c.namespace c.identity workflowType input o (← uuid) updateId updateName updateInput
  -- As in `startUpdate`: until the update is durable the server may answer
  -- early; sending the same request again is safe by its request and update ids.
  let rec send : IO (workflowservice.v1.StartWorkflowExecutionResponse ×
      workflowservice.v1.UpdateWorkflowExecutionResponse) := do
    match ← c.call "ExecuteMultiOperation" req with
    | .error e => throw (IO.userError s!"update-with-start: {e.cause}")
    | .ok (res : workflowservice.v1.ExecuteMultiOperationResponse) =>
      let r := fun i => (res.responses[i]?.map (·.response)).getD none
      match r 0, r 1 with
      | some (workflowservice.v1.ExecuteMultiOperationResponse.Response.response_Type.start_workflow s),
        some (workflowservice.v1.ExecuteMultiOperationResponse.Response.response_Type.update_workflow u) =>
        if stageRank u.stage ≥ 2 || u.outcome.isSome then return (s, u) else send
      | _, _ => throw (IO.userError "update-with-start: unexpected response")
  let (s, u) ← send
  let runId := ((u.update_ref >>= (·.workflow_execution)).map (·.run_id)).getD s.run_id
  return ({ client := c, workflowId := o.id, runId, output := Codec.payload }, s.started,
          { client := c, workflowId := o.id, runId, updateId, name := updateName
            output := Codec.payload, known := u.outcome >>= updateOutcome })

/-- `startUpdateWithStartRaw`, typed by the workflow and update definitions. -/
def startUpdateWithStart {In Out UIn R : Type} (c : Client) (d : Workflow.Definition In Out) (input : In)
    (o : StartOptions) (u : Update.Definition UIn R) (updateInput : UIn) (updateId : Option String := none) :
    IO (WorkflowHandle Out × Bool × UpdateHandle R) := do
  let (h, started, uh) ← c.startUpdateWithStartRaw d.name #[d.input.encode input] o u.name
    (u.input.encode updateInput) updateId
  return ({ h with output := d.output }, started, { uh with output := u.output })

/-- `startUpdateWithStart`, then wait for the update's result. -/
def updateWithStart {In Out UIn R : Type} (c : Client) (d : Workflow.Definition In Out) (input : In)
    (o : StartOptions) (u : Update.Definition UIn R) (updateInput : UIn) (updateId : Option String := none) :
    IO (WorkflowHandle Out × Except Failure R) := do
  let (h, _, uh) ← c.startUpdateWithStart d input o u updateInput updateId
  return (h, ← uh.result)

end Client

namespace Client

/-- Start a workflow and wait for its result. -/
def execute {In Out : Type} (c : Client) (d : Workflow.Definition In Out) (input : In)
    (o : StartOptions) : IO (Except Failure Out) := do
  (← c.start d input o).result

end Client

end Temporal
