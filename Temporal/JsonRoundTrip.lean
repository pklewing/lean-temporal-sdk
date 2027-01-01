import Lean.Elab.Deriving.Basic
import Lean.Data.Json
import Std.Data.TreeMap.Raw.Lemmas

/-!
# JSON round-trip laws

`JsonRoundTrip α` states `fromJson? (toJson x) = .ok x`: the JSON-level law
behind `Codec.json` (`Codec.json_lawful`). This module proves it for

* `String`, `Bool`, `Nat` and `Int`;
* `List α` and `Array α` when it holds for `α`;
* `Option α` when it holds for `α` and `α` never encodes as `null`
  (`JsonNotNull`): otherwise `some x` with `toJson x = null` would decode as
  `none`, as `Option (Option α)` does;
* structures and enums that derive it next to Lean's `ToJson` and
  `FromJson`, without a proof written by hand:

```lean
inductive Priority where
  | low | normal | high
  deriving Lean.ToJson, Lean.FromJson, Temporal.JsonRoundTrip

structure Shipment where
  orderId : String
  items : List String
  priority : Priority
  note : Option String
  deriving Lean.ToJson, Lean.FromJson, Temporal.JsonRoundTrip
```

The payloads are those of Lean's derived instances (an object with a field
per structure field, a string per enum constructor), which is what the
`temporal` CLI and the other SDKs read and write: the law is proved about
those instances, not about a codec of its own.

`deriving Temporal.JsonRoundTrip` comes after `ToJson` and `FromJson`. It
also derives `JsonNotNull`, so the type can be used in an `Option`. It works
for a structure without parameters whose `ToJson` and `FromJson` are
derived and whose fields all have a `JsonRoundTrip` instance, and for an
inductive type whose constructors take no arguments (an enum). Not covered:
types with parameters, recursive types (Lean derives their instances as
`partial` functions, which proofs cannot unfold), constructors with
arguments, and `Float` (`NaN` does not round-trip).
-/

namespace Temporal

open Lean

/-- `FromJson` inverts `ToJson`: the JSON-level round-trip law behind
`Codec.json`. Derive it for structures and enums
(`deriving Temporal.JsonRoundTrip`, see the module doc). -/
class JsonRoundTrip (α : Type) [ToJson α] [FromJson α] : Prop where
  fromJson_toJson : ∀ x : α, fromJson? (toJson x) = .ok x

/-- `ToJson` never writes `null`: needed for the law of `Option α`, which
reads `null` as `none`. -/
class JsonNotNull (α : Type) [ToJson α] : Prop where
  toJson_ne_null : ∀ x : α, toJson x ≠ .null

instance : JsonRoundTrip String := ⟨fun _ => rfl⟩

instance : JsonRoundTrip Bool := ⟨fun b => by cases b <;> rfl⟩

instance : JsonRoundTrip Nat := ⟨fun n => by
  simp [toJson, fromJson?, Json.getNat?, JsonNumber.fromNat]; rfl⟩

instance : JsonRoundTrip Int := ⟨fun n => by
  simp [toJson, fromJson?, Json.getInt?, JsonNumber.fromInt]; rfl⟩

instance : JsonNotNull String := ⟨fun _ => nofun⟩
instance : JsonNotNull Bool := ⟨fun _ => nofun⟩
instance : JsonNotNull Nat := ⟨fun _ => nofun⟩
instance : JsonNotNull Int := ⟨fun _ => nofun⟩
instance {α : Type} [ToJson α] : JsonNotNull (List α) := ⟨fun _ => nofun⟩
instance {α : Type} [ToJson α] : JsonNotNull (Array α) := ⟨fun _ => nofun⟩

theorem JsonRoundTrip.mapM_map {α : Type} [ToJson α] [FromJson α] [JsonRoundTrip α] (l : List α) :
    (l.map toJson).mapM (fromJson? (α := α)) = .ok l := by
  induction l with
  | nil => rfl
  | cons a t ih =>
    simp only [List.map_cons, List.mapM_cons, JsonRoundTrip.fromJson_toJson, ih]
    rfl

instance {α : Type} [ToJson α] [FromJson α] [JsonRoundTrip α] : JsonRoundTrip (Array α) :=
  ⟨fun a => by
    show Array.fromJson? (Json.arr (a.map toJson)) = _
    simp only [Array.fromJson?, Array.mapM_eq_mapM_toList, Array.toList_map, JsonRoundTrip.mapM_map]
    rfl⟩

instance {α : Type} [ToJson α] [FromJson α] [JsonRoundTrip α] : JsonRoundTrip (List α) :=
  ⟨fun l => by
    show (fromJson? (toJson l.toArray) (α := Array α)).map Array.toList = _
    rw [JsonRoundTrip.fromJson_toJson]
    rfl⟩

instance {α : Type} [ToJson α] [FromJson α] [JsonRoundTrip α] [JsonNotNull α] :
    JsonRoundTrip (Option α) := ⟨fun
  | none => rfl
  | some a => by
    show Option.fromJson? (toJson a) = _
    have h := JsonNotNull.toJson_ne_null a
    have e := JsonRoundTrip.fromJson_toJson a
    revert h e
    generalize toJson a = j
    intro h e
    cases j <;> first | exact absurd rfl h | (simp only [Option.fromJson?, e]; rfl)⟩

/-! ## Field lookups in objects

A derived `FromJson` reads each field with `Json.getObjValAs?` from the
object that the derived `ToJson` builds with `Json.mkObj`. With distinct
keys, the lookup is `List.lookup` on the list given to `mkObj`, which `simp`
evaluates for literal keys. -/

/-- A key that `List.lookup` finds is in the list, with the value found. -/
theorem lookup_mem {β : Type} {l : List (String × β)} {k : String} {v : β}
    (h : l.lookup k = some v) : (k, v) ∈ l := by
  induction l with
  | nil => simp at h
  | cons p t ih =>
    obtain ⟨a, b⟩ := p
    by_cases hk : k = a
    · subst hk; simp [List.lookup] at h; subst h; simp
    · have : (k == a) = false := by simpa using hk
      simp [List.lookup, this] at h
      exact List.mem_cons_of_mem _ (ih h)

private theorem lookup_none {l : List (String × Json)} {k : String} (h : l.lookup k = none)
    {a : String} {b : Json} (m : (a, b) ∈ l) : a ≠ k := by
  rintro rfl
  induction l with
  | nil => simp at m
  | cons p t ih =>
    obtain ⟨a', b'⟩ := p
    by_cases hk : a = a'
    · subst hk; simp [List.lookup] at h
    · have : (a == a') = false := by simpa using hk
      rw [List.lookup, this] at h
      rcases List.mem_cons.mp m with e | e
      · cases e; exact hk rfl
      · exact ih e (by simpa using h)

/-- A field of an object built by `Json.mkObj` with distinct keys. -/
theorem _root_.Lean.Json.getObjValD_mkObj (l : List (String × Json)) (k : String)
    (distinct : (l.map Prod.fst).Nodup) :
    (Json.mkObj l).getObjValD k = (l.lookup k).getD .null := by
  simp only [Json.mkObj, Json.getObjValD, Json.getObjVal?, Std.TreeMap.Raw.get?_eq_getElem?]
  cases hl : l.lookup k with
  | some v =>
    rw [Std.TreeMap.Raw.getElem?_ofList_of_mem (k := k) (by simp) ?_ (lookup_mem hl)]
    · rfl
    · exact (List.pairwise_map.mp distinct).imp fun h h' => h (by simpa using h')
  | none =>
    rw [Std.TreeMap.Raw.getElem?_ofList_of_contains_eq_false]
    · rfl
    · simp only [List.contains_eq_any_beq, List.any_eq_false, beq_iff_eq]
      intro x hx hxk
      obtain ⟨⟨a, b⟩, hm, rfl⟩ := List.mem_map.mp hx
      exact lookup_none hl hm (by simpa using hxk.symm)

/-! ## Deriving -/

open Elab Command Meta

/-- The function that the derived instance `cls declName` stores, such as
`instToJsonShipment.toJson`. -/
def derivedFn (cls declName : Name) : CommandElabM Name := liftTermElabM do
  let inst ← try synthInstance (mkApp (mkConst cls [Level.zero]) (mkConst declName))
    catch _ => throwError "deriving JsonRoundTrip for {declName} needs a derived {cls} instance; \
      derive {cls} before it"
  let some c := inst.getAppFn.constName? | throwError "{cls} instance of {declName} is not derived"
  let some v := (← getConstInfo c).value? | throwError "{cls} instance of {declName} is not derived"
  match v.getAppArgs.back? with
  | some (.const fn _) => return fn
  | _ => throwError "{cls} instance of {declName} is not derived"

/-- Checks that each field of structure `declName` has a `JsonRoundTrip`
instance, so that a missing one is reported by name, not as a failed proof. -/
private def checkFields (declName : Name) : CommandElabM Unit := liftTermElabM do
  let env ← getEnv
  for field in getStructureFieldsFlattened env declName (includeSubobjectFields := false) do
    let some proj := getProjFnForField? env declName field | continue
    let fieldTy ← forallTelescope (← inferType (mkConst proj)) fun _ body => pure body
    let ok ← try
        discard <| synthInstance (← mkAppOptM ``JsonRoundTrip #[fieldTy, none, none])
        pure true
      catch _ => pure false
    unless ok do
      throwError "cannot derive JsonRoundTrip for {declName}: field `{field}` of type {fieldTy} \
        has no JsonRoundTrip instance (an `Option` needs JsonNotNull for its element type)"

/-- Defines `JsonRoundTrip` and `JsonNotNull` instances for a structure or an
enum with derived `ToJson` and `FromJson`. The proofs unfold the derived
instances: for a structure, each field is read back from the object that
`ToJson` builds (`Json.getObjValD_mkObj`) and decodes by its own law; for an
enum, each constructor's string decodes to it. -/
def mkJsonRoundTripInstance (declName : Name) : CommandElabM Bool := do
  let env ← getEnv
  let info ← getConstInfoInduct declName
  unless info.numParams == 0 && info.levelParams.isEmpty && !info.isRec do
    throwError "cannot derive JsonRoundTrip for {declName}: it has parameters or is recursive; \
      only structures and enums without parameters are supported"
  let toFn := mkCIdent (← derivedFn ``ToJson declName)
  let fromFn := mkCIdent (← derivedFn ``FromJson declName)
  let ty := mkCIdent declName
  if isStructure env declName then
    checkFields declName
    elabCommand (← `(command|
      instance : JsonRoundTrip $ty := ⟨fun x => by
        cases x
        change $fromFn ($toFn _) = _
        simp only [$fromFn:ident, $toFn:ident, List.flatten_cons, List.flatten_nil,
          List.cons_append, List.nil_append, Json.getObjValAs?]
        try simp (disch := simp) only [Json.getObjValD_mkObj]
        try simp only [List.lookup, String.reduceBEq, Option.getD_some,
          JsonRoundTrip.fromJson_toJson]
        try rfl⟩))
    elabCommand (← `(command|
      instance : JsonNotNull $ty := ⟨fun x => by
        cases x
        change $toFn _ ≠ _
        simp only [$toFn:ident, Json.mkObj]
        nofun⟩))
    return true
  for c in info.ctors do
    if (← getConstInfoCtor c).numFields != 0 then
      throwError "cannot derive JsonRoundTrip for {declName}: constructor {c} has arguments; \
        only structures and enums are supported"
  elabCommand (← `(command|
    instance : JsonRoundTrip $ty := ⟨fun x => by cases x <;> rfl⟩))
  elabCommand (← `(command|
    instance : JsonNotNull $ty := ⟨fun x => by cases x <;> nofun⟩))
  return true

initialize registerDerivingHandler ``JsonRoundTrip fun declNames => do
  for n in declNames do
    unless ← mkJsonRoundTripInstance n do return false
  return true

end Temporal
