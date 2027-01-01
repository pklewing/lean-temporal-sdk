import Lean.Elab.Deriving.Basic
import Lean.Data.Json
import Std.Data.TreeMap.Raw.WF
import Temporal.JsonRoundTrip

/-!
# Default field values for JSON inputs

`JsonDefaults α` holds a JSON object with the fields of `α` that have a
default value in the structure declaration, as `ToJson` would write them.
`Codec.jsonDefaults` fills these in where an input leaves them out, so the
CLI or another SDK can send `{"left": 2}` for

```lean
structure Countdown where
  left : Nat
  runs : Nat := 1
  firstRunId : String := ""
  deriving Lean.ToJson, Lean.FromJson, Temporal.JsonDefaults
```

Fields without a default (`left`) stay required. A default that refers to
other fields (`later : Nat := left + 1`) cannot be given without them and is
also left out: such a field stays required.

## Nested structures

Defaults are filled in at any depth: for a field whose type has a
`JsonFill` instance (it derives `JsonDefaults`, or is an `Option`, `List` or
`Array` of such a type), the derived instance also records how to fill in
that field's value (`JsonDefaults.nested`). With

```lean
structure Line where
  sku : String
  qty : Nat := 1
  deriving Lean.ToJson, Lean.FromJson, Temporal.JsonDefaults

structure Order where
  id : String
  lines : List Line := []
  deriving Lean.ToJson, Lean.FromJson, Temporal.JsonDefaults

structure Input where
  order : Order
  deriving Lean.ToJson, Lean.FromJson, Temporal.JsonDefaults
```

`{"order": {"id": "o-1", "lines": [{"sku": "a"}]}}` decodes with `qty := 1`.
A field that is left out entirely takes its own default, if it has one, as a
whole (`lines := []`); without one it stays required. The field types' own
`JsonDefaults` instances must come first, so a structure that contains
itself (`children : List Tree`) is filled in only at the top level.

## The round-trip law

`Codec.jsonDefaults_lawful` needs filling in to change nothing that `ToJson`
wrote (`JsonDefaultsComplete`). With `ToJson` derived before it,
`deriving Temporal.JsonDefaults` proves that too, so `Codec.jsonDefaults` is
as lawful as `Codec.json` for a structure that also derives
`Temporal.JsonRoundTrip`:

```lean
structure Countdown where
  left : Nat
  runs : Nat := 1
  deriving Lean.ToJson, Lean.FromJson, Temporal.JsonRoundTrip, Temporal.JsonDefaults

example (text : ∀ c : Countdown,
    Payload.toJson (Payload.ofJson (Lean.toJson c)) = .ok (Lean.toJson c)) :
    (Codec.jsonDefaults Countdown).Lawful :=
  Codec.jsonDefaults_lawful text
```

Lean's derived `ToJson` writes every field, except a field named `f?` that
is `none` (under the key `"f"`). Such a field may only have `none` as its
default, which then needs no filling in: any other default would turn an
encoded `none` into the default, and deriving refuses it. No proof is
derived for a type whose `ToJson` is not derived (or comes after
`JsonDefaults`), for a recursive type, or when a field type's fill function
has no `JsonFillComplete` instance (a hand-written `JsonDefaults`).
-/

namespace Temporal

/-- The fields of `α` that have a default, as a JSON object, and how to fill
in the values of fields whose types have defaults themselves. Derive it
(`deriving Temporal.JsonDefaults`) for a structure whose `ToJson` writes
each field under its name, as Lean's derived instance does. -/
class JsonDefaults (α : Type) where
  /-- The fields with a closed default, as `ToJson` writes them. -/
  defaults : Lean.Json
  /-- Per field whose type has defaults inside it: fills them in, given the
  field's JSON value. -/
  nested : List (String × (Lean.Json → Lean.Json)) := []

/-- `j` with each top-level field of `defaults` that `j` lacks added, when
both are objects; otherwise `j`. Nested objects are not merged (that is
`fillNested`'s part). -/
def fillDefaults (defaults j : Lean.Json) : Lean.Json :=
  match defaults, j with
  | .obj ds, .obj _ =>
    ds.foldl (init := j) fun acc k v =>
      match acc.getObjVal? k with
      | .ok _ => acc
      | .error _ => acc.setObjVal! k v
  | _, _ => j

/-- `j` with `f` applied to the value of each field `k` of `nested` that `j`
has, when `j` is an object; otherwise `j`. (It maps over the object, which
keeps its shape: so an object whose values `f` leaves as they are stays the
same object, which `fillNested_mkObj` proves.) -/
def fillNested (nested : List (String × (Lean.Json → Lean.Json))) (j : Lean.Json) : Lean.Json :=
  match j with
  | .obj kvs => .obj <| kvs.map fun k v =>
    match nested.lookup k with
    | some f => f v
    | none => v
  | _ => j

/-- Fills in the defaults of `α` in a JSON input: first the missing fields
that have a default, then, inside the fields that are given or filled in,
the defaults of their types. Anything but an object is left as it is. -/
def JsonDefaults.fill (α : Type) [JsonDefaults α] (j : Lean.Json) : Lean.Json :=
  fillNested (JsonDefaults.nested α) (fillDefaults (JsonDefaults.defaults α) j)

/-- How to fill in defaults inside a JSON value of `α`: `JsonDefaults.fill` for
a type that derives `JsonDefaults`, element by element for `List` and
`Array`, the value itself for `Option` (`ToJson` writes `some x` as `x`).
The derived `JsonDefaults` instance uses it for each field. -/
class JsonFill (α : Type) where
  fill : Lean.Json → Lean.Json

instance (priority := low) {α : Type} [JsonDefaults α] : JsonFill α := ⟨JsonDefaults.fill α⟩

instance {α : Type} [JsonFill α] : JsonFill (Option α) := ⟨JsonFill.fill α⟩

/-- `f` applied to each element of a JSON array; anything else as it is. -/
def fillElements (f : Lean.Json → Lean.Json) : Lean.Json → Lean.Json
  | .arr xs => .arr (xs.map f)
  | j => j

instance {α : Type} [JsonFill α] : JsonFill (List α) := ⟨fillElements (JsonFill.fill α)⟩

instance {α : Type} [JsonFill α] : JsonFill (Array α) := ⟨fillElements (JsonFill.fill α)⟩

/-! ## Filling in changes no encoded value

`Codec.jsonDefaults` decodes what it encodes when filling in the defaults
leaves every value that `ToJson` writes as it is (`JsonDefaultsComplete`):
then decoding sees what `Codec.json` would. `deriving Temporal.JsonDefaults`
proves this for the structure, next to the instance, when its `ToJson` is
derived (and comes first): every field is written, so there is nothing to
fill in at the top level, and the fields' own fill functions change nothing
by their own laws (`JsonFillComplete`). -/

/-- Filling in the defaults of `α` changes no value that `ToJson` writes.
Derived with `JsonDefaults` (see above); the condition of
`Codec.jsonDefaults_lawful`. -/
class JsonDefaultsComplete (α : Type) [Lean.ToJson α] [JsonDefaults α] : Prop where
  fill_toJson : ∀ x : α, JsonDefaults.fill α (Lean.toJson x) = Lean.toJson x

/-- `JsonFill.fill α` changes no value that `ToJson` writes, nor `null`
(which `ToJson` writes for `none` inside an `Option α`). -/
class JsonFillComplete (α : Type) [Lean.ToJson α] [JsonFill α] : Prop where
  fill_toJson : ∀ x : α, JsonFill.fill α (Lean.toJson x) = Lean.toJson x
  fill_null : JsonFill.fill α .null = .null

attribute [simp] JsonFillComplete.fill_toJson JsonFillComplete.fill_null

theorem JsonDefaults.fill_null (α : Type) [JsonDefaults α] : JsonDefaults.fill α .null = .null := by
  simp only [JsonDefaults.fill, fillNested]
  generalize JsonDefaults.defaults α = d
  cases d <;> rfl

instance (priority := low) {α : Type} [Lean.ToJson α] [JsonDefaults α] [JsonDefaultsComplete α] :
    JsonFillComplete α :=
  ⟨JsonDefaultsComplete.fill_toJson, JsonDefaults.fill_null α⟩

instance {α : Type} [Lean.ToJson α] [JsonFill α] [JsonFillComplete α] : JsonFillComplete (Option α) :=
  ⟨fun | none => JsonFillComplete.fill_null (α := α)
       | some a => JsonFillComplete.fill_toJson (α := α) a,
   JsonFillComplete.fill_null (α := α)⟩

/-- `ToJson` writes a field named `f?` as `opt "f" x.f?`, so the element's
fill function sees the element's own JSON. -/
@[simp] theorem JsonFillComplete.fill_option_toJson {α : Type} [Lean.ToJson α] [JsonFill α]
    [JsonFillComplete α] (a : α) : JsonFill.fill (Option α) (Lean.toJson a) = Lean.toJson a :=
  JsonFillComplete.fill_toJson a

theorem fillElements_map {α : Type} (f : Lean.Json → Lean.Json) (toJ : α → Lean.Json)
    (h : ∀ x, f (toJ x) = toJ x) (xs : Array α) :
    fillElements f (.arr (xs.map toJ)) = .arr (xs.map toJ) := by
  simp only [fillElements, Array.map_map]
  congr 1
  exact Array.map_congr_left fun x _ => h x

instance {α : Type} [Lean.ToJson α] [JsonFill α] [JsonFillComplete α] : JsonFillComplete (Array α) :=
  ⟨fun xs => fillElements_map _ Lean.toJson JsonFillComplete.fill_toJson xs, rfl⟩

instance {α : Type} [Lean.ToJson α] [JsonFill α] [JsonFillComplete α] : JsonFillComplete (List α) :=
  ⟨fun xs => fillElements_map _ Lean.toJson JsonFillComplete.fill_toJson xs.toArray, rfl⟩

open Std.DTreeMap.Internal in
private theorem impl_map_eq_self {β : Type} (f : String → β → β) :
    ∀ (t : Impl String (fun _ => β)), (∀ p ∈ t.toListModel, f p.1 p.2 = p.2) → t.map f = t
  | .leaf, _ => rfl
  | .inner sz k v l r, h => by
    simp only [Impl.toListModel_inner, List.mem_append, List.mem_cons] at h
    simp only [Impl.map]
    rw [impl_map_eq_self f l (fun p hp => h p (Or.inl hp)),
        impl_map_eq_self f r (fun p hp => h p (Or.inr (Or.inr hp))), h ⟨k, v⟩ (Or.inr (Or.inl rfl))]

/-- Mapping each entry to itself gives the same tree, not only an equivalent one. -/
private theorem map_eq_self {β : Type} (f : String → β → β) (t : Std.TreeMap.Raw String β compare)
    (h : ∀ p ∈ t.toList, f p.1 p.2 = p.2) : t.map f = t := by
  obtain ⟨⟨t⟩⟩ := t
  simp only [Std.TreeMap.Raw.toList, Std.DTreeMap.Raw.Const.toList,
    Std.DTreeMap.Internal.Impl.Const.toList_eq_toListModel_map, List.mem_map] at h
  show Std.TreeMap.Raw.mk (Std.DTreeMap.Raw.mk (t.map f)) = _
  rw [impl_map_eq_self f t fun p hp => h (p.1, p.2) ⟨p, hp, rfl⟩]

/-- Filling in nested defaults changes an object built by `Json.mkObj` (with
distinct keys) not at all when each fill function leaves its field's value
as it is (`null` for a field that is not there). -/
theorem fillNested_mkObj (nested : List (String × (Lean.Json → Lean.Json)))
    (l : List (String × Lean.Json)) (distinct : (l.map Prod.fst).Nodup)
    (h : ∀ p ∈ nested, p.2 ((l.lookup p.1).getD .null) = (l.lookup p.1).getD .null) :
    fillNested nested (Lean.Json.mkObj l) = Lean.Json.mkObj l := by
  simp only [fillNested, Lean.Json.mkObj]
  congr 1
  apply map_eq_self
  rintro ⟨k, v⟩ hm
  rw [Std.TreeMap.Raw.mem_toList_iff_getElem?_eq_some Std.TreeMap.Raw.WF.ofList] at hm
  have hv : v = (l.lookup k).getD .null := by
    rw [← Lean.Json.getObjValD_mkObj l k distinct]
    simp only [Lean.Json.mkObj, Lean.Json.getObjValD, Lean.Json.getObjVal?,
      Std.TreeMap.Raw.get?_eq_getElem?, hm]
    rfl
  dsimp only
  cases hf : nested.lookup k with
  | none => rfl
  | some f => subst hv; exact h (k, f) (lookup_mem hf)

/-- Filling in defaults adds nothing to an object built by `Json.mkObj` that
has every key of the defaults already. -/
theorem fillDefaults_mkObj (defaults l : List (String × Lean.Json))
    (h : ∀ k ∈ defaults.map Prod.fst, k ∈ l.map Prod.fst) :
    fillDefaults (Lean.Json.mkObj defaults) (Lean.Json.mkObj l) = Lean.Json.mkObj l := by
  simp only [fillDefaults, Lean.Json.mkObj, Std.TreeMap.Raw.foldl_eq_foldl_toList]
  have keys : ∀ p ∈ (Std.TreeMap.Raw.ofList defaults compare).toList, p.1 ∈ l.map Prod.fst := by
    rintro ⟨k, v⟩ hm
    rw [Std.TreeMap.Raw.mem_toList_iff_getElem?_eq_some Std.TreeMap.Raw.WF.ofList] at hm
    have hc := Std.TreeMap.Raw.contains_eq_isSome_getElem?
      (Std.TreeMap.Raw.WF.ofList (l := defaults) (cmp := compare)) (a := k)
    rw [hm, Std.TreeMap.Raw.contains_ofList] at hc
    exact h k (by simpa using hc)
  generalize (Std.TreeMap.Raw.ofList defaults compare).toList = ds at keys
  induction ds with
  | nil => rfl
  | cons p t ih =>
    rw [List.foldl_cons]
    have hc : (Std.TreeMap.Raw.ofList l compare).contains p.1 = true := by
      rw [Std.TreeMap.Raw.contains_ofList]; simpa using keys p (List.mem_cons_self ..)
    rw [Std.TreeMap.Raw.contains_eq_isSome_getElem? Std.TreeMap.Raw.WF.ofList] at hc
    obtain ⟨v, hv⟩ := Option.isSome_iff_exists.mp hc
    have : (Lean.Json.obj (Std.TreeMap.Raw.ofList l compare)).getObjVal? p.1 = .ok v := by
      simp only [Lean.Json.getObjVal?, Std.TreeMap.Raw.get?_eq_getElem?, hv]; rfl
    simp only [this]
    exact ih fun q hq => keys q (List.mem_cons_of_mem _ hq)

open Lean Elab Command Meta

/-- The JSON key under which Lean's derived `ToJson` writes field `field`:
its name, without a trailing `?` (such a field is written only when it is
`some`), and whether it had one. -/
private def jsonKey (field : Name) : String × Bool :=
  let s := field.toString (escape := false)
  let s₁ := (s.dropEndWhile (· == '?')).copy
  (s₁, s != s₁)

/-- Defines `S.instJsonDefaults : JsonDefaults S := ⟨Json.mkObj [("f", toJson v), …], [("g", JsonFill.fill T), …]⟩`
for each field `f` of `S` whose default `v` does not depend on other fields,
and each field `g : T` with a `JsonFill T` instance. The instance is built
from the defaults' values, not from the constants `S.f._default`, which Lean
does not compile. A field `f? : Option T` is written under `"f"`, and only
when it is `some`: a default `none` needs no filling in (a missing field
decodes as `none`), and any other default is refused, because it would turn
an encoded `none` into the default. -/
def mkJsonDefaultsInstance (declName : Name) : CommandElabM Bool := do
  let env ← getEnv
  unless isStructure env declName do return false
  let info ← getConstInfoInduct declName
  unless info.numParams == 0 && info.levelParams.isEmpty do return false
  liftTermElabM do
    let pairTy := mkApp2 (mkConst ``Prod [Level.zero, Level.zero]) (mkConst ``String) (mkConst ``Lean.Json)
    let fillTy ← mkArrow (mkConst ``Lean.Json) (mkConst ``Lean.Json)
    let nestedTy := mkApp2 (mkConst ``Prod [Level.zero, Level.zero]) (mkConst ``String) fillTy
    let mut pairs : Array Expr := #[]
    let mut nested : Array Expr := #[]
    for field in getStructureFieldsFlattened env declName (includeSubobjectFields := false) do
      let some proj := getProjFnForField? env declName field | continue
      let (fieldTy, dependent) ← forallTelescope (← inferType (mkConst proj)) fun xs body =>
        pure (body, xs.any fun x => body.containsFVar x.fvarId!)
      let (key, isOpt) := jsonKey field
      let fieldName := mkStrLit key
      -- A field whose type has defaults inside it: record how to fill them in.
      if !dependent then
        if let some inst ← synthInstance? (mkApp (mkConst ``JsonFill) fieldTy) then
          let f := mkApp2 (mkConst ``JsonFill.fill) fieldTy inst
          nested := nested.push (mkApp4 (mkConst ``Prod.mk [Level.zero, Level.zero]) (mkConst ``String)
            fillTy fieldName f)
      let some dflt := getDefaultFnForField? env declName field | continue
      let dfltInfo ← getConstInfo dflt
      -- Closed default: its type is the field's type, with no other field as argument.
      unless dfltInfo.type == fieldTy do continue
      let some v := dfltInfo.value? | continue
      if isOpt then
        if (← whnf v).isAppOf ``Option.none then continue
        throwError "cannot derive JsonDefaults for {declName}: field `{field}` has a default other \
          than `none`; `ToJson` leaves the field out when it is `none`, so filling in the default \
          would decode `none` as the default. Use `none` as its default, or drop the `?` from its name"
      let j ← mkAppM ``Lean.toJson #[v]
      pairs := pairs.push (mkApp4 (mkConst ``Prod.mk [Level.zero, Level.zero]) (mkConst ``String)
        (mkConst ``Lean.Json) fieldName j)
    let obj := mkApp (mkConst ``Lean.Json.mkObj) (← mkListLit pairTy pairs.toList)
    let nestedList ← mkListLit nestedTy nested.toList
    let ty := mkApp (mkConst ``JsonDefaults) (mkConst declName)
    let name := declName ++ `instJsonDefaults
    addAndCompile <| .defnDecl {
      name, levelParams := [], type := ty,
      value := mkApp3 (mkConst ``JsonDefaults.mk) (mkConst declName) obj nestedList,
      hints := .abbrev, safety := .safe }
    setReducibilityStatus name .reducible
    addInstance name .global (eval_prio default)
  return true

/-- Whether every field of `declName` whose type has a `JsonFill` instance
also has a `JsonFillComplete` instance, which the completeness proof uses. -/
private def nestedFieldsComplete (declName : Name) : CommandElabM Bool := liftTermElabM do
  let env ← getEnv
  for field in getStructureFieldsFlattened env declName (includeSubobjectFields := false) do
    let some proj := getProjFnForField? env declName field | continue
    let fieldTy ← forallTelescope (← inferType (mkConst proj)) fun _ body => pure body
    if (← synthInstance? (mkApp (mkConst ``JsonFill) fieldTy)).isSome then
      let ok ← try
          discard <| synthInstance (← mkAppOptM ``JsonFillComplete #[fieldTy, none, none])
          pure true
        catch _ => pure false
      unless ok do return false
  return true

/-- Defines `JsonDefaultsComplete S` when `S`'s `ToJson` is derived (before
`JsonDefaults`) and `S` is not recursive (Lean derives the instances of
recursive types as `partial` functions, which proofs cannot unfold). The
proof unfolds both instances: `ToJson` builds an object with every field
(a `f?` field when it is `some`, and the proof goes through both cases), so
`fillDefaults` adds nothing (`fillDefaults_mkObj`), and each nested fill
function leaves its field's value as it is (`fillNested_mkObj`, by the field
types' `JsonFillComplete`). Otherwise derives nothing, and
`Codec.jsonDefaults_lawful` is not available for `S`. -/
def mkJsonDefaultsCompleteInstance (declName : Name) : CommandElabM Unit := do
  let info ← getConstInfoInduct declName
  if info.isRec then return
  let some toFnName ← (try some <$> derivedFn ``ToJson declName catch _ => pure none) | return
  unless ← nestedFieldsComplete declName do return
  let env ← getEnv
  let toFn := mkCIdent toFnName
  let ty := mkCIdent declName
  let inst := mkCIdent (declName ++ `instJsonDefaults)
  let x := mkIdent `x
  let mut cases ← `(tactic| skip)
  for field in getStructureFieldsFlattened env declName (includeSubobjectFields := false) do
    if (jsonKey field).2 then
      cases ← `(tactic| $cases:tactic <;> cases $(mkIdent (`x ++ field)):term)
  elabCommand (← `(command|
    instance : JsonDefaultsComplete $ty := ⟨fun $x:ident => by
      change JsonDefaults.fill $ty ($toFn $x) = $toFn $x
      simp only [JsonDefaults.fill, $toFn:ident, List.flatten_cons, List.flatten_nil,
        List.cons_append, List.nil_append]
      unfold JsonDefaults.defaults JsonDefaults.nested $inst:ident
      $cases:tactic
      all_goals
        try simp only [Lean.Json.opt, List.cons_append, List.nil_append]
        rw [fillDefaults_mkObj _ _ (by simp), fillNested_mkObj _ _ (by simp) (by simp [List.lookup])]⟩))

initialize registerDerivingHandler ``JsonDefaults fun declNames => do
  for n in declNames do
    unless ← mkJsonDefaultsInstance n do return false
    mkJsonDefaultsCompleteInstance n
  return true

end Temporal
