import HelloTemporal
import Temporal.Testing

/-!
The examples of the guide's chapter "Quickstart: test without a server": the
first workflow run by the test harness (`Temporal.Testing`). The
`#guard` lines are the tests; they run when this module is compiled.
-/

open Temporal Testing
open HelloTemporal

namespace GuideExamples.TestWithoutServer

-- ANCHOR: stub
/-- The activity, answered by a pure function after 200 ms of simulated time. -/
def composeGreetingStub : Stub :=
  composeGreetingDef.stub (fun name => s!"Hello, {name}!") (afterMs := 200)
-- ANCHOR_END: stub

-- ANCHOR: run
/-- The workflow with input `"Lean"`, its activity answered by the stub. -/
def result : Result := runDef greetingDef greeting "Lean" [composeGreetingStub]
-- ANCHOR_END: run

-- ANCHOR: checks
-- The result, decoded with the workflow's codec.
#guard (result.output greetingDef.output).toOption == some "Hello, Lean!"
-- 200 ms for the activity, 1 s for the timer: simulated, not waited for.
#guard result.elapsedMs == 1200
-- The commands of each activation, in order.
#guard result.commands ==
  [["activity 1: compose_greeting(\"Lean\")"], ["timer 2: 1000 ms"], ["complete \"Hello, Lean!\""]]
-- ANCHOR_END: checks

-- ANCHOR: failure
/-- The activity fails; the workflow fails with it. -/
def failing : Result := runDef greetingDef greeting "Lean"
  [composeGreetingDef.stubExcept fun _ => .error (.application "no greeting today" "Closed")]

#guard failing.ending.text == "failed: Activity task failed: Closed: no greeting today"
-- ANCHOR_END: failure

-- ANCHOR: missing
-- No stub for the activity: the run stops and names the call.
#guard (runDef greetingDef greeting "Lean").ending.text ==
  "error: no stub for activity compose_greeting(\"Lean\") (operation 1, at 0 ms)"
-- ANCHOR_END: missing

end GuideExamples.TestWithoutServer
