import Temporal.Machine
import Temporal.Client
import Temporal.Purity
import Temporal.Worker
import Tests.Workflows
import Tests.Harness

/-!
Unit tests for the activation interpreter, without a server: feed the
activations Core would send for the greeting workflow and check the commands,
including a protobuf round trip of every activation and completion. Also checks
the JSON text layer of `Codec.json`, which the round-trip proofs trust.
-/

open Temporal Machine
open coresdk.workflow_activation (WorkflowActivation WorkflowActivationJob)
open coresdk.workflow_completion (WorkflowActivationCompletion)


def env : Env :=
  { workflows := #[greeting, greetingRaw, entropy, fanout, deadline, bogusAwait, greetTwo, oneChild,
                   childDeadline, order, classify, outOfStock, cleanup, ignoresCancel, firstOf,
                   cancelTwice, selfCancel, awaitChild, infoProbe, loop, tally, hop, patchy, patchyDeprecated, tags,
                   localGreet, localCancel, protoEcho], taskQueue := "q",
    «namespace» := "ns" }

-- The workflows the tests register are pure too.
#check_workflow_purity env

-- No test takes a workflow program apart; `bogusAwait` builds one
-- from a constructor on purpose, which is allowed.
#check_workflow_api

def job (v : WorkflowActivationJob.variant_Type) : WorkflowActivationJob := { variant := some v }

def activation (jobs : Array WorkflowActivationJob) (atMs : Nat := 0) : WorkflowActivation :=
  { run_id := "run-1", jobs := jobs,
    timestamp := some { seconds := Int64.ofNat (atMs / 1000),
                        nanos := Int32.ofNat ((atMs % 1000) * 1000000) } }

/-- A payload's data as text. -/
def text (p : Payload) : String := (String.fromUTF8? p.data).getD "?"

def summary (c : WorkflowActivationCompletion) : List String :=
  match c.status with
  | some (.successful s) => s.commands.toList.map fun cmd =>
    match cmd.variant with
    | some (.schedule_activity a) =>
      s!"activity#{a.seq}:{a.activity_type}:{(a.arguments[0]? >>= Payload.toString?).getD ""}"
    | some (.start_timer t) =>
      s!"timer#{t.seq}:{(t.start_to_fire_timeout.map (·.seconds)).getD 0}s"
    | some (.start_child_workflow_execution c) =>
      s!"child#{c.seq}:{c.workflow_type}:{c.workflow_id}:{(c.input[0]? >>= Payload.toString?).getD ""}"
    | some (.update_response u) => s!"update:{u.protocol_instance_id}:" ++ match u.response with
      | some (.accepted _) => "accepted"
      | some (.rejected f) => s!"rejected:{f.«message»}"
      | some (.completed p) => s!"completed:{text p}"
      | none => "none"
    | some (.respond_to_query q) => s!"query:{q.query_id}:" ++ match q.variant with
      | some (.succeeded r) => (r.response.map text).getD ""
      | some (.failed f) => s!"error:{f.«message»}"
      | none => "none"
    | some (.cancel_timer t) => s!"cancel_timer#{t.seq}"
    | some (.request_cancel_activity a) => s!"cancel_activity#{a.seq}"
    | some (.schedule_local_activity a) =>
      s!"local#{a.seq}:{a.activity_type}:{(a.arguments[0]? >>= Payload.toString?).getD ""}:\
        attempt{a.attempt}:id{a.activity_id}:\
        {(a.original_schedule_time.map (·.seconds.toInt)).getD 0}"
    | some (.request_cancel_local_activity a) => s!"cancel_local#{a.seq}"
    | some (.cancel_child_workflow_execution c) => s!"cancel_child#{c.child_workflow_seq}"
    | some (.cancel_workflow_execution _) => "cancelled"
    | some (.upsert_workflow_search_attributes u) =>
      s!"upsert:{saText (SearchAttributes.ofProto (u.search_attributes.getD {}))}"
    | some (.modify_workflow_properties m) =>
      s!"memo:{fieldsText (Fields.ofMap (m.upserted_memo.getD {}).fields)}"
    | some (.set_patch_marker m) => s!"patch:{m.patch_id}{if m.deprecated then ":deprecated" else ""}"
    | some (.continue_as_new_workflow_execution c) =>
      let secs := fun (d : Option google.protobuf.Duration) =>
        (d.map fun d => s!"{d.seconds.toInt}.{d.nanos.toInt / 100000000}").getD "-"
      s!"continue:{c.workflow_type}:{String.intercalate "," (c.arguments.toList.map text)}:\
        {c.task_queue}:{secs c.workflow_run_timeout}:{secs c.workflow_task_timeout}:\
        {(c.retry_policy.map (·.maximum_attempts.toInt)).getD 0}"
    | some (.complete_workflow_execution r) =>
      s!"complete:{(r.result >>= Payload.toString?).getD ""}"
    | some (.fail_workflow_execution f) =>
      let f := (f.failure.map Failure.ofProto).getD (.application "")
      s!"fail:{f.text}{if f.nonRetryable then " [non-retryable]" else ""}"
    | _ => "other"
  | some (.failed f) => [s!"FAILED:{(f.failure.map (·.«message»)).getD ""}"]
  | none => []

def roundTrip {α : Type} [Protobuf.ProtoMessage α] (a : α) : Except String α :=
  match Protobuf.encode a with
  | .ok bytes => (Protobuf.decode bytes).mapError (fun e => s!"{repr e}")
  | .error e => .error s!"{repr e}"

/-- Run activations through the interpreter, as the worker would after decoding. -/
def run (acts : List WorkflowActivation) : Except String (List (List String)) :=
  go none acts
where
  /-- The cached run is threaded as an argument: it holds the workflow's state
  type, so it lives in `Type 1` and cannot be a `do` variable. -/
  go (st : Option RunState) : List WorkflowActivation → Except String (List (List String))
    | [] => .ok []
    | a :: as => do
      let a ← roundTrip a
      let r := activate env st a
      let c ← roundTrip r.2
      return summary c :: (← go r.1 as)

def expect (name : String) (got : Except String (List (List String)))
    (want : List (List String)) : IO Bool := do
  match got with
  | .ok g =>
    if g == want then IO.println s!"ok   {name}"; return true
    else IO.println s!"FAIL {name}\n  got  {g}\n  want {want}"; return false
  | .error e => IO.println s!"FAIL {name}: {e}"; return false

def resolved (seq : UInt32) (p : Payload) : WorkflowActivationJob :=
  job (.resolve_activity { seq, result := some { status := some (.completed { result := some p }) } })

/-- An activity failure as Core reports it: "Activity task failed", with
the activity's own error as the cause. -/
def failedAct (seq : UInt32) (msg : String) (type : String := "") (nonRetryable : Bool := false)
    (details : Array Payload := #[]) : WorkflowActivationJob :=
  job (.resolve_activity { seq, result := some { status := some (.failed {
    failure := some (Failure.toProto
      { msg := "Activity task failed"
        source := ""
        info := .activity "compose_greeting" (toString seq) .RETRY_STATE_NON_RETRYABLE_FAILURE
        cause := some { msg, info := .application type nonRetryable details, source := "PythonSDK" } }) }) } })

/-- An activity cancellation as Core reports it: an activity failure whose
cause is a cancellation. -/
def cancelledAct (seq : UInt32) : WorkflowActivationJob :=
  job (.resolve_activity { seq, result := some { status := some (.cancelled {
    failure := some (Failure.toProto
      { msg := "Activity cancelled", source := ""
        info := .activity "compose_greeting" (toString seq) .RETRY_STATE_CANCEL_REQUESTED
        cause := some (Failure.canceled "Activity cancelled") }) }) } })

/-- A local activity attempt's result. -/
def localDone (seq : UInt32) (p : Payload) : WorkflowActivationJob :=
  job (.resolve_activity { seq, is_local := true, result := some { status := some (.completed { result := some p }) } })

def doBackoff (attempt : UInt32) (ms : Nat) : coresdk.activity_result.DoBackoff :=
  { attempt, backoff_duration := some (duration ms), original_schedule_time := some { seconds := 100 } }

/-- Core asks for a backoff before attempt `attempt` of a local activity. -/
def localBackoff (seq attempt : UInt32) (ms : Nat) : WorkflowActivationJob :=
  job (.resolve_activity { seq, is_local := true, result := some { status := some (.backoff (doBackoff attempt ms)) } })

def oops : coresdk.activity_result.Failure := { failure := some (Failure.application "boom" "Oops" true).toProto }

/-- A local activity attempt that failed for good. -/
def localFailed (seq : UInt32) : WorkflowActivationJob :=
  job (.resolve_activity { seq, is_local := true, result := some { status := some (.failed oops) } })

def localCancellation : coresdk.activity_result.Cancellation :=
  { failure := some (Failure.canceled "Local activity cancelled").toProto }

/-- A local activity attempt cancelled, as Core reports it. -/
def localCancelledAct (seq : UInt32) : WorkflowActivationJob :=
  job (.resolve_activity { seq, is_local := true, result := some { status := some (.cancelled localCancellation) } })

def childCancelled (seq : UInt32) : WorkflowActivationJob :=
  let status : coresdk.child_workflow.ChildWorkflowResult :=
    { status := some (.cancelled { failure := some (Failure.canceled "Child cancelled").toProto }) }
  job (.resolve_child_workflow_execution { seq, result := some status })

def cancelWf : WorkflowActivationJob := job (.cancel_workflow { reason := "by client" })

def childStarted (seq : UInt32) : WorkflowActivationJob :=
  job (.resolve_child_workflow_execution_start { seq, status := some (.succeeded { run_id := s!"run-{seq}" }) })

def childStartFailed (seq : UInt32) : WorkflowActivationJob :=
  job (.resolve_child_workflow_execution_start { seq, status := some (.failed {
    workflow_id := "child-a", workflow_type := "greeting",
    cause := .START_CHILD_WORKFLOW_EXECUTION_FAILED_CAUSE_WORKFLOW_ALREADY_EXISTS }) })

def childDone (seq : UInt32) (p : Payload) : WorkflowActivationJob :=
  job (.resolve_child_workflow_execution { seq, result := some { status := some (.completed { result := some p }) } })

def childFailed (seq : UInt32) (msg cause : String) : WorkflowActivationJob :=
  job (.resolve_child_workflow_execution { seq, result := some { status := some (.failed {
    failure := some { «message» := msg, cause := some { «message» := cause } } }) } })

def signal (name : String) (arg : String) : WorkflowActivationJob :=
  job (.signal_workflow { signal_name := name, input := #[Payload.ofString arg] })

def update (pid name : String) (validate : Bool := true) : WorkflowActivationJob :=
  job (.do_update { id := pid, protocol_instance_id := pid, name, run_validator := validate })

def query (id type : String) : WorkflowActivationJob :=
  job (.query_workflow { query_id := id, query_type := type })

def start (wfType : String) (args : Array Payload) (seed : UInt64 := 0) : WorkflowActivationJob :=
  job (.initialize_workflow { workflow_type := wfType, workflow_id := "wf-1", arguments := args,
                              randomness_seed := seed })

def reseed (seed : UInt64) : WorkflowActivationJob :=
  job (.update_random_seed { randomness_seed := seed })

/-- The entropy workflow: started at `t0` with `seed`, timer fired at `t1`. -/
def entropyRun (seed : UInt64) (t0 t1 : Nat) (extra : Array WorkflowActivationJob := #[]) :
    List WorkflowActivation :=
  [activation #[start "entropy" #[] seed] t0, activation (extra.push (job (.fire_timer { seq := 1 }))) t1]

/-- What the entropy workflow must return, computed straight from the generator. -/
def entropyExpected (seed : UInt64) (t0 t1 : Nat) (reseedTo : Option UInt64 := none) : String :=
  let g := Random.Gen.ofSeed seed
  let (r, g) := g.next
  let (hi, g) := g.next
  let (lo, g) := g.next
  let g := match reseedTo with | some s => Random.Gen.ofSeed s | none => g
  let (d, _) := g.next
  s!"{t0}|{r}|{Random.uuid4 hi lo}|{t1}|{d.toNat % 6}"

def t0 : Nat := 1766400000250   -- 2025-12-22T10:40:00.250Z
def t1 : Nat := t0 + 1000

/-- The info probe: started as the second attempt of a run continued from
another one, then its timer fires when the server suggests continuing as new. -/
def infoRun (replaying : Bool := false) : List WorkflowActivation :=
  [{ activation #[job (.initialize_workflow {
        workflow_type := "info-probe", workflow_id := "wf-info", attempt := 2
        first_execution_run_id := "run-0", continued_from_execution_run_id := "run-prev"
        last_completion_result := some { payloads := #[Payload.ofString "last"] }
        start_time := some { seconds := 1766400000, nanos := 0 }
        workflow_run_timeout := some { seconds := 60, nanos := 500000000 } })] t0 with
     history_length := 3, history_size_bytes := 512, is_replaying := replaying },
   { activation #[job (.fire_timer { seq := 1 })] t1 with
     history_length := 9, history_size_bytes := 51200000, continue_as_new_suggested := true
     suggest_continue_as_new_reasons := #[.SUGGEST_CONTINUE_AS_NEW_REASON_HISTORY_SIZE_TOO_LARGE,
                                          .SUGGEST_CONTINUE_AS_NEW_REASON_TOO_MANY_UPDATES]
     is_replaying := replaying }]

/-- `decode (encode x) = .ok x` through the real JSON text layer. -/
def codecRoundTrip {α : Type} [BEq α] [ToString α] [Lean.ToJson α] [Lean.FromJson α]
    (name : String) (xs : List α) : IO Bool := do
  let c := Codec.json α
  let bad := xs.filter fun x => match c.decode (c.encode x) with
    | .ok y => !(y == x)
    | .error _ => true
  if bad.isEmpty then IO.println s!"ok   codec round trip {name}"; return true
  else IO.println s!"FAIL codec round trip {name}: {bad}"; return false

/-- A structure with required fields, closed defaults and a default that
depends on another field. -/
structure Defaults where
  left : Nat
  runs : Nat := 1
  name : String := "x"
  tags : List String := ["a"]
  note : Option String := none
  later : Nat := left + 1
  deriving Lean.ToJson, Lean.FromJson, JsonDefaults, BEq, Repr

instance : ToString Defaults := ⟨fun d => reprStr d⟩

/-- What `Codec.jsonDefaults` decodes from a JSON text, or the error. -/
def decodeDefaults (text : String) : String :=
  match (Codec.jsonDefaults Defaults).decode (Payload.ofJson (Lean.Json.parse text |>.toOption.get!)) with
  | .ok d => reprStr d
  | .error e => s!"error: {e}"

def defaultsMin : Defaults := { left := 0, later := 0 }
def defaultsFull : Defaults := { left := 3, runs := 7, name := "", tags := [], note := some "n", later := 2 }

def jsonDefaultsTests : IO Bool := do
  let cases : List (String × String × (String → Bool)) := [
    ("missing fields take their defaults", "{\"left\": 2, \"later\": 9}",
      (· == reprStr ({ left := 2, later := 9 } : Defaults))),
    ("a given field wins over its default", "{\"left\": 2, \"runs\": 5, \"name\": \"y\", \"later\": 0}",
      (· == reprStr ({ left := 2, runs := 5, name := "y", later := 0 } : Defaults))),
    ("a wrong type in a given field is an error", "{\"left\": 2, \"runs\": \"five\", \"later\": 0}",
      (·.startsWith "error")),
    ("a field without a default is required", "{\"runs\": 5, \"later\": 0}", (·.startsWith "error")),
    ("a default that depends on other fields is required", "{\"left\": 2}", (·.startsWith "error")),
    ("an input that is not an object is an error", "[1]", (·.startsWith "error"))]
  let mut ok := true
  for (name, text, good) in cases do
    let got := decodeDefaults text
    if good got then IO.println s!"ok   json defaults: {name}"
    else IO.println s!"FAIL json defaults: {name}: {got}"; ok := false
  -- Encoding writes every field, the same JSON as `Codec.json`.
  let samples := [defaultsMin, defaultsFull]
  let sameEncoding := samples.all fun d =>
    ((Codec.jsonDefaults Defaults).encode d).data == ((Codec.json Defaults).encode d).data
  let roundTrip := samples.all fun d =>
    match (Codec.jsonDefaults Defaults).decode ((Codec.jsonDefaults Defaults).encode d) with
    | .ok y => y == d
    | .error _ => false
  for (name, good) in [("encoding is Codec.json's", sameEncoding), ("decode inverts encode", roundTrip)] do
    if good then IO.println s!"ok   json defaults: {name}"
    else IO.println s!"FAIL json defaults: {name}"; ok := false
  return ok

/-- Nested structures with defaults: `NestedLine` inside `NestedOrder` inside
`NestedInput`, as a list, an option and a plain field. -/
structure NestedLine where
  sku : String
  qty : Nat := 1
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, JsonDefaults, BEq, Repr

structure NestedOrder where
  id : String
  priority : Nat := 2
  lines : List NestedLine := []
  gift : Option NestedLine := none
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, JsonDefaults, BEq, Repr

structure NestedInput where
  order : NestedOrder
  backup : NestedOrder := { id := "b" }
  extra : Array NestedLine := #[]
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, JsonDefaults, BEq, Repr

/-- What `Codec.jsonDefaults NestedInput` decodes from a JSON text, or the error. -/
def decodeOrderInput (text : String) : String :=
  match (Codec.jsonDefaults NestedInput).decode (Payload.ofJson (Lean.Json.parse text |>.toOption.get!)) with
  | .ok d => reprStr d
  | .error e => s!"error: {e}"

def orderFull : NestedInput :=
  { order := { id := "o", priority := 0, lines := [{ sku := "a", qty := 0 }], gift := some { sku := "g", qty := 5 } },
    backup := { id := "c", lines := [] }, extra := #[{ sku := "e", qty := 9 }] }

def nestedJsonDefaultsTests : IO Bool := do
  let cases : List (String × String × (String → Bool)) := [
    ("a nested default is filled in", "{\"order\": {\"id\": \"o-1\"}}",
      (· == reprStr ({ order := { id := "o-1" } } : NestedInput))),
    ("two levels deep, in a list, an option and an array",
      "{\"order\": {\"id\": \"o-1\", \"lines\": [{\"sku\": \"a\"}, {\"sku\": \"b\", \"qty\": 3}], \"gift\": {\"sku\": \"g\"}}, \"extra\": [{\"sku\": \"e\"}]}",
      (· == reprStr ({ order := { id := "o-1", lines := [{ sku := "a" }, { sku := "b", qty := 3 }], gift := some { sku := "g" } },
                       extra := #[{ sku := "e" }] } : NestedInput))),
    ("a given nested field wins over its default", "{\"order\": {\"id\": \"o-1\", \"priority\": 7}, \"backup\": {\"id\": \"x\"}}",
      (· == reprStr ({ order := { id := "o-1", priority := 7 }, backup := { id := "x" } } : NestedInput))),
    ("a wrong type inside a nested object is an error", "{\"order\": {\"id\": \"o-1\", \"priority\": \"high\"}}",
      (·.startsWith "error")),
    ("a wrong type two levels deep is an error", "{\"order\": {\"id\": \"o-1\", \"lines\": [{\"sku\": 1}]}}",
      (·.startsWith "error")),
    ("a nested field without a default is required", "{\"order\": {\"priority\": 1}}", (·.startsWith "error")),
    ("a missing field without a default is required", "{\"backup\": {\"id\": \"x\"}}", (·.startsWith "error")),
    ("a nested value that is not an object is an error", "{\"order\": 5}", (·.startsWith "error"))]
  let mut ok := true
  for (name, text, good) in cases do
    let got := decodeOrderInput text
    if good got then IO.println s!"ok   nested json defaults: {name}"
    else IO.println s!"FAIL nested json defaults: {name}: {got}"; ok := false
  let samples : List NestedInput := [{ order := { id := "o" } }, orderFull]
  let sameEncoding := samples.all fun d =>
    ((Codec.jsonDefaults NestedInput).encode d).data == ((Codec.json NestedInput).encode d).data
  let roundTrip := samples.all fun d =>
    match (Codec.jsonDefaults NestedInput).decode ((Codec.jsonDefaults NestedInput).encode d) with
    | .ok y => y == d
    | .error _ => false
  -- `complete` of `Codec.jsonDefaults_lawful`, on the samples.
  let complete := samples.all fun d => JsonDefaults.fill NestedInput (Lean.toJson d) == Lean.toJson d
  for (name, good) in [("encoding is Codec.json's", sameEncoding), ("decode inverts encode", roundTrip),
      ("filling in changes no encoded value", complete)] do
    if good then IO.println s!"ok   nested json defaults: {name}"
    else IO.println s!"FAIL nested json defaults: {name}"; ok := false
  return ok

/-! ### The law of `Codec.jsonDefaults`

`deriving JsonDefaults` proves that filling in changes no encoded value
(`JsonDefaultsComplete`), so with `JsonRoundTrip` the codec is lawful given
only the trusted JSON text layer, nested defaults included. -/

example : JsonDefaultsComplete Defaults := inferInstance
example (text : ∀ d : NestedInput, Payload.toJson (Payload.ofJson (Lean.toJson d)) = .ok (Lean.toJson d)) :
    (Codec.jsonDefaults NestedInput).Lawful :=
  Codec.jsonDefaults_lawful text

/-- Fields named `f?`, which `ToJson` writes under `"f"` and only when they are
`some`: a default `none`, and nested defaults inside such a field. -/
structure OptKeys where
  id : String
  note? : Option String := none
  line? : Option NestedLine
  lines : List (Option NestedLine) := []
  deriving Lean.ToJson, Lean.FromJson, JsonDefaults, BEq, Repr

example : JsonDefaultsComplete OptKeys := inferInstance

-- A default other than `none` for a field named `f?` would decode an encoded `none` as the default.
/--
error: cannot derive JsonDefaults for OptDefault: field `retries?` has a default other than `none`; `ToJson` leaves the field out when it is `none`, so filling in the default would decode `none` as the default. Use `none` as its default, or drop the `?` from its name
-/
#guard_msgs in
structure OptDefault where
  retries? : Option Nat := some 3
  deriving Lean.ToJson, Lean.FromJson, JsonDefaults

def optKeysTests : IO Bool := do
  let decode (text : String) : String :=
    match (Codec.jsonDefaults OptKeys).decode (Payload.ofJson (Lean.Json.parse text |>.toOption.get!)) with
    | .ok d => reprStr d
    | .error e => s!"error: {e}"
  let cases : List (String × String × OptKeys) := [
    ("a missing f? field is none", "{\"id\": \"a\"}", { id := "a", line? := none }),
    ("defaults inside an f? field are filled in, under its JSON key",
      "{\"id\": \"a\", \"note\": \"n\", \"line\": {\"sku\": \"s\"}, \"lines\": [null, {\"sku\": \"t\"}]}",
      { id := "a", note? := some "n", line? := some { sku := "s" }, lines := [none, some { sku := "t" }] })]
  let mut ok := true
  for (name, text, want) in cases do
    let got := decode text
    if got == reprStr want then IO.println s!"ok   json defaults: {name}"
    else IO.println s!"FAIL json defaults: {name}: {got}"; ok := false
  return ok

/-! ## Derived round-trip laws

Types that derive `JsonRoundTrip`: the law is proved when they
are declared; the tests check the same property through the real JSON text
layer, and that the JSON is the one Lean's derived instances write. -/

inductive Priority where
  | low | normal | high
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, BEq, Repr

structure Parcel where
  sku : String
  qty : Nat
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, BEq, Repr

structure Shipment where
  orderId : String
  «type» : String
  priority : Priority
  parcels : Array Parcel
  tags : List String
  note : Option String
  express : Option Priority
  weight : Int := 0
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, BEq, Repr

structure Tracked extends Shipment where
  carrier : String
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, BEq, Repr

structure NoFields where
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, BEq, Repr

-- What the deriving handler rejects, with the reason.
/--
error: cannot derive JsonRoundTrip for WithFloat: field `x` of type Float has no JsonRoundTrip instance (an `Option` needs JsonNotNull for its element type)
-/
#guard_msgs in
structure WithFloat where
  x : Float
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip

/--
error: cannot derive JsonRoundTrip for WithNestedOption: field `x` of type Option
  (Option Nat) has no JsonRoundTrip instance (an `Option` needs JsonNotNull for its element type)
-/
#guard_msgs in
structure WithNestedOption where
  x : Option (Option Nat)
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip

/--
error: cannot derive JsonRoundTrip for WithArgs: constructor WithArgs.point has arguments; only structures and enums are supported
-/
#guard_msgs in
inductive WithArgs where
  | point (x : Nat)
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip

/--
error: cannot derive JsonRoundTrip for Tree: it has parameters or is recursive; only structures and enums without parameters are supported
-/
#guard_msgs in
inductive Tree where
  | leaf
  | node (l r : Tree)
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip

/--
error: deriving JsonRoundTrip for Unordered needs a derived Lean.ToJson instance; derive Lean.ToJson before it
-/
#guard_msgs in
structure Unordered where
  x : Nat
  deriving JsonRoundTrip, Lean.ToJson, Lean.FromJson

instance : ToString Priority := ⟨fun p => reprStr p⟩
instance : ToString Shipment := ⟨fun p => reprStr p⟩
instance : ToString Tracked := ⟨fun p => reprStr p⟩
instance : ToString NoFields := ⟨fun p => reprStr p⟩

-- The containers' laws compose with the derived ones.
example : JsonRoundTrip (Option (List (Array Tracked))) := inferInstance
-- With the derived law, `Codec.json` is lawful given only the trusted JSON text layer.
example (text : ∀ s : Shipment, Payload.toJson (Payload.ofJson (Lean.toJson s)) = .ok (Lean.toJson s)) :
    (Codec.json Shipment).Lawful := Codec.json_lawful text

def shipment : Shipment :=
  { orderId := "o-1", «type» := "parcel", priority := .high,
    parcels := #[{ sku := "a", qty := 2 }, { sku := "b\"\n", qty := 0 }], tags := ["fragile", "Grüße"],
    note := some "leave at door", express := none, weight := -3 }

def shipmentBare : Shipment :=
  { shipment with parcels := #[], tags := [], note := none, express := some .low, weight := 2^70 }

def derivedRoundTripTests : IO Bool := do
  let results := [
    ← codecRoundTrip "derived enum" [Priority.low, .normal, .high],
    ← codecRoundTrip "derived structure" [shipment, shipmentBare],
    ← codecRoundTrip "derived structure that extends another" [({ shipment with carrier := "post" } : Tracked)],
    ← codecRoundTrip "derived structure without fields" [NoFields.mk]]
  let mut ok := results.all id
  -- Same JSON as Lean's derived instances: an object per structure, a string per enum value.
  let text := (Lean.toJson ({ sku := "a", qty := 2 } : Parcel)).compress
  let cases := [
    ("a structure is a JSON object", text == "{\"qty\":2,\"sku\":\"a\"}"),
    ("an enum value is a string", (Lean.toJson Priority.normal).compress == "\"normal\""),
    ("a CLI-style object decodes", (Codec.json Parcel).decode (Payload.ofJson
      (Lean.Json.parse "{\"sku\": \"x\", \"qty\": 5}" |>.toOption.get!)) matches .ok { sku := "x", qty := 5 }),
    ("an unknown enum value is an error", (Lean.fromJson? (Lean.Json.str "urgent") : Except String Priority) matches .error _)]
  for (name, good) in cases do
    if good then IO.println s!"ok   derived round trip: {name}"
    else IO.println s!"FAIL derived round trip: {name}"; ok := false
  return ok

/-! ## Default payload converters

`Tests/payloads/*.binpb` are payloads that the Python SDK's default converter
wrote (`Tests/python/payloads.py`, temporalio 1.38.0), one per encoding. -/

structure PyRecord where
  name : String
  n : Nat
  deriving Lean.ToJson, Lean.FromJson, BEq

open temporal.api.common.v1 (WorkflowExecution) in
def payloadConverterTests : IO Bool := do
  let load (name : String) : IO Payload := do
    let bytes ← IO.FS.readBinFile s!"Tests/payloads/{name}.binpb"
    IO.ofExcept ((Protobuf.decode bytes : Except _ Payload).mapError (s!"{repr ·}"))
  let metaOf (p : Payload) : List (String × String) :=
    (p.metadata.toList.map fun (k, v) => (k, (String.fromUTF8? v).getD "?")).toArray.qsort
      (·.1 < ·.1) |>.toList
  let isExec (r : Except String WorkflowExecution) : Bool :=
    match r with | .ok e => e.workflow_id == "wf-1" && e.run_id == "run-1" | .error _ => false
  let exec : WorkflowExecution := { workflow_id := "wf-1", run_id := "run-1" }
  let pNull ← load "binary-null"
  let pPlain ← load "binary-plain"
  let pJson ← load "json-plain"
  let pBin ← load "binary-protobuf"
  let pPj ← load "json-protobuf"
  let converted ← Payload.protobufJsonToBinary pPj
  let mine := (Codec.protobuf WorkflowExecution).encode exec
  let mineJson ← Payload.protobufBinaryToJson mine
  let passed ← Payload.protobufJsonToBinary pJson
  let passed' ← Payload.protobufBinaryToJson pJson
  let roundTrip {α : Type} [BEq α] (c : Codec α) (xs : List α) : Bool :=
    xs.all fun x => match c.decode (c.encode x) with | .ok y => y == x | .error _ => false
  let checks : List (String × Bool) := [
    ("binary/null decodes as unit", Codec.null.decode pNull matches .ok ()),
    ("binary/null decodes as none", (Codec.json (Option Nat)).decode pNull matches .ok none),
    ("binary/null is rejected for other payloads", Codec.null.decode pJson matches .error _),
    ("binary/plain decodes as bytes", match Codec.bytes.decode pPlain with
      | .ok b => b.toList == [0, 1, 254, 255] | .error _ => false),
    ("binary/plain is rejected as JSON", (Codec.json String).decode pPlain matches .error _),
    ("json/plain decodes", match (Codec.json PyRecord).decode pJson with
      | .ok r => r == { name := "Ada", n := 3 } | .error _ => false),
    ("binary/protobuf decodes", isExec ((Codec.protobuf WorkflowExecution).decode pBin)),
    ("binary/protobuf is written as Python writes it",
      metaOf mine == metaOf pBin && mine.data == pBin.data),
    ("json/protobuf is rejected without conversion",
      (Codec.protobuf WorkflowExecution).decode pPj matches .error _),
    ("json/protobuf converts to binary/protobuf and decodes", match converted with
      | .ok p => isExec ((Codec.protobuf WorkflowExecution).decode p) && metaOf p == metaOf pBin
      | .error _ => false),
    ("binary/protobuf converts to json/protobuf as Python writes it", match mineJson with
      | .ok p => metaOf p == metaOf pPj && p.data == pPj.data
      | .error _ => false),
    ("other payloads pass the conversions unchanged", match passed, passed' with
      | .ok a, .ok b => a.data == pJson.data && b.data == pJson.data && metaOf a == metaOf pJson
      | _, _ => false),
    ("null round trip", roundTrip Codec.null [()]),
    ("bytes round trip", roundTrip Codec.bytes [ByteArray.empty, ⟨#[0, 255, 7]⟩]),
    ("protobuf round trip", (([exec, {}, { workflow_id := "Grüße 🌍" }] : List WorkflowExecution).all
      fun x => match (Codec.protobuf WorkflowExecution).decode ((Codec.protobuf WorkflowExecution).encode x) with
        | .ok y => y.workflow_id == x.workflow_id && y.run_id == x.run_id | .error _ => false))]
  let mut ok := true
  for (name, good) in checks do
    if good then IO.println s!"ok   payloads: {name}"
    else IO.println s!"FAIL payloads: {name}"; ok := false
  match converted with
  | .error e => IO.println s!"     json/protobuf conversion: {e}"
  | .ok _ => pure ()
  return ok

/-! ## Failures from another SDK

`Tests/histories/cross-sdk.binpb` is the history of the `cross-sdk` example
workflow calling two Python activities (`Tests/python/failures.py`,
temporalio 1.38.0) that fail. -/

/-- The failures of the failed activities in a history, in order. -/
def failedActivities (history : ByteArray) : Except String (List Failure) := do
  let h ← (Protobuf.decode history : Except _ temporal.api.history.v1.History).mapError (s!"{repr ·}")
  return h.events.toList.filterMap fun e => match e.attributes with
    | some (.activity_task_failed_event_attributes a) => a.failure.map Failure.ofProto
    | _ => none

/-- What a test compares of a failure. -/
def describe (f : Failure) : String :=
  let info := match f.info with
    | .application t n d => s!"application({t},{n},{d.size} details)"
    | .activity t _ _ => s!"activity({t})"
    | .other => "other"
    | _ => "?"
  s!"{f.msg}|{info}|source={f.source}|trace={!f.stackTrace.isEmpty}|cause={f.cause.isSome}"

/-- Python's failures, decoded, and again after a trip through the wire
format: what Lean sends back is what it received. -/
def pythonFailures : IO (Except String (List (List String))) := do
  let bytes ← IO.FS.readBinFile "Tests/histories/cross-sdk.binpb"
  return do
    let fs ← failedActivities bytes
    let again ← fs.mapM fun f => do
      let wire ← (Protobuf.encode f.toProto).mapError (s!"{repr ·}")
      let back ← (Protobuf.decode wire : Except _ temporal.api.failure.v1.Failure).mapError (s!"{repr ·}")
      return Failure.ofProto back
    let details := fs.flatMap fun f => match f.info with
      | .application _ _ d => d.toList.map fun p => (p.toJson.map (·.compress)).toOption.getD "?"
      | _ => []
    return [fs.map describe, again.map describe, details]

/-! ## Client -/

open temporal.api in
/-- How `result` reads a close event, as a string. -/
def closed (attrs : history.v1.HistoryEvent.attributes_Type) : String :=
  match Closed.ofEvent { attributes := some attrs } with
  | some (.done (.ok p)) => s!"ok:{(p.toJson.map (·.compress)).toOption.getD "?"}"
  | some (.done (.error f)) =>
    let kind := match f.info with
      | .application t .. => s!"application {t}" | .timeout _ => "timeout" | .canceled d => s!"canceled {d.size}"
      | .terminated => "terminated" | _ => "?"
    s!"error:{kind}:{f.msg}"
  | some (.next r) => s!"next:{r}"
  | none => "none"

/-- How the client reads a query call (`WorkflowHandle.queryOutcome`). -/
def queryText (r : Except RpcError temporal.api.workflowservice.v1.QueryWorkflowResponse) : String :=
  match WorkflowHandle.queryOutcome "items" r with
  | .ok (.ok p) => s!"ok:{text p}"
  | .ok (.error f) => f.text
  | .error e => s!"rpc:{e}"

/-- How the client reads an update's outcome (`updateOutcome`). -/
def updateText (o : temporal.api.update.v1.Outcome) : String :=
  match updateOutcome o with
  | some (.ok p) => s!"ok:{text p}"
  | some (.error f) => s!"error:{f.text}"
  | none => "pending"

/-- Versioning behavior of each workflow type in `ws` that `d` leaves
without one, and what a completion reports under the worker's options. -/
def versioningCases : List (List String) :=
  let wf (name : String) (v : VersioningBehavior) : Workflow := { name, run := fun _ => .pure Payload.null, versioning := v }
  let ws := #[wf "a" .pinned, wf "b" .unspecified, wf "c" .autoUpgrade]
  let d : DeploymentOptions := { deploymentName := "dep", buildId := "v1" }
  let ok : WorkflowActivationCompletion := { run_id := "r", status := some (.successful {}) }
  let failed : WorkflowActivationCompletion := { run_id := "r", status := some (.failed {}) }
  let reported (c : WorkflowActivationCompletion) : String := match c.status with
    | some (.successful s) => match s.versioning_behavior with
      | .VERSIONING_BEHAVIOR_PINNED => "pinned"
      | .VERSIONING_BEHAVIOR_AUTO_UPGRADE => "autoUpgrade"
      | _ => "unspecified"
    | some (.failed _) => "failed"
    | none => "none"
  let on : WorkerOptions := { taskQueue := "q", deployment := some d }
  let off : WorkerOptions := { taskQueue := "q" }
  [d.unversioned ws, { d with defaultBehavior := .autoUpgrade }.unversioned ws,
   [reported (withVersioning on .pinned ok), reported (withVersioning on .autoUpgrade ok),
    reported (withVersioning off .pinned ok), reported (withVersioning on .pinned failed)],
   [(startedType (activation #[start "greeting" #[]])).getD "-", (startedType (activation #[cancelWf])).getD "-"]]

/-! ## Payload codecs -/

/-- A test codec: wraps each payload, with its bytes reversed. -/
def reversing : PayloadCodec :=
  .wrapping "reversing" "binary/reversed" (fun b => pure ⟨b.data.reverse⟩) (fun b => pure ⟨b.data.reverse⟩)

/-- A test codec that records the order of the chain: encode appends `tag`
to the `chain` metadata, decode checks and removes it. -/
def marking (tag : String) : PayloadCodec where
  name := tag
  encode ps := return ps.map fun p =>
    let old := (p.metadata.get? "chain" >>= String.fromUTF8?).getD ""
    { p with metadata := p.metadata.insert "chain" s!"{old}{tag}".toUTF8 }
  decode ps := ps.mapM fun p => do
    let old := (p.metadata.get? "chain" >>= String.fromUTF8?).getD ""
    unless old.endsWith tag do throw (IO.userError s!"{tag}: chain {old} does not end with it")
    let rest := (old.dropEnd tag.length).toString
    return { p with metadata := if rest.isEmpty then p.metadata.erase "chain" else p.metadata.insert "chain" rest.toUTF8 }

open Protobuf.Reflection (messageDescriptor) in
open temporal.api.common.v1 (WorkflowExecution) in
def payloadCodecTests : IO Bool := do
  let wrapped (p : Payload) := p.hasEncoding "binary/reversed".toUTF8
  let encodeAct (codecs : List PayloadCodec) (a : WorkflowActivation) : IO ByteArray := do
    PayloadCodec.encodeMessage codecs (messageDescriptor WorkflowActivation) (← IO.ofExcept
      ((Protobuf.encode a).mapError (s!"{repr ·}")))
  let decodeAct (codecs : List PayloadCodec) (b : ByteArray) : IO WorkflowActivation := do
    let b ← PayloadCodec.decodeMessage codecs (messageDescriptor WorkflowActivation) b
    IO.ofExcept ((Protobuf.decodeThe WorkflowActivation b).mapError (s!"{repr ·}"))
  let initOf (a : WorkflowActivation) : Option coresdk.workflow_activation.InitializeWorkflow :=
    a.jobs.findSome? fun j => match j.variant with | some (.initialize_workflow i) => some i | _ => none
  let plain := Payload.ofString "Lean"
  let secret := Payload.ofString "secret"
  -- An activation with payloads everywhere: arguments, memo, a failure's
  -- details and encoded attributes, a search attribute and a header.
  let failure := (Failure.application "earlier run failed" (details := #[secret])).toProto
  let failure := { failure with encoded_attributes := some secret }
  let init : coresdk.workflow_activation.InitializeWorkflow :=
    { workflow_type := "greeting", workflow_id := "wf-1", arguments := #[plain, secret]
      memo := some (Fields.toMemo [("note", secret)])
      search_attributes := some (SearchAttributes.toProto [("Tag", .keyword "visible")])
      headers := (∅ : Std.HashMap String Payload).insert "trace" plain
      continued_failure := some failure }
  let act := activation #[job (.initialize_workflow init), resolved 1 secret]
  -- What the server would hold: every payload encoded by the sender's chain.
  let enc ← encodeAct [reversing] act
  let encAct ← IO.ofExcept ((Protobuf.decodeThe WorkflowActivation enc).mapError (s!"{repr ·}"))
  let some encInit := initOf encAct | throw (IO.userError "no initialize job")
  let dec ← decodeAct [reversing] enc
  let some decInit := initOf dec | throw (IO.userError "no initialize job")
  let decResolved := dec.jobs.findSome? fun j => match j.variant with
    | some (.resolve_activity r) => r.result >>= (·.status) >>= fun
        | .completed c => c.result
        | _ => none
    | _ => none
  -- The chain's order: encode a then b, decode b then a.
  let chained ← PayloadCodec.encodeChain [marking "a", marking "b"] #[plain]
  let unchained ← PayloadCodec.decodeChain [marking "a", marking "b"] chained
  let wrongOrder ← (PayloadCodec.decodeChain [marking "b", marking "a"] chained).toBaseIO
  let dropping : PayloadCodec := { name := "dropping", encode := fun _ => pure #[], decode := pure }
  let dropped ← (PayloadCodec.encodeChain [dropping] #[plain]).toBaseIO
  -- json/protobuf from Python, in an activation for a worker without codecs.
  let pyProto ← IO.ofExcept ((Protobuf.decode (← IO.FS.readBinFile "Tests/payloads/json-protobuf.binpb") :
    Except _ Payload).mapError (s!"{repr ·}"))
  let pyAct := activation #[start "greeting" #[pyProto, plain]]
  let pyBytes ← IO.ofExcept ((Protobuf.encode pyAct).mapError (s!"{repr ·}"))
  let pyDec ← decodeAct [] pyBytes
  let plainBytes ← IO.ofExcept ((Protobuf.encode (activation #[start "greeting" #[plain]])).mapError (s!"{repr ·}"))
  -- The worker's path: an encoded activation in, an encoded completion out.
  let startEnc ← encodeAct [reversing] (activation #[start "greeting" #[plain]])
  let (startAct, err) ← decodeActivation [reversing] startEnc
  let completion := (Machine.activate env none startAct).2
  let (_, out, _) ← encodeCompletion [reversing] startAct completion
  let sentC ← IO.ofExcept ((Protobuf.decodeThe WorkflowActivationCompletion out).mapError (s!"{repr ·}"))
  let scheduled (c : WorkflowActivationCompletion) : Array Payload := match c.status with
    | some (.successful s) => s.commands.flatMap fun cmd => match cmd.variant with
      | some (.schedule_activity a) => a.arguments
      | _ => #[]
    | _ => #[]
  let (rawAct, _) ← decodeActivation [] startEnc
  let failedC := (Machine.activate env none rawAct).2
  let checks : List (String × Bool) := [
    ("arguments are encoded", encInit.arguments.all wrapped && encInit.arguments.size == 2),
    ("memo is encoded", ((encInit.memo.map (·.fields.toList)).getD []).all (wrapped ·.2)),
    ("failure details and encoded attributes are encoded",
      match encInit.continued_failure with
      | some f => (f.encoded_attributes.map wrapped).getD false &&
          match f.failure_info with
          | some (.application_failure_info i) => ((i.details.map (·.payloads)).getD #[]).all wrapped
          | _ => false
      | none => false),
    ("search attributes are not encoded",
      ((encInit.search_attributes.map (·.indexed_fields.toList)).getD []).all (!wrapped ·.2)),
    ("headers are not encoded", encInit.headers.toList.all (!wrapped ·.2)),
    ("decoding restores every payload",
      decInit.arguments.map text == #["\"Lean\"", "\"secret\""] &&
      ((decInit.memo.map (·.fields.toList)).getD []).all (text ·.2 == "\"secret\"") &&
      (decInit.continued_failure.map (·.encoded_attributes.map text)).join == some "\"secret\"" &&
      decResolved.map text == some "\"secret\""),
    ("the chain encodes in list order", chained.map (·.metadata.get? "chain" >>= String.fromUTF8?) == #[some "ab"]),
    ("the chain decodes in reverse order", unchained.map (·.metadata.contains "chain") == #[false]),
    ("decoding in the wrong order fails", wrongOrder matches .error _),
    ("a codec must keep the number of payloads", dropped matches .error _),
    ("json/protobuf arrives as binary/protobuf", match initOf pyDec with
      | some i => match i.arguments[0]? with
        | some p => p.hasEncoding Payload.binaryProtobuf &&
            ((Codec.protobuf WorkflowExecution).decode p matches .ok _)
        | none => false
      | none => false),
    ("json/protobuf conversion leaves other payloads alone",
      ((initOf pyDec).map (·.arguments[1]?.map text)).join == some "\"Lean\""),
    ("without codecs or json/protobuf, a message is left as it is",
      (← PayloadCodec.decodeMessage [] (messageDescriptor WorkflowActivation) plainBytes).data == plainBytes.data),
    ("the worker decodes the activation and encodes the completion",
      err.isNone && (scheduled completion).map text == #["\"Lean\""] &&
      (scheduled sentC).all wrapped && (scheduled sentC).size == 1),
    ("without the codec, the workflow cannot read its input",
      summary failedC == ["fail:DecodeError: cannot decode input of workflow greeting: \
        unsupported payload encoding binary/reversed (expected json/plain or binary/null) [non-retryable]"])]
  let mut ok := true
  for (name, good) in checks do
    if good then IO.println s!"ok   codecs: {name}"
    else
      ok := false
      IO.println s!"FAIL codecs: {name}"
  unless ok do IO.println s!"       (without the codec: {summary failedC})"
  return ok

def main : IO UInt32 := do
  let pyFailures ← pythonFailures
  let uuidA ← Client.uuid
  let uuidB ← Client.uuid
  let results ← [
    expect "deployment versioning: types without a behavior, and what a completion reports"
      (.ok versioningCases)
      [["b"], [],
       ["pinned", "autoUpgrade", "unspecified", "failed"],
       ["greeting", "-"]],
    expect "happy path"
      (run [activation #[start "greeting" #[Payload.ofString "Lean"]],
            activation #[resolved 1 (Payload.ofString "Hello, Lean!")],
            activation #[job (.fire_timer { seq := 2 })]])
      [["activity#1:compose_greeting:Lean"], ["timer#2:1s"], ["complete:Hello, Lean!"]],
    expect "missing input fails the typed workflow"
      (run [activation #[start "greeting" #[]]])
      [["fail:DecodeError: cannot decode input of workflow greeting: String expected [non-retryable]"]],
    expect "input of the wrong type fails the typed workflow"
      (run [activation #[start "greeting" #[Payload.ofValue (5 : Nat)]]])
      [["fail:DecodeError: cannot decode input of workflow greeting: String expected [non-retryable]"]],
    expect "result of the wrong type fails the typed workflow"
      (run [activation #[start "greeting" #[Payload.ofString "Lean"]],
            activation #[resolved 1 (Payload.ofValue (5 : Nat))]])
      [["activity#1:compose_greeting:Lean"],
       ["fail:DecodeError: cannot decode result of activity compose_greeting: String expected"]],
    expect "raw API: happy path"
      (run [activation #[start "greeting-raw" #[Payload.ofString "Lean"]],
            activation #[resolved 1 (Payload.ofString "Hello, Lean!")],
            activation #[job (.fire_timer { seq := 2 })]])
      [["activity#1:compose_greeting:Lean"], ["timer#2:1s"], ["complete:Hello, Lean!"]],
    expect "raw API: default input"
      (run [activation #[start "greeting-raw" #[]]])
      [["activity#1:compose_greeting:World"]],
    expect "activity failure fails the workflow"
      (run [activation #[start "greeting" #[Payload.ofString "World"]], activation #[failedAct 1 "boom"]])
      [["activity#1:compose_greeting:World"], ["fail:Activity task failed: boom"]],
    expect "unknown workflow type fails the activation"
      (run [activation #[start "nope" #[]]])
      [["FAILED:unknown workflow type nope"]],
    expect "out-of-order timer fails the activation"
      (run [activation #[start "greeting" #[Payload.ofString "World"]],
            activation #[job (.fire_timer { seq := 7 })]])
      [["activity#1:compose_greeting:World"],
       ["FAILED:timer 7 resolved, but the run has no such pending operation"]],
    expect "eviction drops the run"
      (run [activation #[start "greeting" #[Payload.ofString "World"]],
            activation #[job (.remove_from_cache {})]])
      [["activity#1:compose_greeting:World"], []],
    expect "all: starts every activity at once and waits for all, in input order"
      (run [activation #[start "fanout" #[]],
            activation #[resolved 2 (Payload.ofValue "B")],
            activation #[resolved 3 (Payload.ofValue "C"), resolved 1 (Payload.ofValue "A")]])
      [["activity#1:compose_greeting:a", "activity#2:compose_greeting:b",
        "activity#3:compose_greeting:c"], [], ["complete:A|B|C"]],
    expect "all: one failure fails the workflow once all have resolved"
      (run [activation #[start "fanout" #[]],
            activation #[failedAct 2 "boom"],
            activation #[resolved 1 (Payload.ofValue "A"), resolved 3 (Payload.ofValue "C")]])
      [["activity#1:compose_greeting:a", "activity#2:compose_greeting:b",
        "activity#3:compose_greeting:c"], [], ["fail:Activity task failed: boom"]],
    expect "race: the activity wins"
      (run [activation #[start "deadline" #[]],
            activation #[resolved 1 (Payload.ofValue "X")]])
      [["activity#1:compose_greeting:x", "timer#2:5s"], ["complete:0:X"]],
    expect "race: the timer wins"
      (run [activation #[start "deadline" #[]],
            activation #[job (.fire_timer { seq := 2 })]])
      [["activity#1:compose_greeting:x", "timer#2:5s"], ["complete:1:timeout"]],
    expect "race: both in one activation, the first in history order wins"
      (run [activation #[start "deadline" #[]],
            activation #[job (.fire_timer { seq := 2 }), resolved 1 (Payload.ofValue "X")]])
      [["activity#1:compose_greeting:x", "timer#2:5s"], ["complete:1:timeout"]],
    expect "await of an operation the run never started fails the workflow"
      (run [activation #[start "bogus-await" #[]]])
      [["fail:await of operation 99, which this run did not start"]],
    expect "a resolution twice fails the activation"
      (run [activation #[start "fanout" #[]],
            activation #[resolved 2 (Payload.ofValue "B")],
            activation #[resolved 2 (Payload.ofValue "B")]])
      [["activity#1:compose_greeting:a", "activity#2:compose_greeting:b",
        "activity#3:compose_greeting:c"], [],
       ["FAILED:activity 2 resolved, but the run has no such pending operation"]],
    expect "replay after eviction with parallel activities"
      (run [activation #[start "fanout" #[]],
            activation #[resolved 2 (Payload.ofValue "B")],
            activation #[job (.remove_from_cache {})],
            activation #[start "fanout" #[]],
            activation #[resolved 2 (Payload.ofValue "B")],
            activation #[resolved 3 (Payload.ofValue "C"), resolved 1 (Payload.ofValue "A")]])
      [["activity#1:compose_greeting:a", "activity#2:compose_greeting:b",
        "activity#3:compose_greeting:c"], [], [],
       ["activity#1:compose_greeting:a", "activity#2:compose_greeting:b",
        "activity#3:compose_greeting:c"], [], ["complete:A|B|C"]],
    expect "children run in parallel and resolve in two steps"
      (run [activation #[start "greet-two" #[]],
            activation #[childStarted 1, childStarted 2],
            activation #[childDone 2 (Payload.ofValue "Hello, B!")],
            activation #[childDone 1 (Payload.ofValue "Hello, A!")]])
      [["child#1:greeting:child-a:A", "child#2:greeting:child-b:B"], [], [],
       ["complete:Hello, A!|Hello, B!"]],
    expect "a child that cannot start resolves with an error"
      (run [activation #[start "greet-two" #[]],
            activation #[childStartFailed 1, childStarted 2],
            activation #[childDone 2 (Payload.ofValue "Hello, B!")]])
      [["child#1:greeting:child-a:A", "child#2:greeting:child-b:B"], [],
       ["fail:child workflow greeting (child-a) could not start: workflow id already in use"]],
    expect "a child's failure carries its cause"
      (run [activation #[start "one-child" #[]],
            activation #[childStarted 1],
            activation #[childFailed 1 "Child Workflow execution failed" "boom"]])
      [[s!"child#1:greeting:{Random.uuid4 (Random.Gen.ofSeed 0).next.1
          (Random.Gen.ofSeed 0).next.2.next.1}:C"], [],
       ["fail:Child Workflow execution failed: boom"]],
    expect "a started child stays pending until its result arrives"
      (run [activation #[start "child-deadline" #[]],
            activation #[childStarted 1],
            activation #[job (.fire_timer { seq := 2 })]])
      [["child#1:greeting:child-d:D", "timer#2:5s"], [], ["complete:timer"]],
    expect "a child result before its start resolution fails the activation"
      (run [activation #[start "child-deadline" #[]],
            activation #[childDone 7 (Payload.ofValue "x")]])
      [["child#1:greeting:child-d:D", "timer#2:5s"],
       ["FAILED:child workflow 7 resolved, but the run has no such pending operation"]],
    expect "the default child id is the same on replay"
      (run [activation #[start "one-child" #[]], activation #[job (.remove_from_cache {})],
            activation #[start "one-child" #[]]])
      ((run [activation #[start "one-child" #[]]]).toOption.map (fun r => r ++ [[]] ++ r) |>.getD []),
    codecRoundTrip "String" ["", "Lean", "Grüße, 世界 🌍", "quote \" backslash \\ newline \n tab \t", "\u0000"],
    codecRoundTrip "Bool" [true, false],
    codecRoundTrip "Nat" [0, 1, 42, 2^53 + 1, 2^64, 2^100],
    codecRoundTrip "Int" [0, -1, 42, -(2^63), 2^100, -(2^100)],
    jsonDefaultsTests,
    nestedJsonDefaultsTests,
    optKeysTests,
    derivedRoundTripTests,
    payloadConverterTests,
    payloadCodecTests,
    expect "signals change the state; an approved update lets the program go on"
      (run [activation #[start "order" #[]],
            activation #[signal "add" "A", query "q1" "items"],
            activation #[signal "add" "B", update "u1" "approve"],
            activation #[resolved 1 (Payload.ofString "Hello, A!"), resolved 2 (Payload.ofString "Hello, B!")]])
      [[], ["query:q1:[\"A\"]"],
       ["update:u1:accepted", "update:u1:completed:2", "activity#1:compose_greeting:A",
        "activity#2:compose_greeting:B"],
       ["complete:Hello, A! Hello, B!"]],
    expect "the validator rejects an update and the state stays as it was"
      (run [activation #[start "order" #[]],
            activation #[update "u1" "approve", query "q1" "items"]])
      [[], ["update:u1:rejected:no items", "query:q1:[]"]],
    expect "on replay the validator does not run"
      (run [activation #[start "order" #[]],
            activation #[update "u1" "approve" (validate := false)]])
      [[], ["update:u1:accepted", "update:u1:completed:0", "complete:"]],
    expect "messages delivered with the start are handled before the program starts"
      (run [activation #[start "order" #[], signal "add" "A", update "u1" "approve"]])
      [["update:u1:accepted", "update:u1:completed:1", "activity#1:compose_greeting:A"]],
    expect "queries are answered after the activation's other jobs"
      (run [activation #[start "order" #[]],
            activation #[query "q1" "items", signal "add" "A", query "q2" "items"]])
      [[], ["query:q1:[\"A\"]", "query:q2:[\"A\"]"]],
    expect "unknown signals are dropped, unknown queries and updates refused"
      (run [activation #[start "order" #[]],
            activation #[signal "nope" "x", query "q1" "nope", update "u1" "nope", query "q2" "items"]])
      [[], ["update:u1:rejected:unknown update nope", "query:q1:error:unknown query nope", "query:q2:[]"]],
    expect "a signal whose input does not decode is dropped"
      (run [activation #[start "order" #[]],
            activation #[job (.signal_workflow { signal_name := "add", input := #[Payload.ofValue (5 : Nat)] }),
                         query "q1" "items"]])
      [[], ["query:q1:[]"]],
    expect "an update after the run has finished is rejected"
      (run [activation #[start "order" #[], signal "add" "A", update "u1" "approve"],
            activation #[resolved 1 (Payload.ofString "Hello, A!")],
            activation #[update "u2" "approve"]])
      [["update:u1:accepted", "update:u1:completed:1", "activity#1:compose_greeting:A"],
       ["complete:Hello, A!"], ["update:u2:rejected:the workflow has finished"]],
    expect "a workflow without handlers refuses queries"
      (run [activation #[start "greeting" #[Payload.ofString "Lean"], query "q1" "items"]])
      [["activity#1:compose_greeting:Lean", "query:q1:error:unknown query items"]],
    expect "an activity's typed error reaches the workflow with type, retryability and details"
      (run [activation #[start "classify" #[]],
            activation #[failedAct 1 "bad input" "ValueError" true #[Payload.ofString "x", Payload.null]]])
      [["activity#1:compose_greeting:x"], ["complete:ValueError|true|bad input|2"]],
    expect "a failure without an application error is passed on whole"
      (run [activation #[start "classify" #[]],
            activation #[job (.resolve_activity { seq := 1, result := some { status := some (.failed {
              failure := some (Failure.toProto
                { msg := "Activity task timed out"
                  source := ""
                  info := .activity "compose_greeting" "1" .RETRY_STATE_TIMEOUT
                  cause := some { msg := "activity StartToClose timeout", info := .timeout .TIMEOUT_TYPE_START_TO_CLOSE } }) }) } })]])
      [["activity#1:compose_greeting:x"], ["fail:Activity task timed out: activity StartToClose timeout"]],
    expect "a workflow fails with a typed, non-retryable failure"
      (run [activation #[start "out-of-stock" #[]]])
      [["fail:OutOfStock: no stock left [non-retryable]"]],
    expect "failures raised by the Python SDK decode with type, retryability, details and stack trace"
      pyFailures
      [["bad input: Lean|application(ValueError,true,1 details)|source=|trace=true|cause=false",
        "crashed on Lean|application(RuntimeError,false,0 details)|source=|trace=true|cause=false"],
       ["bad input: Lean|application(ValueError,true,1 details)|source=|trace=true|cause=false",
        "crashed on Lean|application(RuntimeError,false,0 details)|source=|trace=true|cause=false"],
       ["{\"field\":\"name\"}"]],
    expect "failures with encoded attributes (other SDKs' encode_common_attributes) are decoded"
      (.ok [[describe (Failure.ofProto
        { «message» := "Encoded failure", stack_trace := ""
          encoded_attributes := some (Payload.ofJson (Lean.Json.mkObj
            [("message", "secret message"), ("stack_trace", "at foo()")]))
          failure_info := some (.application_failure_info { «type» := "KeyError" }) })]])
      [["secret message|application(KeyError,false,0 details)|source=|trace=true|cause=false"]],
    expect "cancel while an activity runs: request its cancellation, clean up, close as Canceled"
      (run [activation #[start "cleanup" #[]], activation #[cancelWf], activation #[cancelledAct 1],
            activation #[resolved 2 (Payload.ofString "cleaned")]])
      [["activity#1:compose_greeting:work"], ["cancel_activity#1"], ["activity#2:compose_greeting:cleanup"],
       ["cancelled"]],
    expect "a cancel request that comes with the start is delivered at the first wait"
      (run [activation #[start "cleanup" #[], cancelWf], activation #[cancelledAct 1],
            activation #[resolved 2 (Payload.ofString "cleaned")]])
      [["activity#1:compose_greeting:work", "cancel_activity#1"], ["activity#2:compose_greeting:cleanup"],
       ["cancelled"]],
    expect "a cancelled timer resolves at once; a workflow may ignore the request and complete"
      (run [activation #[start "ignores-cancel" #[]], activation #[cancelWf]])
      [["timer#1:1s"], ["cancel_timer#1", "complete:done:true"]],
    expect "cancel while waiting for a condition closes the workflow as Canceled"
      (run [activation #[start "order" #[]], activation #[cancelWf]])
      [[], ["cancelled"]],
    expect "a child workflow is cancelled through Core"
      (run [activation #[start "await-child" #[]], activation #[childStarted 1], activation #[cancelWf],
            activation #[childCancelled 1]])
      [["child#1:greeting:child-e:E"], [], ["cancel_child#1"], ["cancelled"]],
    expect "Wf.first cancels the loser: the activity when the timer fires"
      (run [activation #[start "first-of" #[]], activation #[job (.fire_timer { seq := 2 })]])
      [["activity#1:compose_greeting:x", "timer#2:5s"], ["cancel_activity#1", "complete:1:timeout"]],
    expect "Wf.first cancels the loser: the timer when the activity returns"
      (run [activation #[start "first-of" #[]], activation #[resolved 1 (Payload.ofString "hi")]])
      [["activity#1:compose_greeting:x", "timer#2:5s"], ["cancel_timer#2", "complete:0:hi"]],
    expect "a local activity returns its result"
      (run [activation #[start "local-greet" #[]], activation #[localDone 1 (Payload.ofString "hi")]])
      [["local#1:compose_greeting:x:attempt1:id1:0"], ["complete:hi"]],
    expect "a local activity backoff becomes a timer, then a new attempt with the same id"
      (run [activation #[start "local-greet" #[]], activation #[localBackoff 1 2 5000],
            activation #[job (.fire_timer { seq := 2 })], activation #[localBackoff 3 3 7000],
            activation #[job (.fire_timer { seq := 4 })], activation #[localDone 5 (Payload.ofString "hi")]])
      [["local#1:compose_greeting:x:attempt1:id1:0"], ["timer#2:5s"],
       ["local#3:compose_greeting:x:attempt2:id1:100"], ["timer#4:7s"],
       ["local#5:compose_greeting:x:attempt3:id1:100"], ["complete:hi"]],
    expect "a later attempt's failure is the call's outcome"
      (run [activation #[start "local-greet" #[]], activation #[localBackoff 1 2 5000],
            activation #[job (.fire_timer { seq := 2 })],
            activation #[localFailed 3]])
      [["local#1:compose_greeting:x:attempt1:id1:0"], ["timer#2:5s"],
       ["local#3:compose_greeting:x:attempt2:id1:100"], ["fail:Oops: boom [non-retryable]"]],
    expect "cancelling a running local activity cancels its attempt through Core"
      (run [activation #[start "local-cancel" #[]], activation #[localCancelledAct 1]])
      [["local#1:compose_greeting:x:attempt1:id1:0", "cancel_local#1"], ["complete:canceled=true"]],
    expect "a local activity cancelled during its backoff ends at once, its timer cancelled"
      (run [activation #[start "local-greet" #[]], activation #[localBackoff 1 2 5000], activation #[cancelWf]])
      [["local#1:compose_greeting:x:attempt1:id1:0"], ["timer#2:5s"], ["cancel_timer#2", "cancelled"]],
    expect "a backoff while cancelling ends the call as cancelled, without a timer"
      (run [activation #[start "local-cancel" #[]], activation #[localBackoff 1 2 5000]])
      [["local#1:compose_greeting:x:attempt1:id1:0", "cancel_local#1"], ["complete:canceled=true"]],
    expect "cancelling twice requests once; the outcome is a cancellation"
      (run [activation #[start "cancel-twice" #[]], activation #[cancelledAct 1]])
      [["activity#1:compose_greeting:x", "cancel_activity#1"], ["complete:canceled=true"]],
    expect "without a cancel request, a cancellation fails the workflow"
      (run [activation #[start "self-cancel" #[]]])
      [["timer#1:5s", "cancel_timer#1", "fail:Timer canceled"]],
    expect "a cancelled sleep ends the workflow as Canceled"
      (run [activation #[start "greeting" #[Payload.ofString "Lean"]], activation #[resolved 1 (Payload.ofString "hi")],
            activation #[cancelWf]])
      [["activity#1:compose_greeting:Lean"], ["timer#2:1s"], ["cancel_timer#2", "cancelled"]],
    expect "a cancel request for a finished run changes nothing"
      (run [activation #[start "ignores-cancel" #[]], activation #[job (.fire_timer { seq := 1 })],
            activation #[cancelWf]])
      [["timer#1:1s"], ["complete:done:false"], []],
    expect "query calls: an answer, a failed query, a rejection, a server error"
      (.ok [[queryText (.ok { query_result := some { payloads := #[Payload.ofString "[]"] } }),
             queryText (.ok {}),
             queryText (.error { code := 3, msg := "unknown queryType nope" }),
             queryText (.ok { query_rejected := some { status := .WORKFLOW_EXECUTION_STATUS_FAILED } }),
             queryText (.error { code := 5, msg := "workflow not found" })]])
      [["ok:\"[]\"", "ok:", "QueryFailed: unknown queryType nope",
        "QueryRejected: query items rejected: workflow is Temporal.WorkflowStatus.failed",
        "rpc:NOT_FOUND: workflow not found"]],
    expect "update outcomes: a result, a rejection, none yet"
      (.ok [[updateText { value := some (.success { payloads := #[Payload.ofString "2"] }) },
             updateText { value := some (.failure (Failure.application "the order has no items").toProto) },
             updateText {}]])
      [["ok:\"2\"", "error:the order has no items", "pending"]],
    expect "close events: results, failures, and runs that lead to the next one"
      (.ok [[closed (.workflow_execution_completed_event_attributes { result := some { payloads := #[Payload.ofString "hi"] } }),
             closed (.workflow_execution_completed_event_attributes {}),
             closed (.workflow_execution_completed_event_attributes { new_execution_run_id := "cron-2" }),
             closed (.workflow_execution_failed_event_attributes
               { failure := some (Failure.application "boom" "Oops").toProto }),
             closed (.workflow_execution_failed_event_attributes
               { failure := some (Failure.application "boom" "Oops").toProto, new_execution_run_id := "retry-2" }),
             closed (.workflow_execution_timed_out_event_attributes {}),
             closed (.workflow_execution_canceled_event_attributes { details := some { payloads := #[Payload.null] } }),
             closed (.workflow_execution_terminated_event_attributes { reason := "by hand" }),
             closed (.workflow_execution_terminated_event_attributes {}),
             closed (.workflow_execution_continued_as_new_event_attributes { new_execution_run_id := "can-2" }),
             closed (.activity_task_failed_event_attributes {})]])
      [["ok:\"hi\"", "ok:null", "next:cron-2", "error:application Oops:boom", "next:retry-2",
        "error:timeout:Workflow timed out", "error:canceled 1:Workflow canceled",
        "error:terminated:by hand", "error:terminated:Workflow terminated", "next:can-2", "none"]],
    expect "start requests carry id, type, queue, input, timeouts, policies and retries"
      (.ok (let r := Client.startRequest "ns" "me" "greeting" #[Payload.ofString "Lean"]
              { id := "w1", taskQueue := "q", runTimeoutMs := some 1500, onConflict := .useExisting,
                allowDuplicate := false, retry := some { maximumAttempts := some 2 } } "req-1"
            [[r.namespace, r.workflow_id, (r.workflow_type.map (·.name)).getD "", (r.task_queue.map (·.name)).getD "",
              toString ((r.input.map (·.payloads.size)).getD 0),
              toString ((r.workflow_run_timeout.map (·.seconds.toInt)).getD 0),
              toString ((r.workflow_run_timeout.map (·.nanos.toInt)).getD 0),
              toString r.workflow_execution_timeout.isSome, r.identity, r.request_id,
              toString (r.workflow_id_conflict_policy == .WORKFLOW_ID_CONFLICT_POLICY_USE_EXISTING),
              toString (r.workflow_id_reuse_policy == .WORKFLOW_ID_REUSE_POLICY_ALLOW_DUPLICATE_FAILED_ONLY),
              toString ((r.retry_policy.map (·.maximum_attempts.toInt)).getD 0)]]))
      [["ns", "w1", "greeting", "q", "1", "1", "500000000", "false", "me", "req-1", "true", "true", "2"]],
    expect "request ids are version-4 UUIDs, different each time"
      (let hex := uuidA.toList.filter (· != '-')
       .ok [[toString uuidA.length, toString ((uuidA.splitOn "-").map String.length),
             toString (hex.all fun ch => ch.isDigit || ('a' ≤ ch && ch ≤ 'f')),
             toString (uuidA.toList[14]!), toString ("89ab".contains (uuidA.toList[19]!)),
             toString (uuidA != uuidB)]])
      [["36", "[8, 4, 4, 4, 12]", "true", "4", "true", "true"]],
    expect "SplitMix64 matches the reference sequence (seed 1234567)"
      (.ok [let (a, g) := (Random.Gen.ofSeed 1234567).next
            let (b, g) := g.next
            let (c, _) := g.next
            [toString a, toString b, toString c]])
      [["6457827717110365317", "3203168211198807973", "9817491932198370423"]],
    expect "uuid4 sets version and variant bits"
      (.ok [[Random.uuid4 0x0123456789ABCDEF 0xFEDCBA9876543210, Random.uuid4 0 0]])
      [["01234567-89ab-4def-bedc-ba9876543210", "00000000-0000-4000-8000-000000000000"]],
    expect "now, random and uuid4 come from timestamp and seed"
      (run (entropyRun 42 t0 t1))
      [["timer#1:1s"], [s!"complete:{entropyExpected 42 t0 t1}"]],
    expect "continue-as-new ends the run; an empty type means this run's type"
      (run [activation #[start "loop" #[Payload.ofString "1"]],
            activation #[job (.fire_timer { seq := 1 })]])
      [["timer#1:1s"], ["continue:loop:\"2\"::-:-:0"]],
    expect "the last run completes"
      (run [activation #[start "loop" #[Payload.ofString "2"]],
            activation #[job (.fire_timer { seq := 1 })]])
      [["timer#1:1s"], ["complete:done 2"]],
    expect "continue-as-new to another type, with options"
      (run [activation #[start "hop" #[]]])
      [["continue:tally:[\"x\"]:q2:60.0:5.5:3"]],
    -- Signal-with-start: Core delivers the start and the signal in one
    -- activation; the signal's handler runs before the program's first step.
    expect "a signal that comes with the start is seen before the first wait"
      (run [activation #[start "tally" #[Payload.ofValue ([] : List String)], signal "add" "A"]])
      [["continue:tally:[\"A\"]::-:-:0"]],
    expect "continue-as-new carries signalled state in the input"
      (run [activation #[start "tally" #[Payload.ofValue (["old"] : List String)]],
            activation #[signal "add" "A"]])
      [[], ["continue:tally:[\"old\",\"A\"]::-:-:0"]],
    -- A signal that arrives while the final command is on its way makes the
    -- server reject it (UnhandledCommand); Core evicts the run and replays
    -- the history, now with that signal: the new commands include it.
    expect "a signal that races continue-as-new is in the replayed run's input"
      (run [activation #[start "tally" #[Payload.ofValue ([] : List String)]],
            activation #[signal "add" "A"],
            activation #[job (.remove_from_cache {})],
            activation #[start "tally" #[Payload.ofValue ([] : List String)]],
            activation #[signal "add" "A", signal "add" "B"]])
      [[], ["continue:tally:[\"A\"]::-:-:0"], [], [], ["continue:tally:[\"A\",\"B\"]::-:-:0"]],
    expect "a new run takes the patch and writes its marker once"
      (run [activation #[start "patchy" #[]], activation #[job (.fire_timer { seq := 1 })]])
      [["patch:p1", "timer#1:2s"], ["complete:true,true"]],
    expect "replaying a run without the marker keeps the old path, also after replay ends"
      (run [{ activation #[start "patchy" #[]] with is_replaying := true },
            activation #[job (.fire_timer { seq := 1 })]])
      [["timer#1:1s"], ["complete:false,false"]],
    expect "replaying a run with the marker takes the patch"
      (run [{ activation #[start "patchy" #[], job (.notify_has_patch { patch_id := "p1" })] with
              is_replaying := true },
            { activation #[job (.fire_timer { seq := 1 })] with is_replaying := true }])
      [["patch:p1", "timer#1:2s"], ["complete:true,true"]],
    expect "a marker for another patch does not count"
      (run [{ activation #[start "patchy" #[], job (.notify_has_patch { patch_id := "p2" })] with
              is_replaying := true }])
      [["timer#1:1s"]],
    expect "a deprecated patch writes a deprecated marker in a new run"
      (run [activation #[start "patchy-deprecated" #[]]])
      [["patch:p1:deprecated", "timer#1:2s"]],
    expect "a deprecated patch replays histories with and without the marker"
      (run [{ activation #[start "patchy-deprecated" #[]] with is_replaying := true }])
      [["timer#1:2s"]],
    expect "search attributes and memo come from the start; upserts issue commands and show in Wf.info"
      (run [activation #[job (.initialize_workflow tagsInit)]])
      [["upsert:A=kw:new,B=int:2", "memo:m=\"x\"",
        "complete:A=kw:old,C=bool:true|o=\"lean\"|A=kw:new,B=int:2,C=bool:true|m=\"x\",o=\"lean\""]],
    expect "children, continue-as-new and activities carry memo, search attributes and headers"
      (let p := Payload.ofString
       let c : Ctx := { nextSeq := 1, gen := .ofSeed 0 }
       let child := match (childCmd env 1 "t" "id" #[] taggedChild).variant with
         | some (.start_child_workflow_execution s) =>
           s!"child:{fieldsText (Fields.ofMap s.memo)}|{saText ((s.search_attributes.map SearchAttributes.ofProto).getD [])}|{fieldsText (Fields.ofMap s.headers)}"
         | _ => "?"
       let can := fun (o : ContinueAsNewOptions) => match (continueAsNewCmd c { opts := o }).variant with
         | some (.continue_as_new_workflow_execution s) =>
           s!"can:{fieldsText (Fields.ofMap s.memo)}|{saText ((s.search_attributes.map SearchAttributes.ofProto).getD [])}|{fieldsText (Fields.ofMap s.headers)}"
         | _ => "?"
       let act := match (activityCmd env 1 "a" #[] { headers := [("h", p "v")] }).variant with
         | some (.schedule_activity s) => s!"activity:{fieldsText (Fields.ofMap s.headers)}"
         | _ => "?"
       .ok [[child], [can {}],
            [can taggedNext],
            [act]])
      [["child:o=\"l\"|A=kw:k|h=\"v\""], ["can:||"], ["can:o=\"l\"|A=int:1|h=\"v\""],
       ["activity:h=\"v\""]],
    expect "a failed update-with-start names the operation that caused it"
      (do
        let fail : temporal.api.errordetails.v1.MultiOperationExecutionFailure :=
          { statuses := #[{ code := 3, «message» := "task queue is not set" }, { code := 10, «message» := "aborted" }] }
        let any : google.protobuf.Any :=
          { type_url := "type.googleapis.com/temporal.api.errordetails.v1.MultiOperationExecutionFailure"
            value := ← (Protobuf.encode fail).mapError (s!"{repr ·}") }
        let st : google.rpc.Status := { code := 10, «message» := "multi-operation failed", details := #[any] }
        let e : RpcError := { code := 10, msg := "multi-operation failed", details := ← (Protobuf.encode st).mapError (s!"{repr ·}") }
        let plain : RpcError := { code := 5, msg := "not found" }
        return [[toString e.cause, toString plain.cause, toString e.operationStatuses.size]])
      [["INVALID_ARGUMENT: task queue is not set", "NOT_FOUND: not found", "2"]],
    expect "update-with-start sends a start and an update; .fail becomes use-existing"
      (let r := fun (o : StartOptions) => Client.updateWithStartRequest "ns" "me" "order" #[] o "req" "upd" "approve" Payload.null
       let text := fun (o : StartOptions) => match (r o).operations.toList.map (·.operation) with
         | [some (.start_workflow s), some (.update_workflow u)] =>
           s!"{s.workflow_id}:{s.workflow_id_conflict_policy == .WORKFLOW_ID_CONFLICT_POLICY_USE_EXISTING}:{u.workflow_execution.map (·.workflow_id)}:{(u.request >>= (·.«meta»)).map (·.update_id)}"
         | _ => "?"
       .ok [[text { id := "o-1", taskQueue := "q" }], [text { id := "o-1", taskQueue := "q", onConflict := .terminateExisting }]])
      [["o-1:true:(some o-1):(some upd)"],
       ["o-1:false:(some o-1):(some upd)"]],
    expect "connection options: the URL gets a scheme, https with TLS; the description shows no secrets"
      (let tls : TlsOptions := { serverRootCa := some "CA-PEM", clientCert := some "CERT-PEM", clientKey := some "KEY-PEM" }
       .ok [[({ target := "localhost:7233" } : ConnectionOptions).url,
             ({ target := "localhost:7233", tls := some {} } : ConnectionOptions).url,
             (("http://h:1" : String) : ConnectionOptions).url,
             ({ target := "http://h:1", tls := some {} } : ConnectionOptions).url,
             ({ target := "https://cloud:7233", tls := some {} } : ConnectionOptions).url],
            [toString ({ target := "ns.tmprl.cloud:7233", tls := some tls, apiKey := some "SECRET" } : ConnectionOptions)]])
      [["http://localhost:7233", "https://localhost:7233", "http://h:1", "https://h:1", "https://cloud:7233"],
       ["https://ns.tmprl.cloud:7233 (TLS: CA, client certificate) (API key)"]],
    expect "a search attribute value keeps its type through a payload"
      (.ok [[saText (SearchAttributes.ofProto (SearchAttributes.toProto
        [("t", .text "a b"), ("k", .keyword "k"), ("i", .int (-3)), ("d", .double 1.5), ("b", .bool false),
         ("dt", .datetime "2026-12-28T12:00:00Z"), ("l", .keywordList ["x", "y"])]))]])
      [["b=bool:false,d=double:1.500000,dt=dt:2026-12-28T12:00:00Z,i=int:-3,k=kw:k,l=kws:[x, y],t=text:a b"]],
    expect "workflow info comes from the start and from each activation"
      (run infoRun)
      [["timer#1:1s"],
       ["complete:wf-info|run-1|info-probe|q|ns|2|run-0|run-prev|last|-|1766400000000|-|60500|3|512|false|[]|\
         9|51200000|true|[Temporal.ContinueAsNewReason.historySizeTooLarge, \
         Temporal.ContinueAsNewReason.tooManyUpdates]|run-1|2"]],
    expect "workflow info is the same on replay"
      (run (infoRun (replaying := true)))
      ((run infoRun).toOption.getD []),
    expect "same activations give the same values"
      (run (entropyRun 42 t0 t1))
      ((run (entropyRun 42 t0 t1)).toOption.getD []),
    expect "replay after eviction gives the same values"
      (run ([activation #[start "entropy" #[] 42] t0, activation #[job (.remove_from_cache {})] t1]
            ++ entropyRun 42 t0 t1))
      [["timer#1:1s"], [], ["timer#1:1s"], [s!"complete:{entropyExpected 42 t0 t1}"]],
    expect "another seed gives other values"
      (.ok [[toString (entropyExpected 42 t0 t1 != entropyExpected 43 t0 t1)]])
      [["true"]],
    expect "UpdateRandomSeed reseeds the generator"
      (run (entropyRun 42 t0 t1 #[reseed 7]))
      [["timer#1:1s"], [s!"complete:{entropyExpected 42 t0 t1 (some 7)}"]],
    HarnessTests.harnessTests
  ].mapM id
  let failed := results.filter (!·) |>.length
  IO.println s!"{results.length - failed}/{results.length} passed"
  return if failed == 0 then 0 else 1
