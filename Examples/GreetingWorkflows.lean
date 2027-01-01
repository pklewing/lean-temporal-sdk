import Temporal

/-!
# Greeting example

Workflow `greeting`: calls activity `compose_greeting` with the input name,
sleeps one second (a durable timer), and returns the greeting.

Workflow `entropy`: reads the workflow clock, draws a UUID and rolls a die
with the given number of sides, has activity `echo_stamp` record time and
UUID in history, sleeps one second, and reports whether the values it drew
equal the recorded ones. On a replay from history they must.

Workflow `order`: keeps a list of items, added by signal `add` and read by
query `items`, and waits until update `approve` (rejected while the list is
empty) approves it; then greets every item in parallel.

The worker's `main` is in `Examples.Greeting`; `Tests.Replay` replays
recorded histories of these workflows.

```bash
lake exe greeting-worker &
temporal workflow execute --type greeting --task-queue lean-greeting --input '"Lean"'
temporal workflow execute --type entropy --task-queue lean-greeting --input 6
temporal workflow execute --type fanout --task-queue lean-greeting --input 3
temporal workflow execute --type deadline --task-queue lean-greeting --input 500
temporal workflow execute --type greet-pair --task-queue lean-greeting --input '"Lean"'
temporal workflow start --type order --task-queue lean-greeting --workflow-id order-1
temporal workflow signal --workflow-id order-1 --name add --input '"Lean"'
temporal workflow query --workflow-id order-1 --name items
temporal workflow update execute --workflow-id order-1 --name approve
```
-/

open Temporal

/-- Shared by the workflow that calls it and the worker that implements it. -/
def composeGreetingDef : Activity.Definition String String :=
  { name := "compose_greeting", input := .json String, output := .json String,
    options := { startToCloseMs := 10000 } }

def greetingDef : Workflow.Definition String String :=
  { name := "greeting", input := .json String, output := .json String }

def greetingBody (name : String) : Wf String := do
  let greeting ← Wf.executeActivity composeGreetingDef name
  Wf.sleepMs 1000
  return greeting

def greeting : Workflow := greetingDef.impl greetingBody

/-- Version 2 of `greeting`, changed while version-1 runs may still be open:
it greets a second time, behind patch `farewell`. Runs started by version 1
replay without the second greeting. Registered as `greeting-v2` so that both
versions run side by side in the tests; in production it would replace
`greeting` under the same name. -/
def greetingV2Body (name : String) : Wf String := do
  let greeting ← Wf.executeActivity composeGreetingDef name
  Wf.sleepMs 1000
  if ← Wf.patched "farewell" then
    let again ← Wf.executeActivity composeGreetingDef s!"{name} again"
    return s!"{greeting} {again}"
  return greeting

def greetingV2Def : Workflow.Definition String String := { greetingDef with name := "greeting-v2" }

def greetingV2 : Workflow := greetingV2Def.impl greetingV2Body

def composeGreeting : Activity := composeGreetingDef.impl fun name =>
  return s!"Hello, {name}!"

/-- Whatever the name, the workflow's first step is the activity call: a new
run starts operation 1 and waits for it. Checked by Lean, not by a test. -/
theorem greeting_starts_with_activity (env : Machine.Env) (now : Machine.Tick) (gen : Random.Gen)
    (args : Array Payload) (name : String)
    (h : greetingDef.input.decode (inputPayload args) = .ok name) :
    ∃ k, (Machine.advance env now { nextSeq := 1, gen } greeting.init (greeting.run args)).1.blocked =
      .waiting [⟨1⟩] .all k := by
  rw [greeting, Workflow.Definition.impl_run _ _ _ _ h]
  -- The body starts the activity, then waits for it.
  obtain ⟨k, hk⟩ : ∃ k : Handle → List (Handle × Outcome) → StWf Unit Payload,
      (StWf.bind (greetingBody name) fun o => StWf.pure (greetingDef.output.encode o)) =
      .start (.activity composeGreetingDef.name #[composeGreetingDef.input.encode name]
        composeGreetingDef.options) fun h => .await [h] .all (k h) := ⟨_, rfl⟩
  -- `erw`: the run's state type is `Unit` only up to unfolding.
  rw [hk]
  erw [Machine.advance_start]
  dsimp only
  erw [Machine.advance_await]
  exact ⟨_, rfl⟩

/-- What the `entropy` workflow sends through history. -/
structure Stamp where
  startedMs : Nat
  uuid : String
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, BEq

/-- Returns its input: puts a value into history unchanged. -/
def echoStampDef : Activity.Definition Stamp Stamp :=
  { name := "echo_stamp", input := .json Stamp, output := .json Stamp,
    options := { startToCloseMs := 10000 } }

/-- The echo comes back as the stamp that was sent: `Stamp` derives its
round-trip law (`JsonRoundTrip`), so the output codec of `echo_stamp` is
lawful, and the workflow continues with the decoded stamp, never with a
decode failure. The JSON text layer (`text`) is trusted, as for every
`Codec.json` (see `Temporal.Codec`). -/
theorem echoStamp_returns_sent (text : ∀ s : Stamp,
      Payload.toJson (Payload.ofJson (Lean.toJson s)) = .ok (Lean.toJson s))
    (stamp : Stamp) (opts : ActivityOptions) :
    ∃ k, (Wf.executeActivity echoStampDef stamp opts : Wf Stamp) =
        .start (.activity "echo_stamp" #[echoStampDef.input.encode stamp] opts) (fun h => Wf.await1 h k) ∧
      ∀ s, k (.ok (echoStampDef.output.encode s)) = .pure s :=
  Wf.executeActivity_spec echoStampDef (Codec.json_lawful text) stamp opts

def entropyDef : Workflow.Definition Nat String :=
  { name := "entropy", input := .json Nat, output := .json String }

def entropyBody (sides : Nat) : Wf String := do
  let stamp : Stamp := { startedMs := ← Wf.now, uuid := ← Wf.uuid4 }
  let roll ← Wf.randomBelow sides
  -- On a replay, `stamp` is drawn again while `echoed` comes from history.
  let echoed ← Wf.executeActivity echoStampDef stamp
  Wf.sleepMs 1000
  let resumedMs ← Wf.now
  return s!"started={stamp.startedMs} uuid={stamp.uuid} roll={roll} resumed={resumedMs} \
    replay_consistent={echoed == stamp}"

def entropy : Workflow := entropyDef.impl entropyBody

def echoStamp : Activity := echoStampDef.impl pure

/-- Sleeps the given milliseconds, then returns them: an activity that takes
a known time. -/
def pauseDef : Activity.Definition Nat Nat :=
  { name := "pause", input := .json Nat, output := .json Nat }

def pause : Activity := pauseDef.impl fun ms => do
  IO.sleep ms.toUInt32
  return ms

def fanoutDef : Workflow.Definition Nat String :=
  { name := "fanout", input := .json Nat, output := .json String }

/-- Runs `n` one-second `pause` activities in parallel and reports how long
that took in workflow time: about one second, not `n`. -/
def fanoutBody (n : Nat) : Wf String := do
  let startedMs ← Wf.now
  let done ← Wf.executeAll pauseDef (List.replicate n 1000)
  let endedMs ← Wf.now
  return s!"activities={done.length} elapsed={endedMs - startedMs}"

def fanout : Workflow := fanoutDef.impl fanoutBody

def deadlineDef : Workflow.Definition Nat String :=
  { name := "deadline", input := .json Nat, output := .json String }

/-- Races a `pause` of `ms` milliseconds against a 2 s timer. -/
def deadlineBody (ms : Nat) : Wf String := do
  let work ← Wf.startActivity pauseDef ms
  let timer ← Wf.startTimer 2000
  let (_, winner) ← Wf.race [work.map fun _ => "activity", timer.map fun _ => "timer"]
  return s!"winner={winner.toOption.getD "error"}"

def deadline : Workflow := deadlineDef.impl deadlineBody

def greetPairDef : Workflow.Definition String String :=
  { name := "greet-pair", input := .json String, output := .json String }

/-- Greets `name 1` and `name 2` through two child `greeting` workflows run in
parallel, each an activity followed by a one-second timer, and reports the
elapsed workflow time: about one second, not two. -/
def greetPairBody (name : String) : Wf String := do
  let startedMs ← Wf.now
  let a ← Wf.startChild greetingDef s!"{name} 1"
  let b ← Wf.startChild greetingDef s!"{name} 2"
  let rs ← Wf.all [a, b]
  let endedMs ← Wf.now
  match rs.mapM id with
  | .ok gs => return s!"{String.intercalate " " gs} elapsed={endedMs - startedMs}"
  | .error e => Wf.failWith s!"child failed: {e}"

def greetPair : Workflow := greetPairDef.impl greetPairBody

/-! ## Signals, queries and updates -/

/-- State of an order: items added by signal, approval by update. -/
structure Order where
  items : List String := []
  approved : Bool := false

/-- Add an item to the order. -/
def addItem : Signal.Definition String := { name := "add", input := .json String }

/-- The items so far. -/
def itemsQuery : Query.Definition Unit (List String) :=
  { name := "items", input := .ignore, output := .json (List String) }

/-- Approve the order; returns the number of items. Rejected while there are
none. -/
def approve : Update.Definition Unit Nat := { name := "approve", input := .ignore, output := .json Nat }

def orderDef : Workflow.Definition Unit String := { name := "order", input := .ignore, output := .json String }

def orderHandlers : Handlers Order :=
  { signals := [addItem.handle fun s item => { s with items := s.items ++ [item] }]
    queries := [itemsQuery.handle fun s _ => s.items]
    updates := [approve.handle (fun s _ => ({ s with approved := true }, s.items.length))
      (validate := fun s _ => if s.items.isEmpty then .error "the order has no items" else .ok ())] }

/-- Waits until the order is approved, then greets every item in parallel. -/
def orderBody (_ : Unit) : StWf Order String := do
  Wf.waitUntil (·.approved)
  let s ← Wf.get
  let gs ← Wf.executeAll composeGreetingDef s.items
  return String.intercalate " " gs

def order : Workflow := orderDef.implWith {} orderHandlers orderBody

/-! ## Failures across SDKs

Run against the Python worker in `Tests/python/failures.py`. -/

/-- Options for the Python activities: one attempt, so a retryable failure
reaches the workflow too. -/
def pythonOptions : ActivityOptions :=
  { taskQueue := some "python-failures", startToCloseMs := 10000, retry := { maximumAttempts := some 1 } }

/-- Raises a typed, non-retryable `ApplicationError` with details (Python). -/
def pyValueErrorDef : Activity.Definition String String :=
  { name := "py_value_error", input := .json String, output := .json String, options := pythonOptions }

/-- Raises a plain `RuntimeError` (Python). -/
def pyCrashDef : Activity.Definition String String :=
  { name := "py_crash", input := .json String, output := .json String, options := pythonOptions }

def crossSdkDef : Workflow.Definition String String :=
  { name := "cross-sdk", input := .json String, output := .json String }

/-- What arrived of an activity's failure: type, retryability, message,
source SDK, number of details, whether a stack trace came along. -/
def describeFailure : Except Failure String → String
  | .ok r => s!"ok:{r}"
  | .error f => match f.applicationCause? with
    | some { msg, info := .application type nonRetryable details, source, stackTrace, .. } =>
      s!"{type}|{nonRetryable}|{msg}|{source}|details={details.size}|trace={!stackTrace.isEmpty}"
    | _ => s!"other:{f}"

/-- Calls the two failing Python activities and reports how each failed. -/
def crossSdkBody (name : String) : Wf String := do
  let v ← Wf.tryExecuteActivity pyValueErrorDef name
  let c ← Wf.tryExecuteActivity pyCrashDef name
  return s!"value_error={describeFailure v} crash={describeFailure c}"

def crossSdk : Workflow := crossSdkDef.impl crossSdkBody

/-- Fails with a typed, non-retryable failure with details. -/
def outOfStockActDef : Activity.Definition String Nat :=
  { name := "lean_out_of_stock", input := .json String, output := .json Nat }

def outOfStockAct : Activity := outOfStockActDef.implExcept fun item =>
  throw (.application s!"{item} is out of stock" "OutOfStock" (nonRetryable := true)
    (details := #[Payload.ofString item, Payload.ofValue (0 : Nat)]))

def outOfStockDef : Workflow.Definition String String :=
  { name := "out-of-stock", input := .json String, output := .json String }

/-- Fails with a typed, non-retryable failure. -/
def outOfStock : Workflow := outOfStockDef.impl fun item =>
  Wf.failWith s!"{item} is out of stock" "OutOfStock" (nonRetryable := true)

/-! ## Cancellation -/

/-- Works for `ms` milliseconds in 100 ms steps, heartbeating its progress,
and stops with a cancellation when asked to. -/
def slowWorkDef : Activity.Definition Nat String :=
  { name := "slow_work", input := .json Nat, output := .json String
    options := { startToCloseMs := 120000, heartbeatTimeoutMs := some 2000 } }

def slowWork : Activity := slowWorkDef.implWith fun ctx ms => do
  for step in [0:ms / 100] do
    ctx.heartbeat #[Payload.ofValue step]
    ctx.checkCancelled
    IO.sleep 100
  return s!"worked {ms} ms"

def cleanupDef : Activity.Definition String String :=
  { name := "cleanup", input := .json String, output := .json String }

def cleanup : Activity := cleanupDef.impl fun what => return s!"cleaned up after {what}"

def cancellableDef : Workflow.Definition Nat String :=
  { name := "cancellable", input := .json Nat, output := .json String }

/-- Runs `slow_work` for `ms`. When the workflow is cancelled, it waits for
the activity to stop (`waitCompleted`), cleans up with another activity, and
closes as Canceled. -/
def cancellableBody (ms : Nat) : Wf String := do
  let opts := { slowWorkDef.options with cancellation := .waitCompleted }
  match ← Wf.tryExecuteActivity slowWorkDef ms opts with
  | .ok r => return r
  | .error f =>
    if f.isCanceled then
      let _ ← Wf.executeActivity cleanupDef "slow_work"
      Wf.cancelled
    else Wf.throw f

def cancellable : Workflow := cancellableDef.impl cancellableBody

def workOrTimeoutDef : Workflow.Definition (Nat × Nat) String :=
  { name := "work-or-timeout", input := .json (Nat × Nat), output := .json String }

/-- `slow_work` for `work` ms against a timer of `timeout` ms; the loser is
cancelled (`Wf.first`). -/
def workOrTimeoutBody : Nat × Nat → Wf String
  | (work, timeout) => do
    let w ← Wf.startActivity slowWorkDef work
    let t ← Wf.startTimer timeout
    let (_, r) ← Wf.first [w.map some, t.map fun _ => none]
    return match r with
      | .ok (some s) => s!"work: {s}"
      | .ok none => "timeout"
      | .error f => s!"error: {f}"

def workOrTimeout : Workflow := workOrTimeoutDef.impl workOrTimeoutBody

/-- What the `run-info` workflow reports about its run. -/
structure RunReport where
  workflowId : String
  runId : String
  workflowType : String
  taskQueue : String
  «namespace» : String
  attempt : Nat
  firstExecutionRunId : String
  continuedFromRunId : Option String
  /-- History length at the start and after a timer. -/
  historyLengths : List Nat
  historySizeBytes : Nat
  continueAsNewSuggested : Bool
  deriving Lean.ToJson, Lean.FromJson

def runInfoDef : Workflow.Definition Unit RunReport :=
  { name := "run-info", input := .ignore, output := .json RunReport }

/-- Reports `Wf.info` at the start and after a short timer: the fixed facts
stay, the history grows. -/
def runInfoBody (_ : Unit) : Wf RunReport := do
  let i ← Wf.info
  Wf.sleepMs 100
  let j ← Wf.info
  return { workflowId := i.workflowId, runId := i.runId, workflowType := i.workflowType,
           taskQueue := i.taskQueue, «namespace» := i.«namespace», attempt := i.attempt,
           firstExecutionRunId := i.firstExecutionRunId, continuedFromRunId := i.continuedFromRunId,
           historyLengths := [i.historyLength, j.historyLength], historySizeBytes := j.historySizeBytes,
           continueAsNewSuggested := j.continueAsNewSuggested }

def runInfo : Workflow := runInfoDef.impl runInfoBody

/-! ## Continue-as-new -/

/-- What the `countdown` workflow carries from run to run. -/
structure Countdown where
  /-- Runs still to go after this one. -/
  left : Nat
  /-- Runs so far, this one included. -/
  runs : Nat := 1
  /-- Run id of the first run (filled in by the first run). -/
  firstRunId : String := ""
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, JsonDefaults

/-- What the last run of `countdown` reports. -/
structure CountdownReport where
  runs : Nat
  firstRunId : String
  /-- As `Wf.info` reports them in the last run. -/
  firstExecutionRunId : String
  continuedFromRunId : Option String
  deriving Lean.ToJson, Lean.FromJson

def countdownDef : Workflow.Definition Countdown CountdownReport :=
  { name := "countdown", input := .jsonDefaults Countdown, output := .json CountdownReport }

/-- Waits briefly, then continues as new until `left` reaches 0: each run
starts with a fresh history and gets its state through its input. -/
def countdownBody (c : Countdown) : Wf CountdownReport := do
  let i ← Wf.info
  let first := if c.firstRunId.isEmpty then i.runId else c.firstRunId
  Wf.sleepMs 100
  if c.left = 0 then
    return { runs := c.runs, firstRunId := first, firstExecutionRunId := i.firstExecutionRunId,
             continuedFromRunId := i.continuedFromRunId }
  else
    Wf.continueAsNew countdownDef { left := c.left - 1, runs := c.runs + 1, firstRunId := first }

def countdown : Workflow := countdownDef.impl countdownBody

/-- The input codec of `countdown` decodes what it encodes, so each run gets
the state the previous run passed to `Wf.continueAsNew`, although a caller
may leave out `runs` and `firstRunId`. `Countdown` derives both laws it
needs (`JsonRoundTrip`, and `JsonDefaultsComplete` with `JsonDefaults`); the
JSON text layer (`text`) is trusted, as for every `Codec.json`. -/
theorem countdown_input_lawful
    (text : ∀ c : Countdown, Payload.toJson (Payload.ofJson (Lean.toJson c)) = .ok (Lean.toJson c)) :
    countdownDef.input.Lawful :=
  Codec.jsonDefaults_lawful text

/-! ## Search attributes and memo -/

/-- What `tagged` saw at its start. -/
structure TagReport where
  /-- Search attribute `LeanTestKeyword` at the start. -/
  keyword : Option String
  /-- Memo entry `owner` at the start. -/
  owner : Option String
  /-- Names of the run's search attributes after its upsert. -/
  afterUpsert : List String
  deriving Lean.ToJson, Lean.FromJson

def taggedDef : Workflow.Definition Unit TagReport :=
  { name := "tagged", input := .ignore, output := .json TagReport }

/-- Reads its search attributes and memo, then marks itself done:
`LeanTestKeyword` becomes `done-<old value>` and memo `step` is set. Needs
the custom search attribute `LeanTestKeyword` (Keyword) on the server. -/
def taggedBody (_ : Unit) : Wf TagReport := do
  let i ← Wf.info
  let keyword := match i.searchAttributes.lookup "LeanTestKeyword" with
    | some (.keyword s) => some s
    | _ => none
  Wf.upsertSearchAttributes [("LeanTestKeyword", .keyword s!"done-{keyword.getD ""}")]
  Wf.upsertMemo [("step", Payload.ofString "upserted")]
  let j ← Wf.info
  return { keyword, owner := i.memo.lookup "owner" >>= Payload.toString?,
           afterUpsert := j.searchAttributes.map (·.1) }

def tagged : Workflow := taggedDef.impl taggedBody

/-! ## Local activities -/

/-- Fails its first two attempts (retryably), then greets, saying which
attempt it was and whether it ran as a local activity. -/
def flakyGreetingDef : Activity.Definition String String :=
  { name := "flaky_greeting", input := .json String, output := .json String }

def flakyGreeting : Activity := flakyGreetingDef.implWith fun ctx name => do
  if ctx.attempt < 3 then throw (.application s!"attempt {ctx.attempt} failed" "Flaky")
  return s!"Hello again, {name}! (attempt {ctx.attempt}, {if ctx.isLocal then "local" else "remote"})"

def localGreetingDef : Workflow.Definition String String :=
  { name := "local-greeting", input := .json String, output := .json String }

/-- Retries of `flaky_greeting` wait 1.5 s, longer than its local retry
threshold of 1 s: each wait is a timer in the workflow's history, after which
the next attempt is scheduled. -/
def flakyOptions : LocalActivityOptions :=
  { startToCloseMs := 5000, localRetryThresholdMs := some 1000,
    retry := { initialIntervalMs := some 1500, backoffCoefficient := some 1.0, maximumAttempts := some 5 } }

/-- Greets through a local activity, then through a flaky one that succeeds
on its third attempt. -/
def localGreetingBody (name : String) : Wf String := do
  let hello ← Wf.executeLocalActivity composeGreetingDef name
  let again ← Wf.executeLocalActivity flakyGreetingDef name flakyOptions
  return s!"{hello} {again}"

def localGreeting : Workflow := localGreetingDef.impl localGreetingBody

/-! ## Worker deployment versioning -/

/-- Let a waiting `release-*` run go on. -/
def goSignal : Signal.Definition Unit := { name := "go", input := .ignore }

/-- Waits for signal `go`, then greets. -/
def releaseBody (_ : Unit) : StWf Bool String := do
  Wf.waitUntil id
  Wf.executeActivity composeGreetingDef "release"

def releaseHandlers : Handlers Bool := { signals := [goSignal.handle fun _ _ => true] }

def releasePinnedDef : Workflow.Definition Unit String :=
  { name := "release-pinned", input := .ignore, output := .json String }
def releaseAutoDef : Workflow.Definition Unit String :=
  { name := "release-auto", input := .ignore, output := .json String }

/-- Under deployment versioning, a run stays on the version it started on. -/
def releasePinned : Workflow :=
  { releasePinnedDef.implWith false releaseHandlers releaseBody with versioning := .pinned }

/-- Under deployment versioning, a run moves to the current version. -/
def releaseAuto : Workflow :=
  { releaseAutoDef.implWith false releaseHandlers releaseBody with versioning := .autoUpgrade }

/-! ## Payload codecs

Run by a worker with `xorCodec` on task queue `lean-codec`, against the
Python worker in `Tests/python/codec.py`, which has the same codec. -/

/-- XOR with a repeating key: `xor key (xor key b) = b`. -/
def xorBytes (key b : ByteArray) : ByteArray := Id.run do
  if key.size == 0 then return b
  let mut out := ByteArray.emptyWithCapacity b.size
  for i in [0:b.size] do
    out := out.push (b[i]! ^^^ key[i % key.size]!)
  return out

/-- An example codec with the shape of an encryption codec: each payload is
serialized whole and wrapped in a payload of encoding `binary/xor-example`.
XOR with a fixed key is **not** encryption; it only shows where a cipher
goes (and makes payloads unreadable in the server's history). The Python
worker in `Tests/python/codec.py` has the same codec. -/
def xorCodec (key : ByteArray := "lean-temporal-sdk-example".toUTF8) : PayloadCodec :=
  .wrapping "xor-example" "binary/xor-example" (fun b => pure (xorBytes key b))
    (fun b => pure (xorBytes key b)) (metadata := [("key-id", "example".toUTF8)])

/-- Options for the Python activities of `Tests/python/codec.py`. -/
def pyCodecOptions : ActivityOptions :=
  { taskQueue := some "python-codec", startToCloseMs := 10000, retry := { maximumAttempts := some 1 } }

/-- The name in capitals (Python, with the codec). -/
def pyShoutDef : Activity.Definition String String :=
  { name := "py_shout", input := .json String, output := .json String, options := pyCodecOptions }

/-- Fails with a non-retryable failure whose details hold a string (Python,
with the codec). -/
def pySecretErrorDef : Activity.Definition String String :=
  { name := "py_secret_error", input := .json String, output := .json String, options := pyCodecOptions }

def codecRoundtripDef : Workflow.Definition String String :=
  { name := "codec-roundtrip", input := .json String, output := .json String }

/-- Calls a Lean and a Python activity and reads the details of a Python
failure: every payload passes the codecs of both SDKs. -/
def codecRoundtripBody (name : String) : Wf String := do
  let greeting ← Wf.executeActivity composeGreetingDef name
  let shout ← Wf.executeActivity pyShoutDef name
  let detail := match ← Wf.tryExecuteActivity pySecretErrorDef name with
    | .ok r => s!"no failure ({r})"
    | .error f => match f.applicationCause? with
      | some { info := .application _ _ details, .. } => ((details[0]?) >>= Payload.toString?).getD "no details"
      | _ => s!"other failure: {f}"
  return s!"{greeting}|{shout}|{detail}"

def codecRoundtrip : Workflow := codecRoundtripDef.impl codecRoundtripBody

/-- A protobuf message as input: the Python SDK sends it as `json/protobuf`,
which the worker converts to `binary/protobuf` for `Codec.protobuf`. -/
def describeExecutionDef : Activity.Definition temporal.api.common.v1.WorkflowExecution String :=
  { name := "describe_execution", input := .protobuf _, output := .json String }

def describeExecution : Activity := describeExecutionDef.impl fun e =>
  return s!"{e.workflow_id}/{e.run_id}"

/-- Everything the example worker registers. -/
def exampleWorkflows : Array Workflow :=
  #[greeting, entropy, fanout, deadline, greetPair, order, crossSdk, outOfStock, cancellable,
    workOrTimeout, runInfo, countdown, greetingV2, tagged, localGreeting, releasePinned, releaseAuto,
    codecRoundtrip]
def exampleActivities : Array Activity :=
  #[composeGreeting, echoStamp, pause, outOfStockAct, slowWork, cleanup, flakyGreeting,
    describeExecution]
