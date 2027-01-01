import Temporal.Workflow

/-!
# Activation interpreter

Core drives each workflow run with *activations* (start, timer fired,
activity resolved, signal, query, update, evicted, ...) and expects
*commands* back. A run can have
several timers and activities pending; their outcomes are recorded as they
arrive, and the run continues when what it awaits is there. `activate` is a
pure function from (cached run state, activation) to (new state, completion):
replaying the same history therefore always yields the same commands.

Workflow time and randomness come from the activation too: `Wf.now` is the
activation's timestamp, and random draws come from a generator seeded with the
run's `randomness_seed` and reseeded on `UpdateRandomSeed`, both recorded in
history. `Wf.info` combines the run's start (`InitializeWorkflow`) with the
activation's history length and size and the server's continue-as-new
suggestion (`Tick`), which history records as well.
-/

namespace Temporal.Machine

open coresdk.workflow_activation (WorkflowActivation WorkflowActivationJob)
open coresdk.workflow_commands (WorkflowCommand)
open coresdk.workflow_completion (WorkflowActivationCompletion)

/-- What a workflow run is waiting for. -/
inductive Blocked (σ : Type) where
  | waiting (hs : List Handle) (w : WaitFor) (k : List (Handle × Outcome) → StWf σ Payload)
  | condition (cond : σ → Bool) (k : Except Failure Unit → StWf σ Payload)
  | finished

/-- Kind of a started operation, which decides how it is cancelled. -/
inductive OpKind where
  | timer | activity | child | localActivity
  deriving BEq, DecidableEq, Repr

def _root_.Temporal.Op.kind : Op → OpKind
  | .timer _ => .timer
  | .activity .. => .activity
  | .child .. => .child
  | .localActivity .. => .localActivity

/-- A local activity's backoff, as Core reports it: the next attempt is due
after a timer of `ms`, and is scheduled with this attempt number, the first
attempt's schedule time and Core's origin of the call. -/
structure Backoff where
  attempt : UInt32
  ms : Nat
  originalScheduleTime : Option google.protobuf.Timestamp := none
  origin : Option coresdk.common.LocalActivityOrigin := none

/-- Where a local activity call stands. The call's handle is the sequence
number of its first attempt; later attempts and backoff timers get numbers
of their own. -/
inductive LocalPhase where
  /-- Attempt `cmd` is scheduled; its resolution is awaited. -/
  | running (cmd : UInt32)
  /-- Core asked for a backoff; the timer is still to be started. -/
  | backoffDue (b : Backoff)
  /-- Backoff timer `timer` is running. -/
  | sleeping (timer : UInt32) (b : Backoff)
  /-- The backoff timer fired; the next attempt is still to be scheduled. -/
  | retryDue (b : Backoff)

/-- A local activity call: what to schedule again after a backoff, and where
it stands. -/
structure LocalCall where
  type : String
  args : Array Payload
  opts : LocalActivityOptions
  phase : LocalPhase

/-- Whether the call's current attempt is command `cmd`. -/
def LocalCall.runs (l : LocalCall) (cmd : UInt32) : Bool :=
  match l.phase with
  | .running x => x == cmd
  | _ => false

/-- Bookkeeping entry for operation `seq`, if it is a local activity. -/
def localEntry (seq : UInt32) : Op → List (UInt32 × LocalCall)
  | .localActivity t args o => [(seq, { type := t, args, opts := o, phase := .running seq })]
  | _ => []

/-- Bookkeeping of one run besides its state and continuation. -/
structure Ctx where
  /-- Next command sequence number (timers, activities and children share it). -/
  nextSeq : UInt32
  /-- The run's random generator, as left by the draws so far. -/
  gen : Random.Gen
  /-- Started operations without outcome yet, in start order. -/
  pending : List UInt32 := []
  /-- Outcomes received so far, in history order. -/
  done : List (UInt32 × Outcome) := []
  /-- Run ids of the child workflows that have started, by sequence number. -/
  childRuns : List (UInt32 × String) := []
  /-- Signals that were dropped (no handler, or input that does not decode), with
  the reason, in history order. -/
  dropped : List String := []
  /-- Kind of each started operation, by sequence number. -/
  kinds : List (UInt32 × OpKind) := []
  /-- Activities and children whose cancellation has been requested and whose
  outcome is still to come. -/
  cancelling : List UInt32 := []
  /-- The workflow has been asked to cancel. -/
  cancelRequested : Bool := false
  /-- The request has reached the program: when the run next waits after the
  request, its pending operations are cancelled (once). -/
  cancelDelivered : Bool := false
  /-- Facts about the run from its start; the per-activation ones come from
  the activation's `Tick`. -/
  info : WorkflowInfo := {}
  /-- Answers of `Wf.patched` so far, by patch id: each id is decided once. -/
  patches : List (String × Bool) := []
  /-- Patch ids whose marker is in the history (`notify_has_patch`). -/
  notifiedPatches : List String := []
  /-- Local activity calls, by the sequence number of their first attempt. -/
  locals : List (UInt32 × LocalCall) := []

/-- A run with state type `σ`: its state, what it waits for, and its bookkeeping. -/
structure Run (σ : Type) where
  state : σ
  blocked : Blocked σ
  ctx : Ctx

/-- Cached state of one workflow run, with the workflow's state type and
handlers. -/
structure RunState where
  σ : Type
  handlers : Handlers σ
  run : Run σ

/-- A cached run's bookkeeping. -/
abbrev RunState.ctx (s : RunState) : Ctx := s.run.ctx

/-- Set the phase of local activity call `seq`. -/
def Ctx.setPhase (c : Ctx) (seq : UInt32) (p : LocalPhase) : Ctx :=
  { c with locals := c.locals.map fun (s, l) => if s == seq then (s, { l with phase := p }) else (s, l) }

/-- The local activity call whose current attempt is command `cmd`. -/
def Ctx.localOf (c : Ctx) (cmd : UInt32) : Option (UInt32 × LocalCall) :=
  c.locals.find? fun (_, l) => l.runs cmd

/-- A fired timer: if it was a local activity's backoff, the next attempt
is due. -/
def Ctx.wakeLocal (c : Ctx) (timer : UInt32) : Ctx :=
  { c with locals := c.locals.map fun (s, l) => match l.phase with
      | .sleeping t b => if t == timer then (s, { l with phase := .retryDue b }) else (s, l)
      | _ => (s, l) }

/-- Change a run's bookkeeping. -/
def RunState.mapCtx (s : RunState) (f : Ctx → Ctx) : RunState :=
  { s with run := { s.run with ctx := f s.run.ctx } }

@[simp] theorem RunState.mapCtx_ctx (s : RunState) (f : Ctx → Ctx) : (s.mapCtx f).ctx = f s.ctx := rfl

/-- Workflows known to the worker, its task queue and namespace. -/
structure Env where
  workflows : Array Workflow
  taskQueue : String
  /-- Namespace for child workflows; empty = the parent's namespace. -/
  «namespace» : String := ""

def duration (ms : Nat) : google.protobuf.Duration :=
  { seconds := Int64.ofNat (ms / 1000), nanos := Int32.ofNat ((ms % 1000) * 1000000) }

/-- An application failure on the wire, for errors of the SDK itself
(activation failures, rejected updates, failed queries). -/
def applicationFailure (msg : String) : temporal.api.failure.v1.Failure :=
  (Failure.application msg).toProto

def completeCmd (v : Payload) : WorkflowCommand :=
  { variant := some (.complete_workflow_execution { result := some v }) }

def failCmd (f : Failure) : WorkflowCommand :=
  { variant := some (.fail_workflow_execution { failure := some f.toProto }) }

/-- The marker that a run took the new code path of patch `id`. -/
def patchCmd (id : String) (deprecated : Bool) : WorkflowCommand :=
  { variant := some (.set_patch_marker { patch_id := id, deprecated }) }

/-- The commands of an upsert: search attributes, then memo; none for an
empty part. -/
def upsertCmds (sa : SearchAttributes) (m : Memo) : Array WorkflowCommand :=
  (if sa.isEmpty then #[] else
    #[{ variant := some (.upsert_workflow_search_attributes
          { search_attributes := some (SearchAttributes.toProto sa) }) }]) ++
  (if m.isEmpty then #[] else
    #[{ variant := some (.modify_workflow_properties { upserted_memo := some (Fields.toMemo m) }) }])

def cancelWorkflowCmd : WorkflowCommand :=
  { variant := some (.cancel_workflow_execution {}) }

/-- The command that ends a run with failure `f`: after a cancel request, a
cancellation closes the workflow as Canceled; anything else fails it. -/
def endCmd (c : Ctx) (f : Failure) : WorkflowCommand :=
  if c.cancelRequested && f.isCanceled then cancelWorkflowCmd else failCmd f

def cancelTimerCmd (seq : UInt32) : WorkflowCommand :=
  { variant := some (.cancel_timer { seq }) }

def cancelActivityCmd (seq : UInt32) : WorkflowCommand :=
  { variant := some (.request_cancel_activity { seq }) }

def cancelLocalActivityCmd (seq : UInt32) : WorkflowCommand :=
  { variant := some (.request_cancel_local_activity { seq }) }

def cancelChildCmd (seq : UInt32) : WorkflowCommand :=
  { variant := some (.cancel_child_workflow_execution { child_workflow_seq := seq }) }

def timerCmd (seq : UInt32) (ms : Nat) : WorkflowCommand :=
  { variant := some (.start_timer { seq := seq, start_to_fire_timeout := some (duration ms) }) }

def retryPolicy (r : RetryPolicy) : temporal.api.common.v1.RetryPolicy :=
  { initial_interval := r.initialIntervalMs.map duration
    backoff_coefficient := r.backoffCoefficient.getD 0
    maximum_interval := r.maximumIntervalMs.map duration
    maximum_attempts := Int32.ofNat (r.maximumAttempts.getD 0)
    non_retryable_error_types := r.nonRetryableErrorTypes }

/-- The command that continues the run as new; an empty workflow type means
this run's type. -/
def continueAsNewCmd (c : Ctx) (can : ContinueAsNew) : WorkflowCommand :=
  { variant := some (.continue_as_new_workflow_execution {
      workflow_type := if can.workflowType.isEmpty then c.info.workflowType else can.workflowType
      task_queue := can.opts.taskQueue.getD ""
      arguments := can.args
      workflow_run_timeout := can.opts.runTimeoutMs.map duration
      workflow_task_timeout := can.opts.taskTimeoutMs.map duration
      retry_policy := can.opts.retry.map retryPolicy
      memo := Fields.toMap (can.opts.memo.getD [])
      search_attributes := can.opts.searchAttributes.bind fun sa =>
        if sa.isEmpty then none else some (SearchAttributes.toProto sa)
      headers := Fields.toMap can.opts.headers }) }

def cancellationType : ActivityCancellation → coresdk.workflow_commands.ActivityCancellationType
  | .tryCancel => .TRY_CANCEL
  | .waitCompleted => .WAIT_CANCELLATION_COMPLETED
  | .abandon => .ABANDON

def activityCmd (env : Env) (seq : UInt32) (type : String) (args : Array Payload)
    (o : ActivityOptions) : WorkflowCommand :=
  { variant := some (.schedule_activity {
      seq := seq
      activity_id := toString seq
      activity_type := type
      task_queue := o.taskQueue.getD env.taskQueue
      arguments := args
      start_to_close_timeout := some (duration o.startToCloseMs)
      heartbeat_timeout := o.heartbeatTimeoutMs.map duration
      retry_policy := some (retryPolicy o.retry)
      headers := Fields.toMap o.headers
      cancellation_type := cancellationType o.cancellation }) }

/-- The command that schedules an attempt of the local activity call `origin`
with sequence number `seq`: the first (no backoff) or one after a backoff.
Its activity id is the call's, the same for every attempt. -/
def localActivityCmd (seq origin : UInt32) (type : String) (args : Array Payload)
    (o : LocalActivityOptions) (b : Option Backoff) : WorkflowCommand :=
  { variant := some (.schedule_local_activity {
      seq := seq
      activity_id := toString origin
      activity_type := type
      attempt := (b.map (·.attempt)).getD 1
      original_schedule_time := b.bind (·.originalScheduleTime)
      headers := Fields.toMap o.headers
      arguments := args
      schedule_to_close_timeout := o.scheduleToCloseMs.map duration
      start_to_close_timeout := some (duration o.startToCloseMs)
      retry_policy := some (retryPolicy o.retry)
      local_retry_threshold := o.localRetryThresholdMs.map duration
      cancellation_type := cancellationType o.cancellation
      local_activity_origin := b.bind (·.origin) }) }

def childCmd (env : Env) (seq : UInt32) (type wfId : String) (args : Array Payload)
    (o : ChildOptions) : WorkflowCommand :=
  { variant := some (.start_child_workflow_execution {
      seq := seq
      «namespace» := env.«namespace»
      workflow_id := wfId
      workflow_type := type
      task_queue := o.taskQueue.getD env.taskQueue
      input := args
      workflow_execution_timeout := o.executionTimeoutMs.map duration
      memo := Fields.toMap o.memo
      search_attributes := if o.searchAttributes.isEmpty then none
        else some (SearchAttributes.toProto o.searchAttributes)
      headers := Fields.toMap o.headers
      cancellation_type := match o.cancellation with
        | .waitCompleted => .WAIT_CANCELLATION_COMPLETED
        | .waitRequested => .WAIT_CANCELLATION_REQUESTED
        | .tryCancel => .TRY_CANCEL
        | .abandon => .ABANDON }) }

/-- The command that starts `op` with sequence number `seq`. -/
def opCmd (env : Env) (seq : UInt32) : Op → WorkflowCommand
  | .timer ms => timerCmd seq ms
  | .activity t args o => activityCmd env seq t args o
  | .child t wfId args o => childCmd env seq t wfId args o
  | .localActivity t args o => localActivityCmd seq seq t args o none

/-- Outcomes for an `await`, if it can continue: `.ok none` = keep waiting.
Handles the run never started are an error (the wait could never end), as is
waiting for any of no handles. -/
def ready (c : Ctx) (hs : List Handle) (w : WaitFor) :
    Except String (Option (List (Handle × Outcome))) :=
  match hs.find? (fun h => !(c.pending.contains h.seq) && !(c.done.any (·.1 == h.seq))) with
  | some h => .error s!"await of operation {h.seq}, which this run did not start"
  | none =>
    match w with
    | .all =>
      let rs := hs.filterMap fun h => (c.done.find? (·.1 == h.seq)).map fun (_, r) => (h, r)
      .ok (if rs.length == hs.length then some rs else none)
    | .any =>
      if hs.isEmpty then .error "await of any of no operations"
      else .ok ((c.done.find? fun (s, _) => hs.any (·.seq == s)).map fun (s, r) => [(⟨s⟩, r)])

/-- Milliseconds since the Unix epoch (0 for a missing or negative timestamp). -/
def timestampMs (t : Option google.protobuf.Timestamp) : Nat :=
  match t with
  | some t => (t.seconds.toInt * 1000 + t.nanos.toInt / 1000000).toNat
  | none => 0

/-- Milliseconds of a duration (0 for a negative one). -/
def durationMs (d : google.protobuf.Duration) : Nat :=
  (d.seconds.toInt * 1000 + d.nanos.toInt / 1000000).toNat

/-- What the program can read from the activation besides its jobs: its time
and, for `Wf.info`, the run id, the history's length and size, and whether the
server suggests continuing as new. All of it comes from history. -/
structure Tick where
  runId : String := ""
  timeMs : Nat := 0
  historyLength : Nat := 0
  historySizeBytes : Nat := 0
  continueAsNewSuggested : Bool := false
  continueAsNewReasons : List ContinueAsNewReason := []
  /-- The activation replays history (decides `Wf.patched` in runs without
  the marker). -/
  replaying : Bool := false

def continueAsNewReason (r : temporal.api.enums.v1.SuggestContinueAsNewReason) : ContinueAsNewReason :=
  match r with
  | .SUGGEST_CONTINUE_AS_NEW_REASON_HISTORY_SIZE_TOO_LARGE => .historySizeTooLarge
  | .SUGGEST_CONTINUE_AS_NEW_REASON_TOO_MANY_HISTORY_EVENTS => .tooManyHistoryEvents
  | .SUGGEST_CONTINUE_AS_NEW_REASON_TOO_MANY_UPDATES => .tooManyUpdates
  | r => .other (Protobuf.Reflection.ReflectEnum.toInt32 r).toInt

/-- The `Tick` of an activation. -/
def tick (act : WorkflowActivation) : Tick :=
  { runId := act.run_id
    timeMs := timestampMs act.timestamp
    historyLength := act.history_length.toNat
    historySizeBytes := act.history_size_bytes.toNat
    continueAsNewSuggested := act.continue_as_new_suggested
    continueAsNewReasons := act.suggest_continue_as_new_reasons.toList.map continueAsNewReason
    replaying := act.is_replaying }

/-- The run's info as of activation `now`. -/
def Ctx.infoAt (c : Ctx) (now : Tick) : WorkflowInfo :=
  { c.info with
    runId := now.runId
    historyLength := now.historyLength
    historySizeBytes := now.historySizeBytes
    continueAsNewSuggested := now.continueAsNewSuggested
    continueAsNewReasons := now.continueAsNewReasons }

/-- The fixed part of a run's info, from its start. -/
def startInfo (env : Env) (i : coresdk.workflow_activation.InitializeWorkflow) : WorkflowInfo :=
  { workflowId := i.workflow_id
    workflowType := i.workflow_type
    taskQueue := env.taskQueue
    «namespace» := env.«namespace»
    attempt := i.attempt.toInt.toNat
    firstExecutionRunId := i.first_execution_run_id
    continuedFromRunId :=
      if i.continued_from_execution_run_id.isEmpty then none else some i.continued_from_execution_run_id
    lastCompletionResult := i.last_completion_result.bind (·.payloads[0]?)
    cronSchedule := if i.cron_schedule.isEmpty then none else some i.cron_schedule
    startTimeMs := timestampMs i.start_time
    executionTimeoutMs := i.workflow_execution_timeout.map durationMs
    runTimeoutMs := i.workflow_run_timeout.map durationMs
    searchAttributes := (i.search_attributes.map SearchAttributes.ofProto).getD []
    memo := (i.memo.map fun m => Fields.ofMap m.fields).getD [] }

/-- Record outcome `r` of pending operation `seq` (nothing if it is not
pending). -/
def Ctx.resolve (c : Ctx) (seq : UInt32) (r : Outcome) : Ctx :=
  if c.pending.contains seq then { c with pending := c.pending.erase seq, done := c.done ++ [(seq, r)] }
  else c

/-- How a local activity call ends when it is cancelled between attempts. -/
def localCancelled : Outcome := .error { msg := "local activity cancelled", info := .canceled #[] }

/-- Cancel pending operation `seq`. A timer is cancelled at once: Core sends
no resolution for it, so its outcome is recorded here. An activity or child
is asked to cancel and stays pending until Core resolves it. A local activity
whose attempt runs is asked to cancel that attempt; one waiting for its next
attempt (backoff timer running or due) ends as cancelled at once, and its
timer is cancelled. Operations that are not pending, or already being
cancelled, are left alone. -/
def cancelOp (c : Ctx) (seq : UInt32) : Ctx × Array WorkflowCommand :=
  if c.pending.contains seq && !c.cancelling.contains seq then
    match c.kinds.lookup seq with
    | some .timer =>
      ({ c with pending := c.pending.erase seq, done := c.done ++ [(seq, .error (.canceled "Timer canceled"))] },
       #[cancelTimerCmd seq])
    | some .activity => ({ c with cancelling := c.cancelling ++ [seq] }, #[cancelActivityCmd seq])
    | some .child => ({ c with cancelling := c.cancelling ++ [seq] }, #[cancelChildCmd seq])
    | some .localActivity =>
      match ((c.locals.lookup seq).map (·.phase) : Option LocalPhase) with
      | some (.running cmd) => ({ c with cancelling := c.cancelling ++ [seq] }, #[cancelLocalActivityCmd cmd])
      | some (.sleeping t _) =>
        (((c.resolve t (.error (.canceled "Timer canceled"))).resolve seq localCancelled), #[cancelTimerCmd t])
      | some _ => (c.resolve seq localCancelled, #[])
      | none => (c, #[])
    | none => (c, #[])
  else (c, #[])

/-- Cancel the given operations, in order. -/
def cancelAll (c : Ctx) : List UInt32 → Ctx × Array WorkflowCommand
  | [] => (c, #[])
  | seq :: rest =>
    let r := cancelOp c seq
    let r' := cancelAll r.1 rest
    (r'.1, r.2 ++ r'.2)

/-- Deliver a cancel request to a run that is about to wait: cancel every
pending operation, once. -/
def deliverCancel (c : Ctx) : Ctx × Array WorkflowCommand :=
  cancelAll { c with cancelDelivered := true } c.pending

/-- Whether a cancel request waits to be delivered. -/
def Ctx.cancelDue (c : Ctx) : Bool := c.cancelRequested && !c.cancelDelivered

/-- Run the program until it waits or ends, at workflow time `now`, with state
`st`. Every `start` issues its command with the next sequence number and
records it as pending; an `await` whose outcomes are there, or a `waitUntil`
whose condition holds, continues at once, otherwise the run waits. Clock
reads, random draws and state access are answered on the spot. Ending issues
one final command. A cancel request is delivered when the run would wait:
its pending operations are cancelled (a cancelled timer resolves at once), and
a condition wait continues with the cancellation. The recursion is
structural, so this always terminates. -/
def advance {σ : Type} (env : Env) (now : Tick) (c : Ctx) (st : σ) :
    StWf σ Payload → Run σ × Array WorkflowCommand
  | .pure v => (⟨st, .finished, c⟩, #[completeCmd v])
  | .fail f => (⟨st, .finished, c⟩, #[endCmd c f])
  | .start op k =>
    let r := advance env now { c with nextSeq := c.nextSeq + 1, pending := c.pending ++ [c.nextSeq],
                                      kinds := c.kinds ++ [(c.nextSeq, op.kind)],
                                      locals := c.locals ++ localEntry c.nextSeq op }
      st (k ⟨c.nextSeq⟩)
    (r.1, #[opCmd env c.nextSeq op] ++ r.2)
  | .await hs w k =>
    match ready c hs w with
    | .ok (some rs) => advance env now c st (k rs)
    | .ok none =>
      if c.cancelDue then
        let d := deliverCancel c
        match ready d.1 hs w with
        | .ok (some rs) => let r := advance env now d.1 st (k rs); (r.1, d.2 ++ r.2)
        | _ => (⟨st, .waiting hs w k, d.1⟩, d.2)
      else (⟨st, .waiting hs w k, c⟩, #[])
    | .error msg => (⟨st, .finished, c⟩, #[failCmd (.application msg)])
  | .time k => advance env now c st (k now.timeMs)
  | .rand k => advance env now { c with gen := c.gen.next.2 } st (k c.gen.next.1)
  | .getState k => advance env now c st (k st)
  | .setState st' k => advance env now c st' k
  | .waitUntil cond k =>
    if cond st then advance env now c st (k (.ok ()))
    else if c.cancelDue then
      let d := deliverCancel c
      let r := advance env now d.1 st (k (.error (.canceled "Workflow canceled")))
      (r.1, d.2 ++ r.2)
    else (⟨st, .condition cond k, c⟩, #[])
  | .cancel h k =>
    let d := cancelOp c h.seq
    let r := advance env now d.1 st k
    (r.1, d.2 ++ r.2)
  | .cancelRequested k => advance env now c st (k c.cancelRequested)
  | .info k => advance env now c st (k (c.infoAt now))
  | .continueAsNew can => (⟨st, .finished, c⟩, #[continueAsNewCmd c can])
  | .patch id dep k =>
    match c.patches.lookup id with
    | some b => advance env now c st (k b)
    | none =>
      let b := !now.replaying || c.notifiedPatches.contains id
      let r := advance env now { c with patches := c.patches ++ [(id, b)] } st (k b)
      if b then (r.1, #[patchCmd id dep] ++ r.2) else r
  | .upsert sa m k =>
    let r := advance env now { c with info := { c.info with
      searchAttributes := c.info.searchAttributes.merge sa, memo := Fields.merge c.info.memo m } } st k
    (r.1, upsertCmds sa m ++ r.2)

/-- A clock read continues with the activation's time. -/
theorem advance_now {σ : Type} (env : Env) (now : Tick) (c : Ctx) (st : σ)
    (k : Nat → StWf σ Payload) :
    advance env now c st (Wf.now >>= k) = advance env now c st (k now.timeMs) := by
  rfl

/-- A random draw continues with the generator's next value and advances it. -/
theorem advance_random {σ : Type} (env : Env) (now : Tick) (c : Ctx) (st : σ)
    (k : UInt64 → StWf σ Payload) :
    advance env now c st (Wf.random >>= k) =
      advance env now { c with gen := c.gen.next.2 } st (k c.gen.next.1) := by
  rfl

theorem advance_info {σ : Type} (env : Env) (now : Tick) (c : Ctx) (st : σ)
    (k : WorkflowInfo → StWf σ Payload) :
    advance env now c st (Wf.info >>= k) = advance env now c st (k (c.infoAt now)) := by
  rfl

/-- Continue a waiting run if what it waits for has arrived or its condition
now holds. A new run starts here, waiting for nothing. -/
def resume (env : Env) (now : Tick) : Option RunState → Option RunState × Array WorkflowCommand
  | some ⟨σ, h, ⟨st, .waiting hs w k, c⟩⟩ =>
    let r := advance env now c st (.await hs w k)
    (some ⟨σ, h, r.1⟩, r.2)
  | some ⟨σ, h, ⟨st, .condition cond k, c⟩⟩ =>
    let r := advance env now c st (.waitUntil cond k)
    (some ⟨σ, h, r.1⟩, r.2)
  | st => (st, #[])

/-- A failure from Core, or `fallback` if it sent none. -/
def failureOr (f : Option temporal.api.failure.v1.Failure) (fallback : Failure) : Failure :=
  (f.map Failure.ofProto).getD fallback

/-- Outcome of an activity as seen by the workflow: its result, or the
failure as the server reports it (an activity failure whose cause is the
activity's own error, a timeout or a cancellation). -/
def activityOutcome (r : Option coresdk.activity_result.ActivityResolution) : Outcome :=
  match r.bind (·.status) with
  | some (.completed s) => .ok (s.result.getD Payload.null)
  | some (.failed f) => .error (failureOr f.failure (.application "activity failed"))
  | some (.cancelled c) => .error (failureOr c.failure { msg := "activity cancelled", info := .canceled #[] })
  | some (.backoff _) => .error (.application "local activity backoff is not supported")
  | none => .error (.application "activity resolved without status")

/-- A backoff as Core sends it. -/
def backoffOf (b : coresdk.activity_result.DoBackoff) : Backoff :=
  { attempt := b.attempt, ms := (b.backoff_duration.map durationMs).getD 0
    originalScheduleTime := b.original_schedule_time, origin := b.local_activity_origin }

/-- Record the outcome of operation `seq`: it must be pending. -/
def record (kind : String) (seq : UInt32) (r : Outcome) (st : Option RunState) :
    Except String (Option RunState) :=
  match st with
  | some s =>
    if s.run.ctx.pending.contains seq then
      .ok (some (s.mapCtx fun c => { c with pending := c.pending.erase seq, done := c.done ++ [(seq, r)] }))
    else .error s!"{kind} {seq} resolved, but the run has no such pending operation"
  | none => .error s!"{kind} {seq} resolved, but the run is not cached"

/-- Attempt `cmd` of local activity call `orig` resolved: an attempt other
than the first is an operation of its own, resolved here. -/
def resolveAttempt (cmd orig : UInt32) (res : Option coresdk.activity_result.ActivityResolution)
    (s : RunState) : Except String (Option RunState) :=
  if cmd == orig then .ok (some s) else record "local activity attempt" cmd (activityOutcome res) (some s)

/-- What a resolution means for local activity call `orig`: a backoff makes
its next attempt due, unless the call is being cancelled (`cancelling`); then,
like any other resolution, it is the call's outcome. -/
def finishLocal (orig : UInt32) (cancelling : Bool)
    (res : Option coresdk.activity_result.ActivityResolution) (st : Option RunState) :
    Except String (Option RunState) :=
  match res.bind (·.status) with
  | some (.backoff b) =>
    if cancelling then record "local activity" orig localCancelled st
    else .ok (st.map (·.mapCtx (·.setPhase orig (.backoffDue (backoffOf b)))))
  | _ => record "local activity" orig (activityOutcome res) st

/-- An attempt of a local activity call resolved (`cmd` is the attempt's
sequence number). An attempt other than the first is resolved here as well.
A backoff makes the next attempt due (after a timer), unless the call is
being cancelled: then it ends as cancelled. Any other resolution is the
call's outcome. -/
def resolveLocal (cmd : UInt32) (res : Option coresdk.activity_result.ActivityResolution)
    (st : Option RunState) : Except String (Option RunState) :=
  match st with
  | none => .error s!"local activity {cmd} resolved, but the run is not cached"
  | some s =>
    match s.ctx.localOf cmd with
    | none => .error s!"local activity {cmd} resolved, but the run has no such attempt"
    | some (orig, _) =>
      (resolveAttempt cmd orig res s).bind (finishLocal orig (s.ctx.cancelling.contains orig) res)

/-- An activity resolved: an ordinary one, or an attempt of a local one. -/
def resolveActivity (r : coresdk.workflow_activation.ResolveActivity) (st : Option RunState) :
    Except String (Option RunState) :=
  if r.is_local then resolveLocal r.seq r.result st
  else record "activity" r.seq (activityOutcome r.result) st

/-- A timer fired: its outcome is recorded, and if it was a local activity's
backoff, the next attempt is due. -/
def fireTimer (seq : UInt32) (st : Option RunState) : Except String (Option RunState) :=
  (record "timer" seq (.ok Payload.null) st).map (·.map (·.mapCtx (·.wakeLocal seq)))

/-- Start what local activity call `orig` has due: its backoff timer, or its
next attempt; each with the next sequence number. Nothing for a call that
has ended. -/
def retryOne (c : Ctx) (orig : UInt32) : Ctx × Array WorkflowCommand :=
  if c.pending.contains orig then
    match c.locals.lookup orig with
    | some l =>
      let c' := { c with nextSeq := c.nextSeq + 1, pending := c.pending ++ [c.nextSeq] }
      match l.phase with
      | .backoffDue b => (c'.setPhase orig (.sleeping c.nextSeq b), #[timerCmd c.nextSeq b.ms])
      | .retryDue b =>
        (c'.setPhase orig (.running c.nextSeq), #[localActivityCmd c.nextSeq orig l.type l.args l.opts (some b)])
      | _ => (c, #[])
    | none => (c, #[])
  else (c, #[])

/-- `retryOne` for the given calls, in order. -/
def retryAll (c : Ctx) : List UInt32 → Ctx × Array WorkflowCommand
  | [] => (c, #[])
  | orig :: rest =>
    let r := retryOne c orig
    let r' := retryAll r.1 rest
    (r'.1, r.2 ++ r'.2)

/-- After an activation's jobs: start the backoff timers and next attempts of
local activity calls that have them due. -/
def retryLocals : Option RunState → Option RunState × Array WorkflowCommand
  | some s =>
    let r := retryAll s.ctx (s.ctx.locals.map (·.1))
    (some (s.mapCtx fun _ => r.1), r.2)
  | none => (none, #[])

/-- Outcome of a child workflow as seen by the parent: its result, or the
failure as the server reports it (a child workflow failure whose cause is
the error the child failed with). -/
def childOutcome (r : Option coresdk.child_workflow.ChildWorkflowResult) : Outcome :=
  match r.bind (·.status) with
  | some (.completed s) => .ok (s.result.getD Payload.null)
  | some (.failed f) => .error (failureOr f.failure (.application "child workflow failed"))
  | some (.cancelled c) =>
    .error (failureOr c.failure { msg := "child workflow cancelled", info := .canceled #[] })
  | none => .error (.application "child workflow resolved without status")

def startFailedCause : coresdk.child_workflow.StartChildWorkflowExecutionFailedCause → String
  | .START_CHILD_WORKFLOW_EXECUTION_FAILED_CAUSE_WORKFLOW_ALREADY_EXISTS => "workflow id already in use"
  | .START_CHILD_WORKFLOW_EXECUTION_FAILED_CAUSE_NAMESPACE_NOT_FOUND => "namespace not found"
  | .START_CHILD_WORKFLOW_EXECUTION_FAILED_CAUSE_INVALID_VERSIONING_OVERRIDE =>
    "invalid versioning override"
  | _ => "unknown cause"

/-- A child workflow's start resolved. If it started, note its run id and keep
it pending: its result comes with a later job. If it could not start, that is
its outcome. -/
def resolveChildStart (r : coresdk.workflow_activation.ResolveChildWorkflowExecutionStart)
    (st : Option RunState) : Except String (Option RunState) :=
  match r.status with
  | some (.succeeded ok) =>
    match st with
    | some s =>
      if s.run.ctx.pending.contains r.seq then
        .ok (some (s.mapCtx fun c => { c with childRuns := c.childRuns ++ [(r.seq, ok.run_id)] }))
      else .error s!"child workflow {r.seq} started, but the run has no such pending operation"
    | none => .error s!"child workflow {r.seq} started, but the run is not cached"
  | some (.failed f) =>
    record "child workflow" r.seq
      (.error { msg := s!"child workflow {f.workflow_type} ({f.workflow_id}) could not start: \
                  {startFailedCause f.cause}"
                info := .childWorkflow f.workflow_type f.workflow_id "" .RETRY_STATE_UNSPECIFIED }) st
  | some (.cancelled c) =>
    record "child workflow" r.seq
      (.error (failureOr c.failure { msg := "child workflow start cancelled", info := .canceled #[] })) st
  | none => .error s!"child workflow {r.seq} start resolved without status"

def updateCmd (pid : String) (r : coresdk.workflow_commands.UpdateResponse.response_Type) :
    WorkflowCommand :=
  { variant := some (.update_response { protocol_instance_id := pid, response := some r }) }

def queryCmd (queryId : String) (r : Except String Payload) : WorkflowCommand :=
  { variant := some (.respond_to_query { query_id := queryId, variant := some (match r with
      | .ok p => .succeeded { response := some p }
      | .error e => .failed (applicationFailure e)) }) }

/-- Apply a signal: its handler changes the state; without a handler, or if
the handler cannot take the input, the signal is dropped and noted. -/
def applySignal (s : RunState) (sg : coresdk.workflow_activation.SignalWorkflow) : RunState :=
  match s.handlers.signals.lookup sg.signal_name with
  | some h => match h s.run.state sg.input with
    | .ok st' => { s with run := { s.run with state := st' } }
    | .error e => s.mapCtx fun c => { c with dropped := c.dropped ++ [s!"signal {sg.signal_name}: {e}"] }
  | none => s.mapCtx fun c =>
      { c with dropped := c.dropped ++ [s!"signal {sg.signal_name}: no handler"] }

/-- Apply an update: reject it (unknown name, input that does not decode,
validator says no, or the run has finished), or accept it, change the state
and answer with the result, in the same activation. The validator runs only
when Core asks (`run_validator`; not on replay). -/
def applyUpdate (s : RunState) (u : coresdk.workflow_activation.DoUpdate) :
    RunState × Array WorkflowCommand :=
  let reject := fun (e : String) => (s, #[updateCmd u.protocol_instance_id (.rejected (applicationFailure e))])
  match s.run.blocked with
  | .finished => reject "the workflow has finished"
  | _ =>
    match s.handlers.updates.lookup u.name with
    | none => reject s!"unknown update {u.name}"
    | some h =>
      match (if u.run_validator then h.validate s.run.state u.input else .ok ()) with
      | .error e => reject e
      | .ok () =>
        match h.apply s.run.state u.input with
        | .error e => reject e
        | .ok (st', p) =>
          ({ s with run := { s.run with state := st' } },
           #[updateCmd u.protocol_instance_id (.accepted {}),
             updateCmd u.protocol_instance_id (.completed p)])

/-- Answer a query from the run's state; the state is not changed. -/
def answerQuery (st : Option RunState) (q : coresdk.workflow_activation.QueryWorkflow) :
    WorkflowCommand :=
  queryCmd q.query_id <| match st with
    | none => .error "the run is not cached"
    | some s => match s.handlers.queries.lookup q.query_type with
      | none => .error s!"unknown query {q.query_type}"
      | some h => h s.run.state q.arguments

/-- Apply one activation job at workflow time `now`. A start sets the run up;
the program starts, like every continuation, once all jobs are applied
(`resume`), so signals delivered with the start are already in the state.
Resolutions record outcomes, signals and updates run their handlers, a cancel
request is noted (and delivered when the run next waits). Queries
are answered after `resume`, on the final state (`activate`). -/
def handleJob (env : Env) (_now : Tick) (st : Option RunState) (job : WorkflowActivationJob) :
    Except String (Option RunState × Array WorkflowCommand) :=
  match job.variant with
  | some (.initialize_workflow i) =>
    match env.workflows.find? (·.name == i.workflow_type) with
    | some wf =>
      .ok (some ⟨wf.σ, wf.handlers, ⟨wf.init, .waiting [] .all (fun _ => wf.run i.arguments),
        { nextSeq := 1, gen := .ofSeed i.randomness_seed, info := startInfo env i }⟩⟩, #[])
    | none => .error s!"unknown workflow type {i.workflow_type}"
  | some (.update_random_seed u) =>
    .ok (st.map fun s => s.mapCtx fun c => { c with gen := .ofSeed u.randomness_seed }, #[])
  | some (.notify_has_patch p) =>
    .ok (st.map fun s => s.mapCtx fun c => { c with notifiedPatches := c.notifiedPatches ++ [p.patch_id] }, #[])
  | some (.fire_timer t) =>
    (fireTimer t.seq st).map (·, #[])
  | some (.resolve_activity r) =>
    (resolveActivity r st).map (·, #[])
  | some (.resolve_child_workflow_execution_start r) =>
    (resolveChildStart r st).map (·, #[])
  | some (.resolve_child_workflow_execution r) =>
    (record "child workflow" r.seq (childOutcome r.result) st).map (·, #[])
  | some (.signal_workflow sg) =>
    match st with
    | some s => .ok (some (applySignal s sg), #[])
    | none => .error s!"signal {sg.signal_name} for a run that is not cached"
  | some (.do_update u) =>
    match st with
    | some s => let r := applyUpdate s u; .ok (some r.1, r.2)
    | none => .error s!"update {u.name} for a run that is not cached"
  | some (.cancel_workflow _) =>
    match st with
    | some s => .ok (some (s.mapCtx fun c => { c with cancelRequested := true }), #[])
    | none => .error "cancel request for a run that is not cached"
  | some (.remove_from_cache _) => .ok (none, #[])
  -- Queries are answered in `activate`; other jobs are not yet supported by
  -- the prototype, and Core-internal jobs need no answer.
  | _ => .ok (st, #[])

/-- Apply one job on top of the jobs before it: thread the state, collect the
commands, and stop at the first error. -/
def stepJob (env : Env) (now : Tick)
    (acc : Except String (Option RunState × Array WorkflowCommand)) (job : WorkflowActivationJob) :
    Except String (Option RunState × Array WorkflowCommand) :=
  match acc with
  | .ok (s, cmds) =>
    match handleJob env now s job with
    | .ok (s', more) => .ok (s', cmds ++ more)
    | .error e => .error e
  | .error e => .error e

/-- Whether a job is a query (answered after the other jobs). -/
def isQuery (j : WorkflowActivationJob) : Bool :=
  match j.variant with
  | some (.query_workflow _) => true
  | _ => false

/-- The queries among an activation's jobs, in order. -/
def queriesOf (jobs : List WorkflowActivationJob) : List coresdk.workflow_activation.QueryWorkflow :=
  jobs.filterMap fun j => match j.variant with
    | some (.query_workflow q) => some q
    | _ => none

/-- Handle a whole activation: apply the jobs other than queries, start
local activity retries that are due, continue the run, then answer the
queries from the resulting state. Returns the run's new cache entry (`none` =
drop it) and the completion for Core. -/
def activate (env : Env) (st : Option RunState) (act : WorkflowActivation) :
    Option RunState × WorkflowActivationCompletion :=
  let now := tick act
  match (act.jobs.toList.filter (!isQuery ·)).foldl (stepJob env now) (.ok (st, #[])) with
  | .ok (s, cmds) =>
    let q := retryLocals s
    let r := resume env now q.1
    (r.1, { run_id := act.run_id, status := some (.successful
      { commands := cmds ++ q.2 ++ r.2 ++ ((queriesOf act.jobs.toList).map (answerQuery r.1)).toArray }) })
  | .error msg =>
    (none, { run_id := act.run_id,
             status := some (.failed { failure := some (applicationFailure msg) }) })

end Temporal.Machine
