import Lean
import Temporal.Workflow

/-!
# Purity check for workflow code

Workflow code is pure by its types: a `StWf σ α` program cannot perform IO.
Lean has escape hatches around the types, though, and a workflow that uses
one can read the clock, draw real randomness or print, and so break replay
without any type error:

- `unsafe` definitions and `unsafe` blocks, run through `@[implemented_by]`;
- `@[extern]` functions, implemented in C;
- primitives such as `unsafeBaseIO`, `unsafeCast`, `ptrAddrUnsafe`, and the
  `dbgTrace` family, which print;
- `sorry` and axioms beyond Lean's standard three, which make the proofs about
  the code meaningless.

`#check_workflow_purity` walks every constant reachable from the workflows in
scope (constants of type `Temporal.Workflow`: their programs, handlers and
everything those call) and fails with the offending constant and the path to
it. `#print axioms` is not enough: `implemented_by` and the `unsafe`
primitives add no axiom.

Constants of Lean's own modules (`Init`, `Std`, `Lean`) are trusted and not
entered: their `extern` and `implemented_by` implementations are the
compiler's, and their code is what every Lean program runs. References to the
escape hatches among them are rejected by name (`forbidden`). Everything else
is checked: user code, this SDK and its dependencies. Exceptions are listed in
`allowed`, each with the reason it is safe.

Activities are ordinary IO and not checked: workflows refer to their
definitions (name and codecs), never to their implementations.

```lean
import MyWorkflows
#check_workflow_purity                  -- every workflow in scope
#check_workflow_purity order greeting   -- just these
#check_workflow_purity myWorkflows      -- the list the worker registers
```
-/

namespace Temporal.Purity

open Lean Elab Command

/-- Modules whose constants are trusted and not entered. -/
def trustedPrefixes : List Name := [`Init, `Std, `Lean]

/-- Escape hatches of the trusted modules, rejected wherever workflow code
refers to them. -/
def forbidden : List (Name × String) := [
  (``unsafeBaseIO, "runs IO inside pure code"),
  (``unsafeIO, "runs IO inside pure code"),
  (``unsafeEIO, "runs IO inside pure code"),
  (``unsafeCast, "reinterprets a value as another type"),
  (``ptrAddrUnsafe, "depends on memory addresses"),
  (``withPtrAddr, "depends on memory addresses"),
  (``ptrEq, "depends on memory addresses"),
  (``ptrEqList, "depends on memory addresses"),
  (``dbgTrace, "prints"),
  (``dbgTraceIfShared, "prints"),
  (``dbgTraceVal, "prints"),
  (``dbgSleep, "sleeps"),
  (``dbgStackTrace, "prints"),
  (``sorryAx, "a proof or definition left as `sorry`")]

/-- `implemented_by` and `extern` outside the trusted modules that are known
to be safe, with the reason. Keep this short. -/
def allowed : List (Name × String) := []

/-- Axioms a workflow may depend on: Lean's standard ones. -/
def standardAxioms : List Name := [``propext, ``Classical.choice, ``Quot.sound]

def isTrusted (env : Environment) (n : Name) : Bool :=
  match env.getModuleIdxFor? n with
  | some i => trustedPrefixes.any (·.isPrefixOf env.header.moduleNames[i.toNat]!)
  | none => false

/-- The implementation Lean generates for an `unsafe` term (`f.unsafe_1`). -/
def isUnsafeBlock (impl : Name) : Bool :=
  match impl with
  | .str _ s => s.startsWith "unsafe_"
  | _ => false

/-- Why `n` is rejected, if it is. -/
def problem (env : Environment) (n : Name) : Option String :=
  match forbidden.lookup n with
  | some why => some why
  | none =>
    if isTrusted env n || (allowed.lookup n).isSome then none else
    match env.find? n with
    | some (.axiomInfo _) =>
      if standardAxioms.contains n then none else some "a non-standard axiom"
    | some ci =>
      if ci.isUnsafe then some "an `unsafe` definition"
      else if isExtern env n then some "`@[extern]`: implemented outside Lean"
      else match Compiler.getImplementedBy? env n with
        | some impl =>
          -- `partial def f` runs `f._unsafe_rec`, the same code without the
          -- termination check; it is entered like any other definition.
          if impl == n.str "_unsafe_rec" then none
          else if isUnsafeBlock impl then some "an `unsafe` block"
          else some s!"`@[implemented_by {impl}]`: runs other code than its definition"
        | none => none
    | none => some "an unknown constant"

/-- Constants that running `n` may run: those in its definition, and the code
that replaces it at run time. Theorems, types and constructors run nothing. -/
def successors (env : Environment) (n : Name) : Array Name :=
  if isTrusted env n then #[] else
  let impl := (Compiler.getImplementedBy? env n).toArray
  let unsafeRec := if (env.find? (n.str "_unsafe_rec")).isSome then #[n.str "_unsafe_rec"] else #[]
  match env.find? n with
  | some (.defnInfo d) => d.value.getUsedConstants ++ impl ++ unsafeRec
  | some (.opaqueInfo d) => d.value.getUsedConstants ++ impl ++ unsafeRec
  | _ => impl ++ unsafeRec

/-- A rejected constant and the path from a workflow to it. -/
structure Finding where
  path : List Name
  why : String

/-- Result of a walk: what was rejected, and how many constants were visited. -/
structure Result where
  findings : Array Finding
  visited : Nat

/-- Walk everything reachable from `roots`, breadth first, and report each
rejected constant once, with a shortest path to it. The walk goes on through
rejected code, so an `unsafe` block is reported with the primitive it uses;
the replacement code behind a reported `implemented_by` is not reported again
for being `unsafe`. -/
def check (env : Environment) (roots : Array Name) : Result := Id.run do
  let mut parent : Std.HashMap Name Name := {}
  let mut seen : Std.HashSet Name := {}
  let mut queue := roots.toList
  let mut next : List Name := []
  let mut found : Array Finding := #[]
  for r in roots do seen := seen.insert r
  -- Level by level (breadth first, so paths are shortest). Each constant is
  -- queued once, so the walk ends when the queue runs dry; the bound only
  -- makes the loop finite for Lean (no path is a million calls deep).
  for _ in [0:1000000] do
    if queue.isEmpty then break
    for n in queue do
      let implOfReported := match parent[n]? with
        | some p => Compiler.getImplementedBy? env p == some n && (problem env p).isSome
        | none => false
      if let some why := problem env n then
        unless implOfReported do
          let mut path := [n]
          let mut cur := n
          for _ in [0:seen.size] do
            match parent[cur]? with
            | some p => path := p :: path; cur := p
            | none => break
          found := found.push { path, why }
      for m in successors env n do
        unless seen.contains m do
          seen := seen.insert m
          parent := parent.insert m n
          next := m :: next
    queue := next.reverse
    next := []
  return { findings := found, visited := seen.size }

/-- The workflows in scope: constants of type `Temporal.Workflow`, minus
compiler-generated ones. -/
def workflowsInScope (env : Environment) : Array Name :=
  env.constants.fold (init := #[]) fun acc n ci =>
    if !n.isInternal && ci.type.isConstOf ``Temporal.Workflow then acc.push n else acc

def report (fs : Array Finding) : MessageData :=
  m!"workflow code is not pure:" ++ fs.foldl (init := m!"") fun acc f =>
    acc ++ m!"\n- {f.path.getLast!}: {f.why}\n  via {" → ".intercalate (f.path.map toString)}"

/-- Check that the given constants (workflows, a list of them, an interpreter),
or all workflows in scope, reach no escape hatch; an error lists each
offending constant with the path to it. -/
syntax (name := checkWorkflowPurity) "#check_workflow_purity" (ppSpace ident)* : command

@[command_elab checkWorkflowPurity]
def elabCheckWorkflowPurity : CommandElab := fun stx => do
  let env ← getEnv
  let roots ← match stx with
    | `(#check_workflow_purity $ids*) =>
      if ids.isEmpty then pure (workflowsInScope env)
      else liftCoreM <| ids.mapM fun id => realizeGlobalConstNoOverloadWithInfo id
    | _ => throwUnsupportedSyntax
  if roots.isEmpty then throwError "no workflows in scope"
  let r := check env roots
  if r.findings.isEmpty then
    logInfo m!"no escape hatch reachable from {roots.size} root(s) ({r.visited} constants checked)"
  else
    throwError (report r.findings)

/-! ## The workflow API is sealed

The constructors of `StWf` are the interpreter's, not part of the API:
workflow code builds programs with `Wf.*`, `do` and the typed
definitions. Code outside the SDK may name single constructors (in a proof
about a step, or a test that builds a broken program on purpose), but must
not take a program apart: matching on `StWf`, `induction` over it or a
recursive function on it all use its eliminators, and break when the SDK
adds a step. `#check_workflow_api` rejects them:

```lean
#check_workflow_api                -- every constant outside the SDK
#check_workflow_api myFun myThm    -- just these (and their auxiliary definitions)
```
-/

/-- Modules allowed to take `StWf` apart: the interpreter and its theorems. -/
def internalModules : List Name :=
  [`Temporal.Workflow, `Temporal.Machine, `Temporal.MachineTheorems, `Temporal.Purity]

/-- The eliminators of `StWf`: what a `match`, `induction` or recursive
function over it compiles to. -/
def eliminators : List Name :=
  [``Temporal.StWf.rec, ``Temporal.StWf.recOn, ``Temporal.StWf.casesOn, ``Temporal.StWf.brecOn,
   ``Temporal.StWf.below]

/-- The module a constant comes from (`none`: the file being elaborated). -/
def moduleOf (env : Environment) (n : Name) : Option Name :=
  (env.getModuleIdxFor? n).map fun i => env.header.moduleNames[i.toNat]!

/-- Whether code in this module may take `StWf` apart: the SDK's internals
and Lean's own modules. -/
def mayEliminate (env : Environment) (n : Name) : Bool :=
  match moduleOf env n with
  | some m => internalModules.contains m || trustedPrefixes.any (·.isPrefixOf m)
  | none => false

/-- The eliminators of `StWf` that `n`'s definition or proof uses. -/
def eliminatorsUsed (env : Environment) (n : Name) : List Name :=
  match env.find? n with
  | some ci =>
    let used := ci.type.getUsedConstants ++
      ((ci.value? (allowOpaque := true)).map Expr.getUsedConstants).getD #[]
    eliminators.filter used.contains
  | none => []

/-- The declaration a compiler-generated constant belongs to: `f` for
`f.match_1`, `f._sparseCasesOn_1`, `f.proof_2`, `f.eq_1`. -/
def owner (n : Name) : Name :=
  let comps := n.components
  let generated (c : Name) : Bool := match c with
    | .str _ s => s.startsWith "_" || s.startsWith "match_" || s.startsWith "proof_" ||
        s.startsWith "eq_" || s == "eq_def" || s.startsWith "_unsafe_rec"
    | _ => true
  let kept := comps.takeWhile (!generated ·)
  if kept.isEmpty then n else kept.foldl (init := .anonymous) fun acc c => acc ++ c

/-- Declarations outside the SDK that take `StWf` apart, with the eliminators
they use (directly or through the constants Lean generates for them); only
`roots` and their generated constants, if given. -/
def apiFindings (env : Environment) (roots : Array Name) : Array (Name × List Name) := Id.run do
  let mut found : Std.HashMap Name (List Name) := {}
  for (n, _) in env.constants.toList do
    if mayEliminate env n || (`Temporal.StWf).isPrefixOf n then continue
    let o := owner n
    unless roots.isEmpty || roots.contains o do continue
    let es := eliminatorsUsed env n
    unless es.isEmpty do
      let prev := found.getD o []
      found := found.insert o (prev ++ es.filter (!prev.contains ·))
  return found.toArray.map fun (o, es) => (o, eliminators.filter es.contains)

syntax (name := checkWorkflowApi) "#check_workflow_api" (ppSpace ident)* : command

@[command_elab checkWorkflowApi]
def elabCheckWorkflowApi : CommandElab := fun stx => do
  let env ← getEnv
  let roots ← match stx with
    | `(#check_workflow_api $ids*) => liftCoreM <| ids.mapM fun id => realizeGlobalConstNoOverloadWithInfo id
    | _ => throwUnsupportedSyntax
  let fs := (apiFindings env roots).qsort (fun a b => a.1.toString < b.1.toString)
  if fs.isEmpty then
    logInfo m!"no code outside the SDK takes a workflow program (`StWf`) apart"
  else
    throwError (fs.foldl (init := m!"code outside the SDK takes a workflow program (`StWf`) apart; \
      use `Wf.*` instead, the constructors are internal:") fun acc (n, es) =>
        acc ++ m!"\n- {n}: uses {", ".intercalate (es.map toString)}")

end Temporal.Purity
