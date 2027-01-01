import Temporal.Machine

/-!
# Testing workflows without a server

`Testing.run` runs a `Workflow` in a unit test: no Temporal server, no Core,
no bridge, no real time. It stands in for Core and the server and drives the
real interpreter, `Machine.activate`, the function the worker calls:

* it sends the activations Core would send (start, timer fired, activity or
  child workflow resolved, signal, update, query, cancel request), each with
  the simulated time as its timestamp;
* it answers the commands the workflow issues: activities, local activities
  and child workflows from **stubs** given by the test, timers on a
  **simulated clock** that jumps to the next thing due (time skipping), so a
  workflow that sleeps a day finishes in microseconds;
* it delivers the test's **messages** (signals, updates, queries, a cancel
  request) at the simulated times the test gives.

The result is the workflow's ending (completed, failed, cancelled, continued
as new, or stuck waiting), the commands of every activation, the calls the
workflow made, the answers to updates and queries, and, if the test asks for
it, the final state.

This module imports no bridge, so a test executable that uses only it links
no Rust and needs no Cargo.

## What it does not check

Core's own behavior (its state machines, replay, the server's history) is
not simulated beyond what the interpreter sees: the harness answers in the
simplest way Core would. Cancelling an activity, local activity or child
resolves it at once as cancelled, whatever its cancellation type; a child
starts at once; stubs never ask for a local activity backoff. Replay tests
(`replay-test`) and the integration test keep checking Core and the server.

```
def r := Testing.run order
  (stubs := [composeGreetingDef.stub fun name => s!"Hello, {name}!"])
  (messages := [(1000, addItem.message "apple"), (2000, approve.message "u1" ())])
#eval r.ending   -- completed "Hello, apple!"
```
-/

open Temporal.Machine
open coresdk.workflow_activation (WorkflowActivation WorkflowActivationJob)
open coresdk.workflow_commands (WorkflowCommand)

namespace Temporal

namespace Testing

/-! ## Stubs -/

/-- What a call is: an activity, a local activity or a child workflow. -/
inductive CallKind where
  | activity | localActivity | child
  deriving BEq, DecidableEq, Repr, Inhabited

instance : ToString CallKind where
  toString
    | .activity => "activity"
    | .localActivity => "local activity"
    | .child => "child workflow"

/-- How a stubbed call ends: its outcome, after `afterMs` milliseconds of
simulated time (0: in the next activation). A failure is the error the
activity or child raised; the harness wraps it as the server does (in an
activity or child workflow failure), unless it is one already. -/
structure Reply where
  outcome : Outcome
  afterMs : Nat := 0

/-- Answers the calls of one activity, local activity or child workflow
type, from their arguments. -/
structure Stub where
  kind : CallKind
  type : String
  reply : Array Payload → Reply

/-- A stub for an activity type over raw payloads. -/
def Stub.activity (type : String) (f : Array Payload → Outcome) (afterMs : Nat := 0) : Stub :=
  { kind := .activity, type, reply := fun args => { outcome := f args, afterMs } }

/-- A stub for a local activity type over raw payloads. -/
def Stub.localActivity (type : String) (f : Array Payload → Outcome) (afterMs : Nat := 0) : Stub :=
  { kind := .localActivity, type, reply := fun args => { outcome := f args, afterMs } }

/-- A stub for a child workflow type over raw payloads. -/
def Stub.child (type : String) (f : Array Payload → Outcome) (afterMs : Nat := 0) : Stub :=
  { kind := .child, type, reply := fun args => { outcome := f args, afterMs } }

/-- Decode a typed stub's input, run `f`, encode its result. -/
def typedReply {In Out : Type} (name : String) (input : Codec In) (output : Codec Out)
    (f : In → Except Failure Out) (args : Array Payload) : Outcome :=
  match input.decode (inputPayload args) with
  | .ok x => (f x).map output.encode
  | .error e => .error (.application s!"stub of {name}: cannot decode input: {e}" "DecodeError" true)

end Testing

/-- A stub for this activity that may fail: `f` gets the decoded input. -/
def Activity.Definition.stubExcept {In Out : Type} (d : Activity.Definition In Out)
    (f : In → Except Failure Out) (afterMs : Nat := 0) : Testing.Stub :=
  .activity d.name (Testing.typedReply d.name d.input d.output f) afterMs

/-- A stub for this activity: `f` computes the result from the decoded input. -/
def Activity.Definition.stub {In Out : Type} (d : Activity.Definition In Out)
    (f : In → Out) (afterMs : Nat := 0) : Testing.Stub :=
  d.stubExcept (fun x => .ok (f x)) afterMs

/-- A stub for this activity called as a local activity, that may fail. -/
def Activity.Definition.localStubExcept {In Out : Type} (d : Activity.Definition In Out)
    (f : In → Except Failure Out) (afterMs : Nat := 0) : Testing.Stub :=
  .localActivity d.name (Testing.typedReply d.name d.input d.output f) afterMs

/-- A stub for this activity called as a local activity. -/
def Activity.Definition.localStub {In Out : Type} (d : Activity.Definition In Out)
    (f : In → Out) (afterMs : Nat := 0) : Testing.Stub :=
  d.localStubExcept (fun x => .ok (f x)) afterMs

/-- A stub for this workflow called as a child workflow, that may fail. -/
def Workflow.Definition.stubExcept {In Out : Type} (d : Workflow.Definition In Out)
    (f : In → Except Failure Out) (afterMs : Nat := 0) : Testing.Stub :=
  .child d.name (Testing.typedReply d.name d.input d.output f) afterMs

/-- A stub for this workflow called as a child workflow. -/
def Workflow.Definition.stub {In Out : Type} (d : Workflow.Definition In Out)
    (f : In → Out) (afterMs : Nat := 0) : Testing.Stub :=
  d.stubExcept (fun x => .ok (f x)) afterMs

namespace Testing

/-! ## Messages -/

/-- Something a client sends the run. -/
inductive Message where
  | signal (name : String) (args : Array Payload)
  /-- An update; `id` names its answer in the result. -/
  | update (id name : String) (args : Array Payload)
  /-- A query; `id` names its answer in the result. -/
  | query (id name : String) (args : Array Payload)
  /-- A cancel request. -/
  | cancel

end Testing

/-- This signal with input `x`, as a test message. -/
def Signal.Definition.message {In : Type} (d : Signal.Definition In) (x : In) : Testing.Message :=
  .signal d.name #[d.input.encode x]

/-- This update with input `x`, as a test message; `id` names its answer. -/
def Update.Definition.message {In Out : Type} (d : Update.Definition In Out) (id : String) (x : In) :
    Testing.Message :=
  .update id d.name #[d.input.encode x]

/-- This query with input `x`, as a test message; `id` names its answer. -/
def Query.Definition.message {In Out : Type} (d : Query.Definition In Out) (id : String) (x : In) :
    Testing.Message :=
  .query id d.name #[d.input.encode x]

namespace Testing

/-! ## Result -/

/-- A call the workflow made, as the harness answered it. -/
structure Call where
  kind : CallKind
  type : String
  args : Array Payload
  /-- The command's sequence number. -/
  seq : UInt32
  /-- When it was made: milliseconds of simulated time since the start. -/
  atMs : Nat
  /-- A child's workflow id (empty otherwise). -/
  workflowId : String := ""

/-- A payload as text: its data if it is UTF-8 (JSON is shown as JSON),
`null` for none. -/
def payloadText (p : Payload) : String :=
  if p.data.isEmpty then "null" else (String.fromUTF8? p.data).getD s!"<{p.data.size} bytes>"

def argsText (args : Array Payload) : String :=
  "(" ++ ", ".intercalate (args.toList.map payloadText) ++ ")"

def Call.text (c : Call) : String :=
  let id := if c.workflowId.isEmpty then "" else s!" {c.workflowId}"
  s!"{c.kind} {c.type}{id}{argsText c.args} (operation {c.seq}, at {c.atMs} ms)"

/-- How the run ended. -/
inductive Ending where
  | completed (result : Payload)
  | failed (failure : Failure)
  /-- Closed as Canceled. -/
  | cancelled
  /-- Continued as new: the next run's type (empty = the same) and input. -/
  | continuedAsNew (workflowType : String) (args : Array Payload)
  /-- Still running, with nothing left to deliver: it waits for a message the
  test does not send, or for an operation that never ends. -/
  | waiting (reason : String)
  /-- The test is broken: a call without stub, an activation the interpreter
  failed, or more activations than `maxActivations`. -/
  | error (msg : String)
  deriving Inhabited

def Ending.text : Ending → String
  | .completed p => s!"completed {payloadText p}"
  | .failed f => s!"failed: {f.text}"
  | .cancelled => "cancelled"
  | .continuedAsNew t args =>
    s!"continued as new{if t.isEmpty then "" else " as " ++ t}{argsText args}"
  | .waiting r => s!"waiting: {r}"
  | .error e => s!"error: {e}"

instance : ToString Ending := ⟨Ending.text⟩

/-- Short text of a command, for tests that check order and kind. -/
def commandText (cmd : WorkflowCommand) : String :=
  match cmd.variant with
  | some (.start_timer t) => s!"timer {t.seq}: {(t.start_to_fire_timeout.map durationMs).getD 0} ms"
  | some (.cancel_timer t) => s!"cancel timer {t.seq}"
  | some (.schedule_activity a) => s!"activity {a.seq}: {a.activity_type}{argsText a.arguments}"
  | some (.request_cancel_activity a) => s!"cancel activity {a.seq}"
  | some (.schedule_local_activity a) =>
    s!"local activity {a.seq}: {a.activity_type}{argsText a.arguments}"
  | some (.request_cancel_local_activity a) => s!"cancel local activity {a.seq}"
  | some (.start_child_workflow_execution c) =>
    s!"child {c.seq}: {c.workflow_type} {c.workflow_id}{argsText c.input}"
  | some (.cancel_child_workflow_execution c) => s!"cancel child {c.child_workflow_seq}"
  | some (.complete_workflow_execution r) => s!"complete {payloadText (r.result.getD Payload.null)}"
  | some (.fail_workflow_execution f) => s!"fail: {((f.failure.map Failure.ofProto).getD (.application "")).text}"
  | some (.cancel_workflow_execution _) => "cancel workflow"
  | some (.continue_as_new_workflow_execution c) =>
    s!"continue as new{if c.workflow_type.isEmpty then "" else " as " ++ c.workflow_type}{argsText c.arguments}"
  | some (.update_response u) => s!"update {u.protocol_instance_id}: " ++ match u.response with
    | some (.accepted _) => "accepted"
    | some (.rejected f) => s!"rejected: {f.«message»}"
    | some (.completed p) => s!"completed {payloadText p}"
    | none => "no response"
  | some (.respond_to_query q) => s!"query {q.query_id}: " ++ match q.variant with
    | some (.succeeded r) => payloadText (r.response.getD Payload.null)
    | some (.failed f) => s!"error: {f.«message»}"
    | none => "no answer"
  | some (.set_patch_marker m) => s!"patch {m.patch_id}{if m.deprecated then " (deprecated)" else ""}"
  | some (.upsert_workflow_search_attributes _) => "upsert search attributes"
  | some (.modify_workflow_properties _) => "upsert memo"
  | _ => "other command"

/-- Short text of an activation job. -/
def jobText (j : WorkflowActivationJob) : String :=
  match j.variant with
  | some (.initialize_workflow i) => s!"start {i.workflow_type}{argsText i.arguments}"
  | some (.fire_timer t) => s!"timer {t.seq} fired"
  | some (.resolve_activity r) => s!"{if r.is_local then "local activity" else "activity"} {r.seq} resolved"
  | some (.resolve_child_workflow_execution_start r) => s!"child {r.seq} started"
  | some (.resolve_child_workflow_execution r) => s!"child {r.seq} resolved"
  | some (.signal_workflow s) => s!"signal {s.signal_name}{argsText s.input}"
  | some (.do_update u) => s!"update {u.id}: {u.name}{argsText u.input}"
  | some (.query_workflow q) => s!"query {q.query_id}: {q.query_type}{argsText q.arguments}"
  | some (.cancel_workflow _) => "cancel requested"
  | _ => "other job"

/-- One activation: when, what it delivered, and the commands it produced. -/
structure Step where
  /-- Milliseconds of simulated time since the start. -/
  atMs : Nat
  jobs : List String
  commands : Array WorkflowCommand

/-- What a test run produced. -/
structure Result where
  ending : Ending
  /-- Every activation, in order. -/
  steps : Array Step := #[]
  /-- Every call the workflow made, in order. -/
  calls : Array Call := #[]
  /-- Answers to updates, by id: the result, or why it was rejected. -/
  updates : List (String × Except Failure Payload) := []
  /-- Answers to queries, by id. -/
  queries : List (String × Except String Payload) := []
  /-- Signals the run dropped (no handler, input that does not decode). -/
  droppedSignals : List String := []
  /-- The final state, as `observe` shows it (`none` if the run never started). -/
  state : Option Payload := none
  /-- Simulated time at the end, in milliseconds since the start. -/
  elapsedMs : Nat := 0
  deriving Inhabited

namespace Result

/-- The commands of each activation, as text. -/
def commands (r : Result) : List (List String) :=
  r.steps.toList.map fun s => s.commands.toList.map commandText

/-- The calls, as text. -/
def callTexts (r : Result) : List String := r.calls.toList.map Call.text

/-- The run's result decoded with `c`, or why there is none. -/
def output {α : Type} (r : Result) (c : Codec α) : Except String α :=
  match r.ending with
  | .completed p => c.decode p
  | e => .error e.text

/-- The answer to update `id`, decoded. -/
def update {In Out : Type} (r : Result) (d : Update.Definition In Out) (id : String) :
    Except String Out :=
  match r.updates.lookup id with
  | some (.ok p) => d.output.decode p
  | some (.error f) => .error s!"rejected: {f.text}"
  | none => .error s!"no answer to update {id}"

/-- The answer to query `id`, decoded. -/
def query {In Out : Type} (r : Result) (d : Query.Definition In Out) (id : String) :
    Except String Out :=
  match r.queries.lookup id with
  | some (.ok p) => d.output.decode p
  | some (.error e) => .error e
  | none => .error s!"no answer to query {id}"

end Result

/-! ## Simulation -/

/-- What a queued job answers, so a cancellation can take it back. -/
inductive Key where
  | timer (seq : UInt32)
  | activity (seq : UInt32)
  | localActivity (seq : UInt32)
  | childStart (seq : UInt32)
  | child (seq : UInt32)
  | message
  | lateMessage
  deriving BEq, DecidableEq, Repr

/-- A job due at a simulated time. -/
structure Due where
  atMs : Nat
  key : Key
  job : WorkflowActivationJob

/-- The harness's side of the run: Core's and the server's state, as far as
the workflow can see it. -/
structure Sim where
  nowMs : Nat := 0
  /-- Jobs to deliver, in the order they were queued. -/
  queue : List Due := []
  steps : Array Step := #[]
  calls : Array Call := #[]
  updates : List (String × Except Failure Payload) := []
  queries : List (String × Except String Payload) := []
  ending : Option Ending := none

def job (v : WorkflowActivationJob.variant_Type) : WorkflowActivationJob := { variant := some v }

def timestamp (ms : Nat) : google.protobuf.Timestamp :=
  { seconds := Int64.ofNat (ms / 1000), nanos := Int32.ofNat ((ms % 1000) * 1000000) }

def messageJob : Message → WorkflowActivationJob
  | .signal name args => job (.signal_workflow { signal_name := name, input := args })
  | .update id name args =>
    job (.do_update { id, protocol_instance_id := id, name, input := args, run_validator := true })
  | .query id name args => job (.query_workflow { query_id := id, query_type := name, arguments := args })
  | .cancel => job (.cancel_workflow { reason := "cancelled by the test" })

/-- Whether a message still reaches a run that has ended: queries and
updates do (an update is rejected), signals and cancel requests do not. -/
def Message.afterEnd : Message → Bool
  | .update .. | .query .. => true
  | _ => false

open temporal.api.enums.v1 (RetryState)

/-- An activity's failure as the server reports it: an activity failure whose
cause is the activity's own error. -/
def activityFailure (type : String) (seq : UInt32) (f : Failure) : Failure :=
  match f.info with
  | .activity .. => f
  | _ => { msg := "Activity task failed"
           info := .activity type (toString seq)
             (if f.nonRetryable then .RETRY_STATE_NON_RETRYABLE_FAILURE else .RETRY_STATE_MAXIMUM_ATTEMPTS_REACHED)
           cause := some f }

/-- A cancelled activity, as Core reports it. -/
def activityCancelled (type : String) (seq : UInt32) : Failure :=
  { msg := "Activity cancelled", info := .activity type (toString seq) .RETRY_STATE_CANCEL_REQUESTED
    cause := some (.canceled "Activity cancelled") }

def activityResolution (type : String) (seq : UInt32) : Outcome → coresdk.activity_result.ActivityResolution
  | .ok p => { status := some (.completed { result := some p }) }
  | .error f => { status := some (.failed { failure := some (activityFailure type seq f).toProto }) }

def activityJob (seq : UInt32) (isLocal : Bool) (res : coresdk.activity_result.ActivityResolution) :
    WorkflowActivationJob :=
  job (.resolve_activity { seq, result := some res, is_local := isLocal })

def childRunId (wfId : String) : String := wfId ++ "-run"

/-- A child workflow's failure as the server reports it. -/
def childFailure (type wfId : String) (f : Failure) : Failure :=
  match f.info with
  | .childWorkflow .. => f
  | _ => { msg := "Child Workflow execution failed"
           info := .childWorkflow type wfId (childRunId wfId)
             (if f.nonRetryable then .RETRY_STATE_NON_RETRYABLE_FAILURE else .RETRY_STATE_RETRY_POLICY_NOT_SET)
           cause := some f }

def childJob (seq : UInt32) (type wfId : String) : Outcome → WorkflowActivationJob
  | .ok p => job (.resolve_child_workflow_execution
      { seq, result := some { status := some (.completed { result := some p }) } })
  | .error f => job (.resolve_child_workflow_execution
      { seq, result := some { status := some (.failed { failure := some (childFailure type wfId f).toProto }) } })

def childCancelledJob (seq : UInt32) (type wfId : String) : WorkflowActivationJob :=
  job (.resolve_child_workflow_execution { seq, result := some { status := some (.cancelled
    { failure := some ({ msg := "Child Workflow execution cancelled"
                         info := .childWorkflow type wfId (childRunId wfId) .RETRY_STATE_CANCEL_REQUESTED
                         cause := some (.canceled "Child Workflow execution cancelled") } : Failure).toProto }) } })

namespace Sim

def enqueue (s : Sim) (afterMs : Nat) (key : Key) (j : WorkflowActivationJob) : Sim :=
  { s with queue := s.queue ++ [{ atMs := s.nowMs + afterMs, key, job := j }] }

/-- Take back the queued job of `key` (a cancelled operation). -/
def drop (s : Sim) (key : Key) : Sim := { s with queue := s.queue.filter (·.key != key) }

def fail (s : Sim) (msg : String) : Sim :=
  if s.ending.isSome then s else { s with ending := some (.error msg) }

def finish (s : Sim) (e : Ending) : Sim :=
  if s.ending.isSome then s else { s with ending := some e }

/-- The call `c` and its stub's reply. -/
def call (s : Sim) (stubs : List Stub) (c : Call) : Sim × Option Reply :=
  let s := { s with calls := s.calls.push c }
  match stubs.find? fun st => st.kind == c.kind && st.type == c.type with
  | some st => (s, some (st.reply c.args))
  | none => (s.fail s!"no stub for {c.text}", none)

/-- The type of the call with sequence number `seq`. -/
def typeOf (s : Sim) (seq : UInt32) : String × String :=
  match s.calls.find? (·.seq == seq) with
  | some c => (c.type, c.workflowId)
  | none => ("", "")

/-- Answer one command of the workflow. -/
def command (s : Sim) (stubs : List Stub) (cmd : WorkflowCommand) : Sim :=
  match cmd.variant with
  | some (.start_timer t) =>
    s.enqueue ((t.start_to_fire_timeout.map durationMs).getD 0) (.timer t.seq) (job (.fire_timer { seq := t.seq }))
  | some (.cancel_timer t) => s.drop (.timer t.seq)
  | some (.schedule_activity a) =>
    match s.call stubs { kind := .activity, type := a.activity_type, args := a.arguments, seq := a.seq,
                         atMs := s.nowMs } with
    | (s, some r) => s.enqueue r.afterMs (.activity a.seq)
        (activityJob a.seq false (activityResolution a.activity_type a.seq r.outcome))
    | (s, none) => s
  | some (.request_cancel_activity a) =>
    if s.queue.any (·.key == .activity a.seq) then
      (s.drop (.activity a.seq)).enqueue 0 (.activity a.seq) (activityJob a.seq false
        { status := some (.cancelled { failure := some (activityCancelled (s.typeOf a.seq).1 a.seq).toProto }) })
    else s
  | some (.schedule_local_activity a) =>
    match s.call stubs { kind := .localActivity, type := a.activity_type, args := a.arguments, seq := a.seq,
                         atMs := s.nowMs } with
    | (s, some r) => s.enqueue r.afterMs (.localActivity a.seq)
        (activityJob a.seq true (activityResolution a.activity_type a.seq r.outcome))
    | (s, none) => s
  | some (.request_cancel_local_activity a) =>
    if s.queue.any (·.key == .localActivity a.seq) then
      (s.drop (.localActivity a.seq)).enqueue 0 (.localActivity a.seq) (activityJob a.seq true
        { status := some (.cancelled { failure := some (activityCancelled (s.typeOf a.seq).1 a.seq).toProto }) })
    else s
  | some (.start_child_workflow_execution c) =>
    match s.call stubs { kind := .child, type := c.workflow_type, args := c.input, seq := c.seq,
                         atMs := s.nowMs, workflowId := c.workflow_id } with
    | (s, some r) =>
      (s.enqueue 0 (.childStart c.seq) (job (.resolve_child_workflow_execution_start
          { seq := c.seq, status := some (.succeeded { run_id := childRunId c.workflow_id }) }))).enqueue
        r.afterMs (.child c.seq) (childJob c.seq c.workflow_type c.workflow_id r.outcome)
    | (s, none) => s
  | some (.cancel_child_workflow_execution c) =>
    let seq := c.child_workflow_seq
    if s.queue.any (·.key == .child seq) then
      let (type, wfId) := s.typeOf seq
      (s.drop (.child seq)).enqueue 0 (.child seq) (childCancelledJob seq type wfId)
    else s
  | some (.complete_workflow_execution r) => s.finish (.completed (r.result.getD Payload.null))
  | some (.fail_workflow_execution f) =>
    s.finish (.failed ((f.failure.map Failure.ofProto).getD (.application "workflow failed")))
  | some (.cancel_workflow_execution _) => s.finish .cancelled
  | some (.continue_as_new_workflow_execution c) => s.finish (.continuedAsNew c.workflow_type c.arguments)
  | some (.update_response u) =>
    let answer : Option (Except Failure Payload) := match u.response with
      | some (.completed p) => some (.ok p)
      | some (.rejected f) => some (.error (Failure.ofProto f))
      | _ => none
    match answer with
    | some a => { s with updates := s.updates ++ [(u.protocol_instance_id, a)] }
    | none => s
  | some (.respond_to_query q) =>
    let answer : Except String Payload := match q.variant with
      | some (.succeeded r) => .ok (r.response.getD Payload.null)
      | some (.failed f) => .error f.«message»
      | none => .error "no answer"
    { s with queries := s.queries ++ [(q.query_id, answer)] }
  | _ => s

/-- After the run has ended, only queries and updates are still delivered. -/
def afterEnd (s : Sim) : Sim :=
  if s.ending.isSome then { s with queue := s.queue.filter (·.key == .lateMessage) } else s

end Sim

/-- What the run waits for, for an ending of `.waiting`. -/
def waitReason (st : Option RunState) : String :=
  match st with
  | some s => match s.run.blocked with
    | .waiting hs _ _ =>
      s!"for operation(s) {", ".intercalate (hs.map (toString ·.seq))}"
    | .condition .. => "for a condition on its state (`Wf.waitUntil`)"
    | .finished => "nothing (it has finished)"
  | none => "the run is not cached"

/-- Name of the query the harness adds to read the final state. -/
def stateQuery : String := "__temporal_testing_state"

/-- The run's final state, through the added query. -/
def finalState (st : Option RunState) : Option Payload :=
  st.bind fun s => match (answerQuery (some s) { query_id := "", query_type := stateQuery }).variant with
    | some (.respond_to_query q) => match q.variant with
      | some (.succeeded r) => r.response
      | _ => none
    | _ => none

/-- Options of a test run. -/
structure Options where
  /-- Simulated time of the start, milliseconds since the Unix epoch
  (default 2026-01-01T00:00:00Z). `Wf.now` returns it plus the time passed. -/
  startTimeMs : Nat := 1767225600000
  workflowId : String := "test-workflow"
  runId : String := "test-run"
  taskQueue : String := "test"
  «namespace» : String := "default"
  /-- Seed of the run's random generator (`Wf.random`, `Wf.uuid4`). -/
  seed : UInt64 := 0
  /-- A run that needs more activations is stopped with an error (a loop
  that never waits for long, e.g. a timer of 0 ms forever). -/
  maxActivations : Nat := 10000

/-- Deliver the jobs due next, run the activation, answer its commands. The
cached run is an argument, not part of `Sim`: it holds the workflow's state
type and lives in `Type 1`. -/
def loop (env : Env) (opts : Options) (stubs : List Stub) :
    Nat → Option RunState → Sim → Option RunState × Sim
  | 0, st, s => (st, s.fail s!"more than {opts.maxActivations} activations")
  | fuel + 1, st, s =>
    match s.queue.map (·.atMs) |>.min? with
    | none =>
      (st, if s.ending.isSome then s else s.finish (.waiting (waitReason st)))
    | some t =>
      let (due, rest) := s.queue.partition (·.atMs == t)
      let s := { s with nowMs := t, queue := rest }
      let act : WorkflowActivation :=
        { run_id := opts.runId, timestamp := some (timestamp (opts.startTimeMs + t))
          history_length := UInt32.ofNat (3 * (s.steps.size + 1))
          jobs := (due.map (·.job)).toArray }
      let (st', completion) := activate env st act
      match completion.status with
      | some (.successful ok) =>
        let step : Step := { atMs := t, jobs := due.map (jobText ·.job), commands := ok.commands }
        let s := { s with steps := s.steps.push step }
        let s : Sim := (ok.commands.foldl (fun (s : Sim) c => s.command stubs c) s).afterEnd
        match s.ending with
        | some (.error _) => (st', s)
        | _ => loop env opts stubs fuel st' s
      | some (.failed f) =>
        (st', s.fail s!"activation failed: {(f.failure.map (·.«message»)).getD ""}")
      | none => (st', s.fail "activation without status")

/-- Run workflow `wf` with input `args` through the interpreter, answering
its calls from `stubs` and delivering `messages` at their simulated times
(milliseconds since the start; those at 0 come with the start). `observe`
shows the final state in the result (default: not shown). -/
def run (wf : Workflow) (args : Array Payload := #[]) (stubs : List Stub := [])
    (messages : List (Nat × Message) := []) (opts : Options := {})
    (observe : wf.σ → Payload := fun _ => Payload.null) : Result :=
  let wf' : Workflow := { wf with
    handlers := { wf.handlers with queries := (stateQuery, fun st _ => .ok (observe st)) :: wf.handlers.queries } }
  let env : Env := { workflows := #[wf'], taskQueue := opts.taskQueue, «namespace» := opts.«namespace» }
  let start := job (.initialize_workflow
    { workflow_type := wf.name, workflow_id := opts.workflowId, arguments := args
      randomness_seed := opts.seed, start_time := some (timestamp opts.startTimeMs)
      first_execution_run_id := opts.runId, attempt := 1 })
  let msgs := messages.map fun (t, m) =>
    ({ atMs := t, key := if m.afterEnd then .lateMessage else .message, job := messageJob m } : Due)
  let sim : Sim := { queue := { atMs := 0, key := .message, job := start } :: msgs }
  let (st, s) := loop env opts stubs opts.maxActivations none sim
  { ending := s.ending.getD (.error "no ending")
    steps := s.steps, calls := s.calls, updates := s.updates, queries := s.queries
    droppedSignals := (st.map (·.ctx.dropped)).getD []
    state := finalState st
    elapsedMs := s.nowMs }

/-- Run a typed workflow with input `x`; see `run`. -/
def runDef {In Out : Type} (d : Workflow.Definition In Out) (wf : Workflow) (x : In)
    (stubs : List Stub := []) (messages : List (Nat × Message) := []) (opts : Options := {})
    (observe : wf.σ → Payload := fun _ => Payload.null) : Result :=
  run wf #[d.input.encode x] stubs messages opts observe

end Testing

end Temporal
