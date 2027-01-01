import Temporal.Purity
import Temporal.Machine
import Examples.GreetingWorkflows

/-!
Purity check: the example workflows, the list the example worker
registers, and the interpreter reach no escape hatch; workflows that use one
are rejected with the path to it. CI builds this module
(`lake build Tests.Purity`), so it fails if workflow code stops being pure;
`Tests.Main` checks the workflows the unit tests register.
-/

open Temporal

-- Every workflow in scope here: the examples (before the bad ones below).
#check_workflow_purity

-- The workflows the example worker registers, and the pure interpreter that
-- runs every workflow.
#check_workflow_purity exampleWorkflows Temporal.Machine.activate

-- The examples do not take workflow programs apart; their theorem
-- about the greeting workflow names single steps, which is allowed.
#check_workflow_api

namespace ApiTests

open Temporal

/-- Counts the steps of a program: a match over every constructor. -/
def countSteps : Wf Unit → Nat
  | .pure _ => 0
  | _ => 1

/-- Builds a program from constructors: allowed (tests do this on purpose). -/
def built : Wf Unit := .pure ()

/--
error: code outside the SDK takes a workflow program (`StWf`) apart; use `Wf.*` instead, the constructors are internal:
- ApiTests.countSteps: uses Temporal.StWf.rec
-/
#guard_msgs in
#check_workflow_api countSteps

/-- info: no code outside the SDK takes a workflow program (`StWf`) apart -/
#guard_msgs in
#check_workflow_api built

end ApiTests

namespace PurityTests

def clockDef : Workflow.Definition Unit Nat :=
  { name := "clock", input := .ignore, output := .json Nat }

/-- Reads the real clock inside workflow code. -/
def readClock : Nat := unsafe unsafeBaseIO IO.monoMsNow

def clock : Workflow := clockDef.impl fun _ => return readClock

/-- The same escape hatch in a signal handler. -/
def clockInHandler : Workflow := clockDef.implWith (0 : Nat)
  { signals := [("tick", fun _ _ => .ok readClock)] } fun _ => Wf.get

@[implemented_by readClock] def fakeNow : Nat := 0
def viaImplementedBy : Workflow := clockDef.impl fun _ => return fakeNow

@[extern "my_now"] opaque cNow : Unit → Nat
def viaExtern : Workflow := clockDef.impl fun _ => return cNow ()

def traced (n : Nat) : Nat := dbg_trace "here"; n
def viaHelper (n : Nat) : Nat := traced n + 1
def viaTrace : Workflow := clockDef.impl fun _ => return viaHelper 1

set_option warn.sorry false in
def holey : Nat := sorry
def viaSorry : Workflow := clockDef.impl fun _ => return holey

axiom magic : Nat
noncomputable def viaAxiom : Workflow := clockDef.impl fun _ => return magic

/-- Not an escape hatch: `partial` only skips the termination proof. -/
partial def countTo (n i : Nat) : Nat := if i ≥ n then i else countTo n (i + 1)
def viaPartial : Workflow := clockDef.impl fun _ => return countTo 10 0

/--
error: workflow code is not pure:
- PurityTests.readClock.unsafe_impl_2: an `unsafe` block
  via PurityTests.clock → PurityTests.readClock → PurityTests.readClock.unsafe_impl_2
- unsafeBaseIO: runs IO inside pure code
  via PurityTests.clock → PurityTests.readClock → PurityTests.readClock.unsafe_impl_2 → PurityTests.readClock.unsafe_1 → unsafeBaseIO
-/
#guard_msgs in
#check_workflow_purity clock
/--
error: workflow code is not pure:
- PurityTests.readClock.unsafe_impl_2: an `unsafe` block
  via PurityTests.clockInHandler → PurityTests.readClock → PurityTests.readClock.unsafe_impl_2
- unsafeBaseIO: runs IO inside pure code
  via PurityTests.clockInHandler → PurityTests.readClock → PurityTests.readClock.unsafe_impl_2 → PurityTests.readClock.unsafe_1 → unsafeBaseIO
-/
#guard_msgs in
#check_workflow_purity clockInHandler
/--
error: workflow code is not pure:
- PurityTests.fakeNow: `@[implemented_by PurityTests.readClock]`: runs other code than its definition
  via PurityTests.viaImplementedBy → PurityTests.fakeNow
- PurityTests.readClock.unsafe_impl_2: an `unsafe` block
  via PurityTests.viaImplementedBy → PurityTests.fakeNow → PurityTests.readClock → PurityTests.readClock.unsafe_impl_2
- unsafeBaseIO: runs IO inside pure code
  via PurityTests.viaImplementedBy → PurityTests.fakeNow → PurityTests.readClock → PurityTests.readClock.unsafe_impl_2 → PurityTests.readClock.unsafe_1 → unsafeBaseIO
-/
#guard_msgs in
#check_workflow_purity viaImplementedBy
/--
error: workflow code is not pure:
- PurityTests.cNow: `@[extern]`: implemented outside Lean
  via PurityTests.viaExtern → PurityTests.cNow
-/
#guard_msgs in
#check_workflow_purity viaExtern
/--
error: workflow code is not pure:
- dbgTrace: prints
  via PurityTests.viaTrace → PurityTests.viaHelper → PurityTests.traced → dbgTrace
-/
#guard_msgs in
#check_workflow_purity viaTrace
/--
error: workflow code is not pure:
- sorryAx: a proof or definition left as `sorry`
  via PurityTests.viaSorry → PurityTests.holey → sorryAx
-/
#guard_msgs in
#check_workflow_purity viaSorry
/--
error: workflow code is not pure:
- PurityTests.magic: a non-standard axiom
  via PurityTests.viaAxiom → PurityTests.magic
-/
#guard_msgs in
#check_workflow_purity viaAxiom
-- passes: no error (its info message, with a count, is dropped)
#guard_msgs (drop info) in
#check_workflow_purity viaPartial

end PurityTests

namespace ApiTests

open Temporal

/-- `induction` over a program in a proof is rejected too. -/
theorem stepsNonneg (p : Wf Unit) : 0 ≤ countSteps p := by
  induction p <;> exact Nat.zero_le _

/--
error: code outside the SDK takes a workflow program (`StWf`) apart; use `Wf.*` instead, the constructors are internal:
- ApiTests.stepsNonneg: uses Temporal.StWf.rec
-/
#guard_msgs in
#check_workflow_api stepsNonneg

end ApiTests
