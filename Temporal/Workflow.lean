import Temporal.Codec
import Temporal.Failure
import Temporal.Random

/-!
# Workflows as pure programs

A workflow is a value of `StWf σ α` (`Wf α` without state): a tree of steps
(start and await timers, activities and child workflows, read the clock, draw
a random number, read or change the state, wait for a condition, finish,
fail) whose continuations are ordinary Lean functions. Workflow code
cannot perform IO, so it is deterministic by construction, which is the rule
every Temporal SDK has to enforce for replay.

The interpreter in `Temporal.Machine` turns this tree into Core commands.
Timers and activities are *started* (`Wf.start`, a command) and *awaited*
(`Wf.await`), so a workflow can run several at once; `sleepMs` and
`executeActivity` start one and wait for it.

## Time and randomness

`Wf.now` is the timestamp of the activation being processed (the workflow
task's time in history), and `Wf.random`, `Wf.randomBelow` and `Wf.uuid4` draw
from a generator seeded by Core. Both are answered by the interpreter without
a command, from values recorded in history, so a replay sees the same values.

## Workflow info

`Wf.info` returns facts about the run: ids, type, task queue, attempt, the run
it continued from, and, per activation, the history's length and size and
whether the server suggests continuing as new. Like `Wf.now`, it is answered
by the interpreter from the activation, and replay sees the original values.

## Typed definitions

`Activity.Definition In Out` and `Workflow.Definition In Out` give a name and
input/output codecs, so callers and implementations share one definition.
They are a layer above the `Wf` constructors: a typed call encodes its input,
issues the same `.activity` step as a raw call and decodes the result in the
continuation. `Wf` and the interpreter stay untyped, which keeps proofs about
them (and refinement proofs against specifications) on a small core.
-/

namespace Temporal

/-- How Temporal retries a failed activity. Unset fields take the server's
defaults (1 s initial interval, coefficient 2, at most 100 × the initial
interval between attempts, unlimited attempts). -/
structure RetryPolicy where
  initialIntervalMs : Option Nat := none
  backoffCoefficient : Option Float := none
  maximumIntervalMs : Option Nat := none
  /-- Attempts in all, the first included; `some 1` = no retries. -/
  maximumAttempts : Option Nat := none
  /-- Application failure types that are never retried (as if raised
  non-retryable). -/
  nonRetryableErrorTypes : Array String := #[]

/-- What cancelling an activity waits for. -/
inductive ActivityCancellation where
  /-- Ask the server to cancel it and resolve as cancelled at once (default). -/
  | tryCancel
  /-- Ask the server to cancel it and resolve once the activity has reported
  that it stopped (it learns of the request through its heartbeats). -/
  | waitCompleted
  /-- Do not tell the server; resolve as cancelled at once. -/
  | abandon
  deriving Repr, BEq, DecidableEq, Inhabited

/-- Options for an activity call. -/
structure ActivityOptions where
  /-- Task queue of the activity worker; `none` = the workflow's own queue. -/
  taskQueue : Option String := none
  /-- Maximum time of a single attempt, in milliseconds. -/
  startToCloseMs : Nat := 60000
  /-- How failed attempts are retried. -/
  retry : RetryPolicy := {}
  /-- Longest time between two heartbeats of a running attempt before it
  counts as failed; `none` = no limit. An activity that should notice
  cancellation must heartbeat, and a heartbeat timeout makes Core send
  heartbeats (and deliver cancellation) within about 0.8 × this time. -/
  heartbeatTimeoutMs : Option Nat := none
  /-- What cancelling the call waits for. -/
  cancellation : ActivityCancellation := .tryCancel
  /-- Headers of the call, passed through unchanged. -/
  headers : Headers := []

/-- Name, codecs and default options of an activity, shared by the workflows
that call it and the worker that implements it. -/
structure Activity.Definition (In Out : Type) where
  /-- Activity type, as scheduled by workflows. -/
  name : String
  input : Codec In
  output : Codec Out
  /-- Default options for calls; a call can pass its own. -/
  options : ActivityOptions := {}

/-- Options for a local activity call: one that runs in the worker that runs
the workflow, without a round trip through the server (`Wf.executeLocalActivity`).
Core retries failed attempts itself while the next retry is due within
`localRetryThresholdMs`; a longer wait becomes a durable timer in the
workflow, after which the activity is scheduled again (attempt and first
schedule time carried on). -/
structure LocalActivityOptions where
  /-- Maximum time of a single attempt, in milliseconds. -/
  startToCloseMs : Nat := 60000
  /-- Maximum time of all attempts together, backoffs included; `none` = no
  limit beyond the retry policy. -/
  scheduleToCloseMs : Option Nat := none
  /-- How failed attempts are retried. -/
  retry : RetryPolicy := {}
  /-- Longest backoff Core waits out in the worker; a longer one is a timer in
  the workflow's history. `none` = Core's default (1 minute). -/
  localRetryThresholdMs : Option Nat := none
  /-- What cancelling the call waits for (`waitCompleted`: until the running
  attempt has stopped). -/
  cancellation : ActivityCancellation := .tryCancel
  /-- Headers of the call, passed through unchanged. -/
  headers : Headers := []

/-- Local activity options from an activity's: its timeout, retry policy,
cancellation and headers (the task queue and heartbeat timeout do not apply). -/
def LocalActivityOptions.ofActivity (o : ActivityOptions) : LocalActivityOptions :=
  { startToCloseMs := o.startToCloseMs, retry := o.retry, cancellation := o.cancellation,
    headers := o.headers }

/-- Name and codecs of a workflow, shared by clients, parent workflows and the worker. -/
structure Workflow.Definition (In Out : Type) where
  /-- Workflow type, as used by clients when starting it. -/
  name : String
  input : Codec In
  output : Codec Out

/-- What cancelling a child workflow waits for. -/
inductive ChildCancellation where
  /-- Request the child's cancellation and resolve once it has closed (default). -/
  | waitCompleted
  /-- Resolve once the server has accepted the cancel request. -/
  | waitRequested
  /-- Request the child's cancellation and resolve as cancelled at once. -/
  | tryCancel
  /-- Leave the child running; resolve as cancelled at once. -/
  | abandon
  deriving Repr, BEq, DecidableEq, Inhabited

/-- Options for starting a child workflow. -/
structure ChildOptions where
  /-- Workflow id of the child; `none` = a UUID from the run's deterministic
  generator, so a replay issues the same id. -/
  workflowId : Option String := none
  /-- Task queue of the child; `none` = the parent's queue. -/
  taskQueue : Option String := none
  /-- Limit on the child's whole execution, in milliseconds; `none` = no limit. -/
  executionTimeoutMs : Option Nat := none
  /-- What cancelling the child waits for. -/
  cancellation : ChildCancellation := .waitCompleted
  memo : Memo := []
  searchAttributes : SearchAttributes := []
  /-- Headers of the start, passed through unchanged. -/
  headers : Headers := []

/-- Options for the next run when continuing as new. Unset fields keep the
current run's values (the server's and Core's defaults). -/
structure ContinueAsNewOptions where
  /-- Task queue of the next run; `none` = this run's queue. -/
  taskQueue : Option String := none
  /-- Limit on the next run, in milliseconds. -/
  runTimeoutMs : Option Nat := none
  /-- Limit on each of its workflow tasks, in milliseconds. -/
  taskTimeoutMs : Option Nat := none
  /-- Retry policy of the next run; `none` = this run's. -/
  retry : Option RetryPolicy := none
  /-- Memo of the next run; `none` (or empty) = this run's current memo. -/
  memo : Option Memo := none
  /-- Search attributes of the next run; `none` (or empty) = this run's
  current ones. -/
  searchAttributes : Option SearchAttributes := none
  /-- Headers of the next run; not carried over from this run. -/
  headers : Headers := []

/-- How a run continues as new: the next run's workflow type (empty = this
run's), input and options. -/
structure ContinueAsNew where
  workflowType : String := ""
  args : Array Payload := #[]
  opts : ContinueAsNewOptions := {}

/-- Something a workflow starts and later waits for. -/
inductive Op where
  /-- Durable timer, in milliseconds. -/
  | timer (ms : Nat)
  /-- Activity `type` called with `args`. -/
  | activity (type : String) (args : Array Payload) (opts : ActivityOptions)
  /-- Child workflow `type` with id `workflowId`, started with `args`; its
  outcome is the child's result or failure. -/
  | child (type : String) (workflowId : String) (args : Array Payload) (opts : ChildOptions)
  /-- Local activity `type` called with `args`: run by this worker, its
  result recorded as a marker. Its outcome is that of the last attempt, after
  any backoff timers. -/
  | localActivity (type : String) (args : Array Payload) (opts : LocalActivityOptions)

/-- How an operation ended: its result (`Payload.null` for a fired timer) or
its failure, as Temporal reports it (for an activity: an activity failure
whose cause is the activity's own error). -/
abbrev Outcome := Except Failure Payload

/-- Handle of a started operation: its command sequence number. -/
structure Handle where
  seq : UInt32
  deriving BEq, DecidableEq, Repr, Inhabited

/-- Why the server suggests continuing as new. -/
inductive ContinueAsNewReason where
  /-- The history has grown too large in bytes. -/
  | historySizeTooLarge
  /-- The history has too many events. -/
  | tooManyHistoryEvents
  /-- The run has handled too many updates. -/
  | tooManyUpdates
  /-- A reason this SDK does not know yet, with its number on the wire. -/
  | other (code : Int)
  deriving BEq, DecidableEq, Repr, Inhabited

/-- Facts about the current workflow run. The first group is fixed for the
run (from its start); the second is that of the activation being processed.
All of it comes from history, so a replay sees the same values. -/
structure WorkflowInfo where
  workflowId : String := ""
  runId : String := ""
  workflowType : String := ""
  taskQueue : String := ""
  «namespace» : String := ""
  /-- Attempt of this run under the workflow's retry policy, from 1. -/
  attempt : Nat := 1
  /-- Run id of the chain's first run (continue-as-new, retries, cron). -/
  firstExecutionRunId : String := ""
  /-- Run id of the run this one continued from, if any. -/
  continuedFromRunId : Option String := none
  /-- Result of the previous run of a cron workflow, if any. -/
  lastCompletionResult : Option Payload := none
  /-- Cron schedule, if the workflow runs on one. -/
  cronSchedule : Option String := none
  /-- Start of the run, milliseconds since the Unix epoch. -/
  startTimeMs : Nat := 0
  executionTimeoutMs : Option Nat := none
  runTimeoutMs : Option Nat := none
  /-- Events in the history up to the workflow task being processed. -/
  historyLength : Nat := 0
  /-- Size of that history in bytes. -/
  historySizeBytes : Nat := 0
  /-- The server suggests continuing as new (the history is getting large). -/
  continueAsNewSuggested : Bool := false
  continueAsNewReasons : List ContinueAsNewReason := []
  /-- The run's search attributes: from its start, with this run's upserts
  (`Wf.upsertSearchAttributes`) applied. Sorted by name. -/
  searchAttributes : SearchAttributes := []
  /-- The run's memo: from its start, with this run's upserts (`Wf.upsertMemo`)
  applied. Sorted by name. -/
  memo : Memo := []
  deriving Inhabited

/-- What an `await` waits for. -/
inductive WaitFor where
  /-- Every handle has resolved; outcomes in the order of the handles. -/
  | all
  /-- One handle has resolved: the one resolved first, in history order. -/
  | any
  deriving BEq, DecidableEq, Repr

/-- A workflow program with state `σ` returning `α`. The state is shared with
the workflow's signal, query and update handlers.

The constructors are internal to the SDK: workflow code builds
programs with `Wf.*`, `do` and the typed definitions, and only the
interpreter (`Temporal.Machine`) and its theorems take a program apart.
Later SDK versions add constructors for new steps; that is not a breaking
change, because code outside the SDK may name single constructors (a proof
about one step, a test that builds a broken program) but never matches on all
of them, does induction over a program or recurses on it.
`#check_workflow_api` (`Temporal.Purity`) enforces that. -/
inductive StWf (σ α : Type) where
  | pure : α → StWf σ α
  | fail : Failure → StWf σ α
  /-- Start an operation (issue its command) and continue at once with its
  handle; the operation runs while the workflow goes on. -/
  | start : Op → (Handle → StWf σ α) → StWf σ α
  /-- Wait until the handles have resolved as `WaitFor` says, then continue
  with their outcomes. -/
  | await : List Handle → WaitFor → (List (Handle × Outcome) → StWf σ α) → StWf σ α
  /-- Current workflow time: milliseconds since the Unix epoch. -/
  | time : (Nat → StWf σ α) → StWf σ α
  /-- Next value of the run's seeded random generator. -/
  | rand : (UInt64 → StWf σ α) → StWf σ α
  /-- Read the state. -/
  | getState : (σ → StWf σ α) → StWf σ α
  /-- Replace the state. -/
  | setState : σ → StWf σ α → StWf σ α
  /-- Continue once the state satisfies the condition (`.ok ()`), or with a
  cancellation if the workflow is cancelled while it waits. -/
  | waitUntil : (σ → Bool) → (Except Failure Unit → StWf σ α) → StWf σ α
  /-- Cancel a started operation and continue at once. Its outcome becomes a
  cancellation: at once for a timer, through Core for an activity or child
  (as their cancellation options say). Nothing happens if it has resolved
  or is being cancelled already. -/
  | cancel : Handle → StWf σ α → StWf σ α
  /-- Whether the workflow has been asked to cancel. -/
  | cancelRequested : (Bool → StWf σ α) → StWf σ α
  /-- Facts about the run, as of the activation being processed. -/
  | info : (WorkflowInfo → StWf σ α) → StWf σ α
  /-- End the run and start a new one of the same workflow id, with fresh
  history. -/
  | continueAsNew : ContinueAsNew → StWf σ α
  /-- Whether the run takes the new branch of patch `id` (`deprecated`: the
  old branch is gone, only the marker is still written). -/
  | patch : String → Bool → (Bool → StWf σ α) → StWf σ α
  /-- Add or replace search attributes and memo entries of the run. -/
  | upsert : SearchAttributes → Memo → StWf σ α → StWf σ α

/-- A workflow program without state (or that ignores it). -/
abbrev Wf (α : Type) := StWf Unit α

def StWf.bind {σ α β : Type} : StWf σ α → (α → StWf σ β) → StWf σ β
  | .pure a, f => f a
  | .fail msg, _ => .fail msg
  | .start op k, f => .start op (fun h => bind (k h) f)
  | .await hs w k, f => .await hs w (fun rs => bind (k rs) f)
  | .time k, f => .time (fun t => bind (k t) f)
  | .rand k, f => .rand (fun r => bind (k r) f)
  | .getState k, f => .getState (fun st => bind (k st) f)
  | .setState st k, f => .setState st (bind k f)
  | .waitUntil c k, f => .waitUntil c (fun r => bind (k r) f)
  | .cancel h k, f => .cancel h (bind k f)
  | .cancelRequested k, f => .cancelRequested (fun b => bind (k b) f)
  | .info k, f => .info (fun i => bind (k i) f)
  | .continueAsNew can, _ => .continueAsNew can
  | .patch id dep k, f => .patch id dep (fun b => bind (k b) f)
  | .upsert sa m k, f => .upsert sa m (bind k f)

instance {σ : Type} : Monad (StWf σ) where
  pure := .pure
  bind := StWf.bind

namespace Wf

variable {σ : Type}

/-- The workflow's state, as left by the program and its handlers. -/
def get : StWf σ σ := .getState .pure

/-- Replace the workflow's state. -/
def set (st : σ) : StWf σ Unit := .setState st (.pure ())

/-- Change the workflow's state. -/
def modify (f : σ → σ) : StWf σ Unit := .getState fun st => .setState (f st) (.pure ())

/-- Wait until the state satisfies `cond` (checked now, and again after each
activation's handlers have run); a cancellation of the workflow while it
waits is returned as `Except.error`. -/
def tryWaitUntil (cond : σ → Bool) : StWf σ (Except Failure Unit) := .waitUntil cond .pure

/-- Wait until the state satisfies `cond`; a cancellation of the workflow while
it waits ends the workflow as Canceled. -/
def waitUntil (cond : σ → Bool) : StWf σ Unit := .waitUntil cond fun
  | .ok () => .pure ()
  | .error f => .fail f

/-- Whether the workflow has been asked to cancel (by a client, or by its
parent). The request is one-shot: when it arrives, every operation pending
at that moment is cancelled and the step that waits sees the cancellation;
what the workflow starts afterwards, e.g. to clean up, runs normally. -/
def isCancelRequested : StWf σ Bool := .cancelRequested .pure

/-- End the workflow as cancelled: after a cancel request, the workflow
closes as Canceled (otherwise it fails with this cancellation). -/
def cancelled {α : Type} (msg : String := "Workflow canceled") : StWf σ α := .fail (.canceled msg)

/-- Cancel a started operation (see `StWf.cancel`). -/
def cancel (h : Handle) : StWf σ Unit := .cancel h (.pure ())

/-- Current workflow time in milliseconds since the Unix epoch: the time of
the workflow task being processed, the same on replay. Constant within one
activation; it advances when the run resumes after a timer or activity. -/
def now : StWf σ Nat := .time .pure

/-- Facts about the current run (see `WorkflowInfo`): fixed ones such as its
ids and attempt, and those of the activation being processed, such as the
history's length and whether the server suggests continuing as new. -/
def info : StWf σ WorkflowInfo := .info .pure

/-- Whether this run takes the new code path of patch `id`. `true` in a new
run, where it records a marker in the history; when replaying, `true` only if
the history holds that marker, so runs started by older code keep taking the
old path. The answer for an id stays the same for the rest of the run.

```
if ← Wf.patched "send-receipt" then
  let _ ← Wf.executeActivity sendReceiptDef order    -- new code
return order.total                                    -- old and new code
```

A rollout has three steps: (1) branch on `Wf.patched id`, keeping the old
code; (2) once no open run started before step 1, keep only the new code and
call `Wf.deprecatePatch id`; (3) once no open run started before step 2,
remove that call too. -/
def patched (id : String) : StWf σ Bool := .patch id false .pure

/-- Add or replace search attributes of the run, so that visibility queries
(`Client.list`, the `temporal` CLI) find it by them. `Wf.info` shows the new
values at once. A custom attribute must be registered on the server first. -/
def upsertSearchAttributes (sa : SearchAttributes) : StWf σ Unit := .upsert sa [] (.pure ())

/-- Add or replace memo entries of the run (shown by describe and list, not
indexed). `Wf.info` shows the new values at once. -/
def upsertMemo (m : Memo) : StWf σ Unit := .upsert [] m (.pure ())

/-- Step 2 of a patch rollout (see `patched`): the old code path is gone; this
still writes the marker, so histories from step 1 and step 2 replay alike. -/
def deprecatePatch (id : String) : StWf σ Unit := .patch id true fun _ => .pure ()

/-- Next 64-bit value of the run's deterministic random generator. -/
def random : StWf σ UInt64 := .rand .pure

/-- Random number in `[0, n)`; `0` if `n = 0`. Uses a plain remainder, so for
`n` far from a power of two the values are very slightly uneven (bias below
`n / 2^64`). -/
def randomBelow (n : Nat) : StWf σ Nat := do
  let r ← random
  return if n = 0 then 0 else r.toNat % n

/-- Random UUID (version 4) from the run's deterministic generator. -/
def uuid4 : StWf σ String := do
  let hi ← random
  let lo ← random
  return Random.uuid4 hi lo

/-- Wait for one operation and continue with its outcome. -/
def await1 {α : Type} (h : Handle) (k : Outcome → StWf σ α) : StWf σ α :=
  .await [h] .all fun
    | [(_, r)] => k r
    | _ => .fail (.application "internal: await of one handle returned another number of outcomes")

/-- Durable sleep; a cancellation of the workflow while it sleeps is
returned as `Except.error`. -/
def trySleepMs (ms : Nat) : StWf σ (Except Failure Unit) :=
  .start (.timer ms) fun h => await1 h fun r => .pure (r.map fun _ => ())

/-- Durable sleep; a cancellation of the workflow while it sleeps ends the
workflow as Canceled. -/
def sleepMs (ms : Nat) : StWf σ Unit := .start (.timer ms) fun h => await1 h fun
  | .ok _ => .pure ()
  | .error f => .fail f

/-- Call an activity with raw payloads; its failure is returned as `Except.error`. -/
def tryExecuteActivityRaw (type : String) (args : Array Payload) (opts : ActivityOptions := {}) :
    StWf σ (Except Failure Payload) :=
  .start (.activity type args opts) fun h => await1 h .pure

/-- Call an activity with raw payloads; its failure fails the workflow (with
that failure, so its type and causes reach the caller). -/
def executeActivityRaw (type : String) (args : Array Payload) (opts : ActivityOptions := {}) :
    StWf σ Payload :=
  .start (.activity type args opts) fun h => await1 h fun
    | .ok p => .pure p
    | .error f => .fail f

/-- Result of a typed activity call from its raw outcome. -/
def _root_.Temporal.Activity.Definition.outcome {In Out : Type} (d : Activity.Definition In Out) :
    Outcome → Except Failure Out
  | .ok p => (d.output.decode p).mapError fun e =>
      .application s!"cannot decode result of activity {d.name}: {e}" "DecodeError"
  | .error f => .error f

/-- Call a typed activity; its failure, or a result that does not decode, is
returned as `Except.error`. -/
def tryExecuteActivity {In Out : Type} (d : Activity.Definition In Out) (input : In)
    (opts : ActivityOptions := d.options) : StWf σ (Except Failure Out) :=
  .start (.activity d.name #[d.input.encode input] opts) fun h => await1 h fun r =>
    .pure (d.outcome r)

/-- Call a typed activity; its failure, or a result that does not decode,
fails the workflow. -/
def executeActivity {In Out : Type} (d : Activity.Definition In Out) (input : In)
    (opts : ActivityOptions := d.options) : StWf σ Out :=
  .start (.activity d.name #[d.input.encode input] opts) fun h => await1 h fun
    | .ok p => match d.output.decode p with
      | .ok o => .pure o
      | .error e => .fail (.application s!"cannot decode result of activity {d.name}: {e}" "DecodeError")
    | .error f => .fail f

/-- A typed call starts the activity with the encoded input and waits for it,
and with a lawful output codec, a result sent with that codec continues with
the value that was sent: no decode failure between matching definitions. -/
theorem executeActivity_spec {In Out : Type} (d : Activity.Definition In Out)
    (h : d.output.Lawful) (input : In) (opts : ActivityOptions) :
    ∃ k, (executeActivity d input opts : StWf σ Out) =
        .start (.activity d.name #[d.input.encode input] opts) (fun h => await1 h k) ∧
      ∀ o, k (.ok (d.output.encode o)) = .pure o :=
  ⟨_, rfl, fun o => by simp only [h.decode_encode o]⟩

/-! ## Concurrency

`start…` begins an operation and returns at once with a `Future`; the
workflow can start more operations before it waits. `Future.await`,
`Wf.all` and `Wf.race` wait for them. The workflow code itself stays one
sequential, pure program: outcomes arrive in history order, so replay sees
the same order. The operations run in parallel outside it, on the server
(timers) and on any workers (activities). -/

/-- A started operation whose outcome is decoded as `β`. -/
structure Future (β : Type) where
  handle : Handle
  decode : Outcome → Except Failure β

/-- Transform the value a future resolves to. -/
def Future.map {β γ : Type} (f : Future β) (g : β → γ) : Future γ :=
  { handle := f.handle, decode := fun r => g <$> f.decode r }

/-- Start a timer; its future resolves when it fires, or with a cancellation
if it is cancelled. -/
def startTimer (ms : Nat) : StWf σ (Future Unit) :=
  .start (.timer ms) fun h => .pure { handle := h, decode := fun r => r.map fun _ => () }

/-- Start a typed activity without waiting for it. -/
def startActivity {In Out : Type} (d : Activity.Definition In Out) (input : In)
    (opts : ActivityOptions := d.options) : StWf σ (Future Out) :=
  .start (.activity d.name #[d.input.encode input] opts) fun h =>
    .pure { handle := h, decode := d.outcome }

/-- Start an activity with raw payloads without waiting for it. -/
def startActivityRaw (type : String) (args : Array Payload) (opts : ActivityOptions := {}) :
    StWf σ (Future Payload) :=
  .start (.activity type args opts) fun h => .pure { handle := h, decode := id }

/-! ### Local activities

A local activity runs in the worker that runs the workflow: no activity task
goes through the server, and its result is recorded as a marker in the
workflow's history (replay reads it from there and does not run the activity
again). Use it for short steps (well under the workflow task timeout of a
few seconds per attempt is the rule of thumb); anything long, or anything that
must heartbeat, belongs in an ordinary activity. The worker runs local and
ordinary activities from the same registered implementations. -/

/-- Call a typed local activity; its failure, or a result that does not
decode, is returned as `Except.error`. -/
def tryExecuteLocalActivity {In Out : Type} (d : Activity.Definition In Out) (input : In)
    (opts : LocalActivityOptions := .ofActivity d.options) : StWf σ (Except Failure Out) :=
  .start (.localActivity d.name #[d.input.encode input] opts) fun h => await1 h fun r =>
    .pure (d.outcome r)

/-- Call a typed local activity; its failure, or a result that does not
decode, fails the workflow. -/
def executeLocalActivity {In Out : Type} (d : Activity.Definition In Out) (input : In)
    (opts : LocalActivityOptions := .ofActivity d.options) : StWf σ Out :=
  .start (.localActivity d.name #[d.input.encode input] opts) fun h => await1 h fun r =>
    match d.outcome r with
    | .ok o => .pure o
    | .error f => .fail f

/-- Call a local activity with raw payloads; its failure fails the workflow. -/
def executeLocalActivityRaw (type : String) (args : Array Payload)
    (opts : LocalActivityOptions := {}) : StWf σ Payload :=
  .start (.localActivity type args opts) fun h => await1 h fun
    | .ok p => .pure p
    | .error f => .fail f

/-- Start a typed local activity without waiting for it. -/
def startLocalActivity {In Out : Type} (d : Activity.Definition In Out) (input : In)
    (opts : LocalActivityOptions := .ofActivity d.options) : StWf σ (Future Out) :=
  .start (.localActivity d.name #[d.input.encode input] opts) fun h =>
    .pure { handle := h, decode := d.outcome }

/-- Start a local activity with raw payloads without waiting for it. -/
def startLocalActivityRaw (type : String) (args : Array Payload)
    (opts : LocalActivityOptions := {}) : StWf σ (Future Payload) :=
  .start (.localActivity type args opts) fun h => .pure { handle := h, decode := id }

/-- The child's workflow id: the one given, or a UUID from the run's generator. -/
def childId (opts : ChildOptions) : StWf σ String :=
  match opts.workflowId with
  | some id => .pure id
  | none => uuid4

/-- Start a child workflow with raw payloads without waiting for it. -/
def startChildRaw (type : String) (args : Array Payload) (opts : ChildOptions := {}) :
    StWf σ (Future Payload) := do
  let wfId ← childId opts
  .start (.child type wfId args opts) fun h => .pure { handle := h, decode := fun r => r }

/-- Start a typed child workflow without waiting for it. The future resolves
with the child's result, or with an error if it fails, is cancelled, or
cannot start (e.g. its workflow id is in use). -/
def startChild {In Out : Type} (d : Workflow.Definition In Out) (input : In)
    (opts : ChildOptions := {}) : StWf σ (Future Out) := do
  let wfId ← childId opts
  .start (.child d.name wfId #[d.input.encode input] opts) fun h =>
    .pure { handle := h, decode := fun
      | .ok p => (d.output.decode p).mapError
          fun e => .application s!"cannot decode result of child workflow {d.name}: {e}" "DecodeError"
      | .error f => .error f }

/-- Cancel the operation behind a future: awaiting it then gives a
cancellation (unless it resolved before). -/
def Future.cancel {β : Type} (f : Future β) : StWf σ Unit := Wf.cancel f.handle

/-- Wait for one future. -/
def Future.await {β : Type} (f : Future β) : StWf σ (Except Failure β) :=
  await1 f.handle fun r => .pure (f.decode r)

/-- Wait for all futures; outcomes in the order of the list. -/
def all {β : Type} (fs : List (Future β)) : StWf σ (List (Except Failure β)) :=
  .await (fs.map (·.handle)) .all fun rs => .pure ((fs.zip rs).map fun (f, _, r) => f.decode r)

/-- Wait for the first of the futures to resolve (in history order); returns
its index in the list and its outcome. The others keep running; their
outcomes are ignored unless awaited later. `first` cancels them instead. -/
def race {β : Type} (fs : List (Future β)) : StWf σ (Nat × Except Failure β) :=
  .await (fs.map (·.handle)) .any fun
    | [(h, r)] => match fs.findIdx? (·.handle == h) with
      | some i => .pure (i, (fs[i]?.map (·.decode r)).getD (.error (.application "internal: race index")))
      | none => .fail (.application "internal: race resolved a handle it did not wait for")
    | _ => .fail (.application "internal: race resolved a number of handles other than one")

/-- Like `race`, then cancel the others: the first to resolve wins, the rest
are stopped (e.g. a timeout timer, or the work that timed out). -/
def first {β : Type} (fs : List (Future β)) : StWf σ (Nat × Except Failure β) := do
  let (i, r) ← race fs
  for f in fs.eraseIdx i do f.cancel
  return (i, r)

/-- Wait for two futures of different types. -/
def both {β γ : Type} (f : Future β) (g : Future γ) :
    StWf σ (Except Failure β × Except Failure γ) :=
  .await [f.handle, g.handle] .all fun
    | [(_, r), (_, s)] => .pure (f.decode r, g.decode s)
    | _ => .fail (.application "internal: await of two handles returned another number of outcomes")

/-- Run a typed child workflow and wait for its result; its failure fails the
workflow. -/
def executeChild {In Out : Type} (d : Workflow.Definition In Out) (input : In)
    (opts : ChildOptions := {}) : StWf σ Out := do
  let f ← startChild d input opts
  match ← f.await with
  | .ok o => .pure o
  | .error f => .fail f

/-- Run a typed activity for each input in parallel and wait for all; fails
the workflow with the first failure (in input order). -/
def executeAll {In Out : Type} (d : Activity.Definition In Out) (inputs : List In)
    (opts : ActivityOptions := d.options) : StWf σ (List Out) := do
  let fs ← inputs.mapM fun x => startActivity d x opts
  let rs ← all fs
  match rs.mapM id with
  | .ok os => .pure os
  | .error f => .fail f

/-- Fail the workflow with an application failure: `type` names the error
for callers (as an exception class does in other SDKs); `nonRetryable`
stops a workflow retry policy from retrying it. -/
def failWith {α : Type} (msg : String) (type : String := "") (nonRetryable : Bool := false) :
    StWf σ α :=
  .fail (.application msg type nonRetryable)

/-- End this run and continue as a new run of the same workflow id, with
`input` and a fresh history: the usual way to keep the history of a
long-running workflow bounded. Pass the workflow's own definition to start
the same type again (or another one to switch types). Nothing after this
step runs; carry the state the next run needs in `input`.

Continue when the server suggests it (`(← Wf.info).continueAsNewSuggested`)
or after a fixed number of iterations. A client's `result` follows the chain
to the last run. -/
def continueAsNew {In Out α : Type} (d : Workflow.Definition In Out) (input : In)
    (opts : ContinueAsNewOptions := {}) : StWf σ α :=
  .continueAsNew { workflowType := d.name, args := #[d.input.encode input], opts }

/-- Continue as new with raw arguments; an empty `workflowType` means this
run's type. -/
def continueAsNewRaw {α : Type} (args : Array Payload) (workflowType : String := "")
    (opts : ContinueAsNewOptions := {}) : StWf σ α :=
  .continueAsNew { workflowType, args, opts }

/-- Fail the workflow with the given failure, e.g. one an activity returned,
wrapped as the cause of the workflow's own. -/
def throw {α : Type} (f : Failure) : StWf σ α := .fail f

theorem pure_bind {α β : Type} (a : α) (f : α → StWf σ β) : (pure a >>= f : StWf σ β) = f a := rfl

end Wf

/-! ## Signals, queries and updates

Handlers are pure functions over the workflow's state. A signal handler
changes the state; a query handler only reads it (its type has no way to
change it); an update handler validates its input against the state, then
changes the state and returns a result. Handlers run when Core delivers the
message; the program sees their changes the next time it reads the state or
checks a `waitUntil` condition. -/

/-- Raw signal handler: the new state, or why the signal was dropped. -/
abbrev SignalHandler (σ : Type) := σ → Array Payload → Except String σ

/-- Raw query handler: the answer, or the error the caller gets. -/
abbrev QueryHandler (σ : Type) := σ → Array Payload → Except String Payload

/-- Raw update handler. -/
structure UpdateHandler (σ : Type) where
  /-- Accept or reject the update, without changing the state. Run only when
  the update is new, not on replay. -/
  validate : σ → Array Payload → Except String Unit
  /-- The new state and the update's result. -/
  apply : σ → Array Payload → Except String (σ × Payload)

/-- The handlers of a workflow, by message name. -/
structure Handlers (σ : Type) where
  signals : List (String × SignalHandler σ) := []
  queries : List (String × QueryHandler σ) := []
  updates : List (String × UpdateHandler σ) := []

/-- Under worker deployment versioning, whether a workflow type's runs stay
on the deployment version they started on. -/
inductive VersioningBehavior where
  /-- None given: the worker's default (`DeploymentOptions.defaultBehavior`). -/
  | unspecified
  /-- Runs finish on the version they started on; new code reaches only new
  runs, so changes need no patching. For runs that are short next to the
  time a version keeps its workers. -/
  | pinned
  /-- Runs move to the deployment's current version with their next task;
  code changes need patching (`Wf.patched`) as without versioning. For
  long-running workflows. -/
  | autoUpgrade
  deriving Repr, BEq, DecidableEq, Inhabited

/-- A workflow as the worker runs it: a name, a state with its handlers, and a
program over raw payloads. Usually built from a typed definition with
`Workflow.Definition.impl` (no state) or `Workflow.Definition.implWith`. -/
structure Workflow where
  /-- Workflow type, as used by clients when starting it. -/
  name : String
  /-- State shared by the program and the handlers. -/
  σ : Type := Unit
  /-- State when the run starts, before any handler; `()` for no state. -/
  init : σ := by exact ()
  handlers : Handlers σ := {}
  run : Array Payload → StWf σ Payload
  /-- Under worker deployment versioning: whether runs stay on their version
  (set it with `{ d.impl body with versioning := .pinned }`). Ignored by a
  worker without deployment versioning. -/
  versioning : VersioningBehavior := .unspecified

/-- The input payload of a message or run: its first argument, `binary/null`
if there is none (so an `Option` input decodes a missing argument as `none`). -/
def inputPayload (args : Array Payload) : Payload := args[0]?.getD Payload.null

/-- Name and input codec of a signal, shared by senders and the workflow. -/
structure Signal.Definition (In : Type) where
  name : String
  input : Codec In

/-- Name and codecs of a query. -/
structure Query.Definition (In Out : Type) where
  name : String
  input : Codec In
  output : Codec Out

/-- Name and codecs of an update. -/
structure Update.Definition (In Out : Type) where
  name : String
  input : Codec In
  output : Codec Out

/-- Handle a typed signal by changing the state. A signal whose input does not
decode is dropped. -/
def Signal.Definition.handle {σ In : Type} (d : Signal.Definition In) (f : σ → In → σ) :
    String × SignalHandler σ :=
  (d.name, fun st args => match d.input.decode (inputPayload args) with
    | .ok x => .ok (f st x)
    | .error e => .error s!"cannot decode input of signal {d.name}: {e}")

/-- Answer a typed query from the state. -/
def Query.Definition.handle {σ In Out : Type} (d : Query.Definition In Out)
    (f : σ → In → Out) : String × QueryHandler σ :=
  (d.name, fun st args => match d.input.decode (inputPayload args) with
    | .ok x => .ok (d.output.encode (f st x))
    | .error e => .error s!"cannot decode input of query {d.name}: {e}")

/-- Handle a typed update: `validate` may reject it (default: accept all),
`apply` changes the state and gives the result. -/
def Update.Definition.handle {σ In Out : Type} (d : Update.Definition In Out)
    (apply : σ → In → σ × Out) (validate : σ → In → Except String Unit := fun _ _ => .ok ()) :
    String × UpdateHandler σ :=
  let decode := fun args => (d.input.decode (inputPayload args)).mapError
    fun e => s!"cannot decode input of update {d.name}: {e}"
  (d.name, {
    validate := fun st args => decode args >>= validate st
    apply := fun st args => decode args |>.map fun x =>
      let (st', o) := apply st x
      (st', d.output.encode o) })

/-- Implement a typed workflow: decode the input, run `body`, encode its
result. Input that does not decode fails the workflow. -/
def Workflow.Definition.implWith {σ In Out : Type} (d : Workflow.Definition In Out)
    (init : σ) (handlers : Handlers σ) (body : In → StWf σ Out) : Workflow where
  name := d.name
  σ := σ
  init := init
  handlers := handlers
  run args := match d.input.decode (inputPayload args) with
    | .ok x => StWf.bind (body x) fun o => .pure (d.output.encode o)
    | .error e => .fail (.application s!"cannot decode input of workflow {d.name}: {e}" "DecodeError" true)

/-- Implement a typed workflow without state or handlers. -/
def Workflow.Definition.impl {In Out : Type} (d : Workflow.Definition In Out)
    (body : In → Wf Out) : Workflow :=
  d.implWith () {} body

/-- With decodable input, a typed workflow runs its body. -/
theorem Workflow.Definition.implWith_run {σ In Out : Type} (d : Workflow.Definition In Out)
    (init : σ) (handlers : Handlers σ) (body : In → StWf σ Out) (args : Array Payload) (x : In)
    (h : d.input.decode (inputPayload args) = .ok x) :
    (d.implWith init handlers body).run args = StWf.bind (body x) fun o => .pure (d.output.encode o) := by
  simp only [Workflow.Definition.implWith, h]

/-- With decodable input, a typed workflow runs its body. -/
theorem Workflow.Definition.impl_run {In Out : Type} (d : Workflow.Definition In Out)
    (body : In → Wf Out) (args : Array Payload) (x : In)
    (h : d.input.decode (inputPayload args) = .ok x) :
    (d.impl body).run args = StWf.bind (body x) fun o => .pure (d.output.encode o) :=
  d.implWith_run () {} body args x h

end Temporal
