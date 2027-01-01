import Temporal.Testing
import Tests.Workflows

/-!
Tests of the test harness (`Temporal.Testing`): the workflows of
`Tests.Workflows`, whose logic otherwise needs the integration test, run
against stubs, a simulated clock and messages. Pure: this module, and the
executable `harness-test` built from `Tests.HarnessMain`, link no bridge.
-/

open Temporal Testing

namespace HarnessTests

def greet (name : String) : String := s!"Hello, {name}!"

def greetStub (afterMs : Nat := 0) : Stub := composeGreetingDef.stub greet afterMs

/-- The ending, the commands of each activation and the time passed, as text. -/
def summary (r : Result) : List String :=
  [r.ending.text, s!"{r.elapsedMs} ms"] ++ r.commands.map (", ".intercalate ·)

def check {α : Type} [BEq α] [ToString α] (name : String) (got want : α) : IO Bool := do
  if got == want then
    IO.println s!"ok   harness: {name}"
    return true
  else
    IO.println s!"FAIL harness: {name}\n       got:  {got}\n       want: {want}"
    return false

def orderItems (s : Order) : Payload := Payload.ofValue s.items

def harnessTests : IO Bool := do
  let results ← [
    -- Activity and timer: the clock jumps over the 1 s sleep.
    check "greeting: activity, then a timer skipped on the simulated clock"
      (summary (runDef greetingDef greeting "Lean" [greetStub 200]))
      ["completed \"Hello, Lean!\"", "1200 ms",
       "activity 1: compose_greeting(\"Lean\")", "timer 2: 1000 ms", "complete \"Hello, Lean!\""],
    check "greeting: the call is recorded with its time"
      (runDef greetingDef greeting "Lean" [greetStub 200]).callTexts
      ["activity compose_greeting(\"Lean\") (operation 1, at 0 ms)"],
    check "greeting: a call without stub fails the test, naming the call"
      (runDef greetingDef greeting "Lean").ending.text
      "error: no stub for activity compose_greeting(\"Lean\") (operation 1, at 0 ms)",
    check "greeting: an activity failure fails the workflow as the server reports it"
      (runDef greetingDef greeting "Lean"
        [composeGreetingDef.stubExcept fun _ => .error (.application "boom" "Oops" true)]).ending.text
      "failed: Activity task failed: Oops: boom",
    -- Clock and random values: Wf.now sees the simulated time.
    check "entropy: Wf.now is the simulated clock"
      ((run entropy (opts := { startTimeMs := 1000000, seed := 7 })).output (.json String)
        |>.toOption.map fun s => (s.splitOn "|").map fun p => if p.length > 12 then "<random>" else p)
      (some ["1000000", "<random>", "<random>", "1001000", "3"]),
    -- Races between an activity and a 5 s timer.
    check "deadline: the activity wins"
      (summary (run deadline (stubs := [greetStub 3000])))
      ["completed \"0:Hello, x!\"", "3000 ms",
       "activity 1: compose_greeting(\"x\"), timer 2: 5000 ms", "complete \"0:Hello, x!\""],
    check "deadline: the timer wins"
      (summary (run deadline (stubs := [greetStub 6000])))
      ["completed \"1:timeout\"", "5000 ms",
       "activity 1: compose_greeting(\"x\"), timer 2: 5000 ms", "complete \"1:timeout\""],
    check "firstOf: the timer wins and the activity is cancelled"
      (summary (run firstOf (stubs := [greetStub 6000])))
      ["completed \"1:timeout\"", "5000 ms",
       "activity 1: compose_greeting(\"x\"), timer 2: 5000 ms",
       "cancel activity 1, complete \"1:timeout\""],
    check "firstOf: the activity wins and the timer is cancelled"
      (summary (run firstOf (stubs := [greetStub 10])))
      ["completed \"0:Hello, x!\"", "10 ms",
       "activity 1: compose_greeting(\"x\"), timer 2: 5000 ms",
       "cancel timer 2, complete \"0:Hello, x!\""],
    -- Cancellation.
    check "cleanup: a cancel request cancels the activity, cleanup runs, the run closes as Canceled"
      (summary (run cleanup (stubs := [greetStub 60000]) (messages := [(1000, .cancel)])))
      ["cancelled", "61000 ms",
       "activity 1: compose_greeting(\"work\")",
       "cancel activity 1",
       "activity 2: compose_greeting(\"cleanup\")",
       "cancel workflow"],
    check "cleanup: without a cancel request the work completes"
      (summary (run cleanup (stubs := [greetStub 60000])))
      ["completed \"Hello, work!\"", "60000 ms",
       "activity 1: compose_greeting(\"work\")", "complete \"Hello, work!\""],
    check "ignoresCancel: sleeps through a cancel request and completes"
      ((run ignoresCancel (messages := [(500, .cancel)])).ending.text)
      "completed \"done:true\"",
    -- Signals, updates and queries over the state.
    check "order: items by signal, approval by update, result from the stubs"
      (let r := run order (stubs := [greetStub 100])
          (messages := [(1000, addItem.message "apple"), (1500, itemsQuery.message "q1" ()),
                        (2000, addItem.message "pear"), (3000, approve.message "u1" ()),
                        (9000, itemsQuery.message "q2" ())])
          (observe := orderItems)
       [r.ending.text, toString (r.update approve "u1"), toString (r.query itemsQuery "q1"),
        toString (r.query itemsQuery "q2"), s!"{r.elapsedMs} ms",
        (r.state.map payloadText).getD "-"])
      ["completed \"Hello, apple! Hello, pear!\"", "ok: 2", "ok: [apple]", "ok: [apple, pear]",
       "9000 ms", "[\"apple\",\"pear\"]"],
    check "order: the README's example"
      (let r := run order (stubs := [composeGreetingDef.stub fun n => s!"Hello, {n}!"])
          (messages := [(1000, addItem.message "apple"), (2000, approve.message "u1" ())])
       [r.ending.text, s!"{r.elapsedMs}"])
      ["completed \"Hello, apple!\"", "2000"],
    check "order: an update before any item is rejected by the validator"
      (let r := run order (messages := [(1000, approve.message "u1" ())])
       [r.ending.text, toString (r.update approve "u1")])
      ["waiting: for a condition on its state (`Wf.waitUntil`)", "error: rejected: no items"],
    check "order: a signal without handler is dropped"
      ((run order (messages := [(10, .signal "nope" #[])])).droppedSignals)
      ["signal nope: no handler"],
    -- Child workflows.
    check "greetTwo: children start and resolve through stubs"
      (summary (run greetTwo (stubs := [greetingDef.stub greet 2000])))
      ["completed \"Hello, A!|Hello, B!\"", "2000 ms",
       "child 1: greeting child-a(\"A\"), child 2: greeting child-b(\"B\")", "", "complete \"Hello, A!|Hello, B!\""],
    check "childDeadline: the timer wins and the child keeps running"
      ((run childDeadline (stubs := [greetingDef.stub greet 9000])).ending.text)
      "completed \"timer\"",
    -- Local activities and continue-as-new.
    check "localGreet: a local activity stub"
      ((run localGreet (stubs := [composeGreetingDef.localStub greet])).ending.text)
      "completed \"Hello, x!\"",
    check "localCancel: a cancelled local activity"
      ((run localCancel (stubs := [composeGreetingDef.localStub greet 1000])).ending.text)
      "completed \"canceled=true\"",
    check "loop: continues as new after its timer"
      ((run loop #[Payload.ofString "1"]).ending.text)
      "continued as new as loop(\"2\")",
    -- Broken tests are reported, not hung.
    check "a run that never waits for long is stopped"
      ((run loop #[Payload.ofString "1"] (opts := { maxActivations := 1 })).ending.text)
      "error: more than 1 activations"
  ].mapM id
  return results.all id

end HarnessTests
