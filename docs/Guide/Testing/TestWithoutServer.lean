import VersoManual

open Verso.Genre Manual
open Verso.Code.External

set_option verso.exampleProject "examples"
set_option verso.exampleModule "GuideExamples.TestWithoutServer"

#doc (Manual) "Test without a server" =>
%%%
tag := "test-without-server"
file := "test-without-server"
htmlSplit := .never
%%%

A workflow is a pure Lean value, and the SDK's interpreter, which turns it
into commands for Temporal, is a pure function. So a workflow can be tested
without a Temporal server, without the Rust bridge and without waiting: the
test harness `Temporal.Testing` takes the place of the server. It answers
activities and child workflows from _stubs_, fires timers on a _simulated
clock_ that jumps ahead to whatever is due next, and delivers signals,
updates, queries and cancel requests at the simulated times a test gives.
The workflow runs through the same interpreter the worker uses.

This is the counterpart of the time-skipping test environments of the other
SDKs, such as `WorkflowEnvironment.start_time_skipping` in
[Python](https://docs.temporal.io/develop/python/testing-suite) and
`TestWorkflowEnvironment` in
[TypeScript](https://docs.temporal.io/develop/typescript/testing-suite).

# Stub the activity

The workflow of the Quickstart calls the activity `compose_greeting`.
In a test, a stub answers it: a pure function from the activity's input to
its result, here after 200 milliseconds of simulated time.

```anchor stub
/-- The activity, answered by a pure function after 200 ms of simulated time. -/
def composeGreetingStub : Stub :=
  composeGreetingDef.stub (fun name => s!"Hello, {name}!") (afterMs := 200)
```

# Run the workflow

`Testing.runDef` runs a workflow with a typed input; `Testing.run` takes raw
payloads. Both are pure functions that return a `Testing.Result`.

```anchor run
/-- The workflow with input `"Lean"`, its activity answered by the stub. -/
def result : Result := runDef greetingDef greeting "Lean" [composeGreetingStub]
```

# Check the result

The result holds how the run ended, the commands of each activation, the
calls the workflow made and the simulated time it took. The workflow sleeps
for a second, but the test takes microseconds. Here the checks are `#guard`
lines, which run when the module is compiled; a test executable for
`lake test` can compare the same values.

```anchor checks
-- The result, decoded with the workflow's codec.
#guard (result.output greetingDef.output).toOption == some "Hello, Lean!"
-- 200 ms for the activity, 1 s for the timer: simulated, not waited for.
#guard result.elapsedMs == 1200
-- The commands of each activation, in order.
#guard result.commands ==
  [["activity 1: compose_greeting(\"Lean\")"], ["timer 2: 1000 ms"], ["complete \"Hello, Lean!\""]]
```

A stub can also fail, with the error the activity would raise. The harness
wraps it in an activity failure, as the server does, and the workflow sees
the same failure it would see in production:

```anchor failure
/-- The activity fails; the workflow fails with it. -/
def failing : Result := runDef greetingDef greeting "Lean"
  [composeGreetingDef.stubExcept fun _ => .error (.application "no greeting today" "Closed")]

#guard failing.ending.text == "failed: Activity task failed: Closed: no greeting today"
```

A call without a stub stops the run, and the result names the call:

```anchor missing
-- No stub for the activity: the run stops and names the call.
#guard (runDef greetingDef greeting "Lean").ending.text ==
  "error: no stub for activity compose_greeting(\"Lean\") (operation 1, at 0 ms)"
```

# Messages, child workflows and the final state

* Local activities and child workflows have stubs too:
  `Activity.Definition.localStub` and `Workflow.Definition.stub`.
* Messages go in `messages`, each with its time in milliseconds after the
  start: `addItem.message "apple"` for a signal, `approve.message "u1" ()`
  for an update and `items.message "q1" ()` for a query (the second argument
  names the answer), and `.cancel` for a cancel request.
* `Result.update` and `Result.query` decode the answers; `observe` shows the
  workflow's final state in `Result.state`.
* `Testing.Options` sets the start time, the workflow id, the random seed
  and other facts of the run.

# What it does not check

The harness answers the way Temporal's Core would in the simplest case: a
cancelled activity or child is cancelled at once, a child starts at once, and
local activities are not retried. It does not run Core or talk to a server.
Two other kinds of tests cover that: replay tests of recorded histories,
which run Core's replay, and the SDK's integration test against
`temporal server start-dev`.
