import Temporal.Workflow

/-!
Workflows of the unit tests: `Tests.Main` runs them through the interpreter
with hand-built activations, `Tests.Harness` through the test harness
(`Temporal.Testing`). Pure: this module imports no bridge.
-/

open Temporal

def composeGreetingDef : Activity.Definition String String :=
  { name := "compose_greeting", input := .json String, output := .json String }

def greetingDef : Workflow.Definition String String :=
  { name := "greeting", input := .json String, output := .json String }

def greeting : Workflow := greetingDef.impl fun name => do
  let g ← Wf.executeActivity composeGreetingDef name
  Wf.sleepMs 1000
  return g

/-- The same workflow on the raw payload API, with a default for missing input. -/
def greetingRaw : Workflow where
  name := "greeting-raw"
  run args := do
    let name := (args[0]? >>= Payload.toString?).getD "World"
    let g ← Wf.executeActivityRaw "compose_greeting" #[Payload.ofString name]
    Wf.sleepMs 1000
    return g

/-- Reads the clock and draws random values before and after a timer. -/
def entropy : Workflow where
  name := "entropy"
  run _ := do
    let t1 ← Wf.now
    let r ← Wf.random
    let u ← Wf.uuid4
    Wf.sleepMs 1000
    let t2 ← Wf.now
    let d ← Wf.randomBelow 6
    return Payload.ofString s!"{t1}|{r}|{u}|{t2}|{d}"

def svText : SearchValue → String
  | .keyword s => s!"kw:{s}" | .text s => s!"text:{s}" | .int i => s!"int:{i}"
  | .double f => s!"double:{f}" | .bool b => s!"bool:{b}" | .datetime s => s!"dt:{s}"
  | .keywordList l => s!"kws:{l}"

def saText (sa : SearchAttributes) : String :=
  String.intercalate "," (sa.map fun (k, v) => s!"{k}={svText v}")

def fieldsText (f : Fields) : String :=
  String.intercalate "," (f.map fun (k, v) => s!"{k}={(String.fromUTF8? v.data).getD "?"}")

/-- Upserts search attributes and memo; reports them before and after. -/
def tags : Workflow where
  name := "tags"
  run _ := do
    let i ← Wf.info
    Wf.upsertSearchAttributes [("B", .int 2), ("A", .keyword "new")]
    Wf.upsertMemo [("m", Payload.ofString "x")]
    Wf.upsertSearchAttributes []
    let j ← Wf.info
    return Payload.ofString
      s!"{saText i.searchAttributes}|{fieldsText i.memo}|{saText j.searchAttributes}|{fieldsText j.memo}"

/-- A start of `tags` with search attributes and memo. -/
def tagsInit : coresdk.workflow_activation.InitializeWorkflow :=
  { workflow_type := "tags", workflow_id := "wf-1"
    search_attributes := some (SearchAttributes.toProto [("C", .bool true), ("A", .keyword "old")])
    memo := some (Fields.toMemo [("o", Payload.ofString "lean")]) }

def taggedChild : ChildOptions :=
  { memo := [("o", Payload.ofString "l")]
    searchAttributes := [("A", .keyword "k")]
    headers := [("h", Payload.ofString "v")] }

def taggedNext : ContinueAsNewOptions :=
  { memo := some [("o", Payload.ofString "l")]
    searchAttributes := some [("A", .int 1)]
    headers := [("h", Payload.ofString "v")] }

/-- Checks patch `p1` before and after a timer; the new path waits 2 s. -/
def patchy : Workflow where
  name := "patchy"
  run _ := do
    let a ← Wf.patched "p1"
    Wf.sleepMs (if a then 2000 else 1000)
    let b ← Wf.patched "p1"
    return Payload.ofString s!"{a},{b}"

/-- Step 2 of a rollout: only the new path, marker still written. -/
def patchyDeprecated : Workflow where
  name := "patchy-deprecated"
  run _ := do
    Wf.deprecatePatch "p1"
    Wf.sleepMs 2000
    return Payload.ofString "new"

/-- Reads the run's info before and after a timer. -/
def infoProbe : Workflow where
  name := "info-probe"
  run _ := do
    let i ← Wf.info
    Wf.sleepMs 1000
    let j ← Wf.info
    let opt := fun (o : Option String) => o.getD "-"
    let ms := fun (o : Option Nat) => (o.map toString).getD "-"
    return Payload.ofString <| String.intercalate "|"
      [i.workflowId, i.runId, i.workflowType, i.taskQueue, i.«namespace», toString i.attempt,
       i.firstExecutionRunId, opt i.continuedFromRunId,
       opt (i.lastCompletionResult >>= Payload.toString?), opt i.cronSchedule,
       toString i.startTimeMs, ms i.executionTimeoutMs, ms i.runTimeoutMs,
       toString i.historyLength, toString i.historySizeBytes, toString i.continueAsNewSuggested,
       toString (repr i.continueAsNewReasons),
       toString j.historyLength, toString j.historySizeBytes, toString j.continueAsNewSuggested,
       toString (repr j.continueAsNewReasons), j.runId, toString j.attempt]

/-- Composes three greetings in parallel and waits for all of them. -/
def fanout : Workflow where
  name := "fanout"
  run _ := do
    let gs ← Wf.executeAll composeGreetingDef ["a", "b", "c"]
    return Payload.ofString (String.intercalate "|" gs)

/-- Races an activity against a 5 s timer. -/
def deadline : Workflow where
  name := "deadline"
  run _ := do
    let act ← Wf.startActivity composeGreetingDef "x"
    let timer ← Wf.startTimer 5000
    let (i, r) ← Wf.race [act.map some, timer.map fun _ => none]
    return Payload.ofString <| match r with
      | .ok (some g) => s!"{i}:{g}"
      | .ok none => s!"{i}:timeout"
      | .error e => s!"{i}:error {e}"

/-- Waits for an operation it never started. -/
def bogusAwait : Workflow where
  name := "bogus-await"
  run _ := .await [⟨99⟩] .all fun _ => .pure Payload.null

/-- Greets two names through child `greeting` workflows run in parallel. -/
def greetTwo : Workflow where
  name := "greet-two"
  run _ := do
    let a ← Wf.startChild greetingDef "A" { workflowId := some "child-a" }
    let b ← Wf.startChild greetingDef "B" { workflowId := some "child-b" }
    let rs ← Wf.all [a, b]
    match rs.mapM id with
    | .ok gs => return Payload.ofString (String.intercalate "|" gs)
    | .error e => Wf.throw e

/-- One child with the default (generated) workflow id. -/
def oneChild : Workflow where
  name := "one-child"
  run _ := do
    let g ← Wf.executeChild greetingDef "C"
    return Payload.ofString g

/-- A child racing a 5 s timer. -/
def childDeadline : Workflow where
  name := "child-deadline"
  run _ := do
    let c ← Wf.startChild greetingDef "D" { workflowId := some "child-d" }
    let t ← Wf.startTimer 5000
    let (_, w) ← Wf.race [c.map fun _ => "child", t.map fun _ => "timer"]
    return Payload.ofString (w.toOption.getD "error")

/-- State of an order: items added by signal, approval by update. -/
structure Order where
  items : List String := []
  approved : Bool := false

def addItem : Signal.Definition String := { name := "add", input := .json String }
def itemsQuery : Query.Definition Unit (List String) :=
  { name := "items", input := .ignore, output := .json (List String) }
def approve : Update.Definition Unit Nat := { name := "approve", input := .ignore, output := .json Nat }
def orderDef : Workflow.Definition Unit String := { name := "order", input := .ignore, output := .json String }

/-- Waits until approved, then greets every item in parallel. -/
def order : Workflow := orderDef.implWith ({} : Order)
  { signals := [addItem.handle fun s i => { s with items := s.items ++ [i] }]
    queries := [itemsQuery.handle fun s _ => s.items]
    updates := [approve.handle (fun s _ => ({ s with approved := true }, s.items.length))
      (validate := fun s _ => if s.items.isEmpty then .error "no items" else .ok ())] }
  fun _ => do
    Wf.waitUntil (·.approved)
    let s ← Wf.get
    let gs ← Wf.executeAll composeGreetingDef s.items
    return String.intercalate " " gs

/-- Calls an activity and describes the error it failed with; fails with
the failure itself if there is no application error in it. -/
def classify : Workflow where
  name := "classify"
  run _ := do
    match ← Wf.tryExecuteActivity composeGreetingDef "x" with
    | .ok g => return Payload.ofString g
    | .error f => match f.applicationCause? with
      | some { msg, info := .application type nonRetryable details, .. } =>
        return Payload.ofString s!"{type}|{nonRetryable}|{msg}|{details.size}"
      | _ => Wf.throw f

/-- Fails with a typed, non-retryable application failure. -/
def outOfStock : Workflow where
  name := "out-of-stock"
  run _ := Wf.failWith "no stock left" "OutOfStock" (nonRetryable := true)

/-! ## Cancellation workflows -/

/-- Does some work; if cancelled, cleans up with another activity and closes
as Canceled. -/
def cleanup : Workflow where
  name := "cleanup"
  run _ := do
    match ← Wf.tryExecuteActivity composeGreetingDef "work" with
    | .ok g => return Payload.ofString g
    | .error f =>
      if f.isCanceled then
        let _ ← Wf.executeActivity composeGreetingDef "cleanup"
        Wf.cancelled
      else Wf.throw f

/-- Sleeps through a cancellation and completes anyway, reporting whether it
was asked to cancel. -/
def ignoresCancel : Workflow where
  name := "ignores-cancel"
  run _ := do
    let _ ← Wf.trySleepMs 1000
    return Payload.ofString s!"done:{← Wf.isCancelRequested}"

/-- An activity against a 5 s timeout; the loser is cancelled. -/
def firstOf : Workflow where
  name := "first-of"
  run _ := do
    let act ← Wf.startActivity composeGreetingDef "x"
    let timer ← Wf.startTimer 5000
    let (i, r) ← Wf.first [act.map some, timer.map fun _ => none]
    return Payload.ofString <| match r with
      | .ok (some g) => s!"{i}:{g}"
      | .ok none => s!"{i}:timeout"
      | .error e => s!"{i}:error {e}"

/-- Cancels its own activity twice, then waits for it. -/
def cancelTwice : Workflow where
  name := "cancel-twice"
  run _ := do
    let a ← Wf.startActivity composeGreetingDef "x"
    a.cancel
    a.cancel
    return Payload.ofString <| match ← a.await with
      | .ok g => g
      | .error f => s!"canceled={f.isCanceled}"

/-- Cancels its own timer and fails with the cancellation (no cancel request). -/
def selfCancel : Workflow where
  name := "self-cancel"
  run _ := do
    let t ← Wf.startTimer 5000
    t.cancel
    match ← t.await with
    | .ok () => return Payload.ofString "fired"
    | .error f => Wf.throw f

/-- Calls a local activity and returns its result. -/
def localGreet : Workflow where
  name := "local-greet"
  run _ := do return Payload.ofString (← Wf.executeLocalActivity composeGreetingDef "x")

/-- Starts a local activity, cancels it and reports how it ended. -/
def localCancel : Workflow where
  name := "local-cancel"
  run _ := do
    let a ← Wf.startLocalActivity composeGreetingDef "x"
    a.cancel
    return Payload.ofString <| match ← a.await with
      | .ok g => g
      | .error f => s!"canceled={f.isCanceled}"

/-- Waits for a child workflow. -/
def awaitChild : Workflow where
  name := "await-child"
  run _ := do
    let g ← Wf.executeChild greetingDef "E" { workflowId := some "child-e" }
    return Payload.ofString g

/-- Counts up through runs: waits 1 s, then continues as new with the next
number (raw, so the type is left empty) until 2. -/
def loop : Workflow where
  name := "loop"
  run args := do
    let n := (args[0]? >>= Payload.toString? >>= String.toNat?).getD 0
    Wf.sleepMs 1000
    if n < 2 then Wf.continueAsNewRaw #[Payload.ofString (toString (n + 1))]
    return Payload.ofString s!"done {n}"

def tallyDef : Workflow.Definition (List String) String :=
  { name := "tally", input := .json (List String), output := .json String }

/-- Collects items by signal and continues as new, carrying them, once it
has one. -/
def tally : Workflow := tallyDef.implWith ({} : Order)
  { signals := [addItem.handle fun s i => { s with items := s.items ++ [i] }] }
  fun carried => do
    Wf.waitUntil (·.items.length ≥ 1)
    let s ← Wf.get
    Wf.continueAsNew tallyDef (carried ++ s.items)

/-- Continues at once as another workflow type, with options. -/
def hop : Workflow where
  name := "hop"
  run _ := Wf.continueAsNew tallyDef ["x"]
    { taskQueue := some "q2", runTimeoutMs := some 60000, taskTimeoutMs := some 5500,
      retry := some { maximumAttempts := some 3 } }

def digestDef : Activity.Definition ByteArray Unit :=
  { name := "digest", input := .bytes, output := .null }

def protoEchoDef : Workflow.Definition temporal.api.common.v1.WorkflowExecution
    temporal.api.common.v1.WorkflowExecution :=
  { name := "proto-echo", input := .protobuf _, output := .protobuf _ }

/-- Uses the protobuf, bytes and null codecs, so the purity check
covers them. -/
def protoEcho : Workflow := protoEchoDef.impl fun e => do
  Wf.executeActivity digestDef e.workflow_id.toUTF8
  return { e with run_id := "echo" }
