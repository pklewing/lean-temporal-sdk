import VersoManual

open Verso.Genre Manual
open Verso.Code.External

set_option verso.exampleProject "examples"
set_option verso.exampleModule "GuideExamples.Cancellation"

#doc (Manual) "Cancellation" =>
%%%
tag := "cancellation"
file := "cancellation"
htmlSplit := .never
%%%

There are two ways to stop a running Workflow Execution:

* _Cancel_ it: a graceful stop. The request reaches the Workflow's code,
  which can clean up before it ends, for example by running an Activity.
* _Terminate_ it: a forced stop. The Workflow ends at once, and none of its
  code runs any more.

Prefer cancelling; terminate a Workflow that cannot end by itself. See
Temporal's
[Cancellation and termination](https://docs.temporal.io/encyclopedia/workflow/cancellation-and-termination).

# Cancel a Workflow Execution

A Client asks a Workflow to cancel with `h.cancel` (see
{ref "temporal-client"}[Temporal Client]):

```anchor cancel
/-- Asks the batch to cancel; its code decides how it ends. -/
def cancelBatch (client : Client) (workflowId : String) : IO Unit :=
  (client.handle batchDef workflowId).cancel (reason := "the files are no longer needed")
```

The `temporal` CLI does the same:

```
temporal workflow cancel --workflow-id batch-7
```

A parent Workflow's cancellation reaches its Child Workflows the same way,
when it cancels their Futures or is cancelled itself (see below).

## How a Workflow sees the request

The request is _one-shot_. It is delivered when the Workflow's body next
waits: every operation the Workflow has started and not yet seen resolved
(timers, Activities, Child Workflows) is cancelled at that moment, and the
step that waits sees a cancellation, a `Failure` for which
`Failure.isCanceled` holds. What the Workflow starts after that runs as
usual, so cleanup needs no special scope.

What the step does with the cancellation depends on the step:

* `Wf.sleepMs`, `Wf.executeActivity`, `Wf.executeChild` and `Wf.waitUntil`
  end the Workflow with it;
* `Wf.trySleepMs`, `Wf.tryExecuteActivity`, `Future.await`, `Wf.all`,
  `Wf.race` and `Wf.tryWaitUntil` return it as an `Except.error`, for the
  Workflow to handle.

A Workflow that was asked to cancel and then ends with a cancellation
closes as _Canceled_; ending with another failure fails it, and returning a
result completes it. So a Workflow without any code for cancellation closes
as Canceled at its next wait:

```anchor default
def reminderDef : Workflow.Definition String String :=
  { name := "reminder", input := .json String, output := .json String }

/-- Sends a greeting after a day. It has no code for cancellation: a cancel
request cancels the timer, `sleepMs` fails with the cancellation, and the
Workflow closes as Canceled. -/
def reminderBody (name : String) : Wf String := do
  Wf.sleepMs (24 * 60 * 60 * 1000)
  Wf.executeActivity composeGreetingDef name

def reminder : Workflow := reminderDef.impl reminderBody
```

A Workflow that handles the cancellation may also complete normally,
with a result that says what happened:

```anchor complete
def optionalReminderDef : Workflow.Definition String String :=
  { name := "optional-reminder", input := .json String, output := .json String }

/-- `trySleepMs` returns the cancellation instead of failing; this Workflow
then completes normally, with a result that says so. -/
def optionalReminderBody (name : String) : Wf String := do
  match ← Wf.trySleepMs (24 * 60 * 60 * 1000) with
  | .ok () => Wf.executeActivity composeGreetingDef name
  | .error _ => return s!"no reminder for {name}"

def optionalReminder : Workflow := optionalReminderDef.impl optionalReminderBody

#guard (runDef optionalReminderDef optionalReminder "Ada" (messages := [(1000, .cancel)])).ending.text ==
  "completed \"no reminder for Ada\""
```

`Wf.isCancelRequested` tells whether the request has arrived, for a Workflow
that checks before it starts more work. The interpreter's theorems state
the rules above for the code that runs: a request is delivered once
(`deliverCancel_delivered`), a cancelled timer resolves at once
(`cancelOp_timer`), and a cancellation after a request closes the Workflow as
Canceled (`endCmd_canceled`), while without a request it fails it
(`endCmd_not_requested`), all in `Temporal.MachineTheorems`.

## Clean up

To clean up, handle the cancellation, run what the cleanup needs, and end
with `Wf.cancelled`, which closes the Workflow as Canceled:

```anchor cleanup
/-- Removes what an interrupted batch left behind. -/
def removePartialOutputDef : Activity.Definition Nat Unit :=
  { name := "remove_partial_output", input := .json Nat, output := .null }

def batchDef : Workflow.Definition Nat Nat :=
  { name := "batch", input := .json Nat, output := .json Nat }

/-- Processes the files. When the Workflow is cancelled, it waits until the
Activity has stopped, removes its partial output with another Activity, and
closes as Canceled. -/
def batchBody (n : Nat) : Wf Nat := do
  let opts := { processFilesDef.options with cancellation := .waitCompleted }
  match ← Wf.tryExecuteActivity processFilesDef n opts with
  | .ok done => return done
  | .error f =>
    if f.isCanceled then
      Wf.executeActivity removePartialOutputDef n   -- runs: the request was one-shot
      Wf.cancelled
    else Wf.throw f

def batch : Workflow := batchDef.impl batchBody
```

The Go and TypeScript SDKs run cleanup in a scope that is shielded from the
cancellation (a disconnected context, a non-cancellable scope). In Lean, as
in Python, the request is one-shot, so the cleanup Activity needs none.

# Cancel an Activity

A Workflow cancels an Activity it started with `Future.cancel`, or lets
`Wf.first` cancel the ones that lose a race; a cancel request to the Workflow
cancels them too. The call's `cancellation` option says what the Workflow
waits for:

* `.tryCancel` (default): the Activity is asked to stop, and the call
  resolves as cancelled at once.
* `.waitCompleted`: the Activity is asked to stop, and the call resolves once
  it has stopped, as cancelled, completed or failed, whichever it reports.
* `.abandon`: the Activity is not told, and the call resolves as cancelled
  at once; the Activity runs on.

The `batch` Workflow above waits (`.waitCompleted`), so that the cleanup
does not run while the Activity still writes files.

## Handle the cancellation in the Activity

An Activity learns that it was asked to stop through its heartbeats: the
Temporal Service answers a heartbeat with the cancellation. So an Activity
that should stop early heartbeats, and its options set a heartbeat timeout:

```anchor activity
/-- Processes `n` files, one after another. The heartbeat timeout makes the
Worker send heartbeats often enough to hear of a cancellation within seconds. -/
def processFilesDef : Activity.Definition Nat Nat :=
  { name := "process_files", input := .json Nat, output := .json Nat
    options := { startToCloseMs := 60 * 60 * 1000, heartbeatTimeoutMs := some 5000 } }

/-- Heartbeats after each file, and stops with a cancellation once it is asked
to. -/
def processFiles : Activity := processFilesDef.implWith fun ctx n => do
  for i in [0:n] do
    ctx.heartbeat #[Payload.ofValue i]   -- progress, and the way to hear of a cancellation
    ctx.checkCancelled                   -- throws a cancellation once asked to stop
    IO.sleep 1000                        -- process file `i`
  return n
```

`ctx.checkCancelled` ends the Activity with a cancellation once it has been
asked to stop; an Activity that ends with a cancellation after the request
is reported as cancelled. `ctx.isCancelled` only asks, and `ctx.cancelReason`
gives the reason: `CANCELLED` for a cancel request, or `TIMED_OUT`,
`WORKER_SHUTDOWN` and others when the attempt is stopped for another reason.
The Worker also cancels the Activity's Lean task, which `IO.checkCanceled`
reports. An Activity that does not heartbeat runs to its end; what it
reports then counts only if the Workflow waits for it (`.waitCompleted`).

The Worker does not send every heartbeat to the Temporal Service at once: it
sends them at intervals of about 0.8 times the heartbeat timeout. A shorter
heartbeat timeout means an earlier cancellation. See Temporal's
[Heartbeat timeout](https://docs.temporal.io/encyclopedia/detecting-activity-failures#heartbeat-timeout).

A local Activity (`Wf.executeLocalActivity`) learns of a cancellation
without heartbeats, through the same context; one that waits for its next
attempt is cancelled at once.

## Race against a deadline

Timers are Futures, so `Wf.first` puts a deadline on an Activity: the first
Future to resolve wins, and the others are cancelled:

```anchor first
def deadlineDef : Workflow.Definition (Nat × Nat) (Option Nat) :=
  { name := "batch-with-deadline", input := .json (Nat × Nat), output := .json (Option Nat) }

/-- The batch against a deadline: whichever ends first wins, and `Wf.first`
cancels the other. `none` if the deadline came first. -/
def deadlineBody : Nat × Nat → Wf (Option Nat)
  | (n, deadlineMs) => do
    let work ← Wf.startActivity processFilesDef n
    let deadline ← Wf.startTimer deadlineMs
    let (_, r) ← Wf.first [work.map some, deadline.map fun _ => none]
    match r with
    | .ok r => return r
    | .error f => Wf.throw f

def withDeadline : Workflow := deadlineDef.impl deadlineBody
```

`Wf.race` waits the same way but leaves the others running.

# Cancel a Child Workflow

A Child Workflow is cancelled like an Activity: by `Future.cancel`, by
`Wf.first`, or by a cancel request to its parent. The child gets a cancel
request of its own and decides how to end, as above. `ChildOptions.cancellation`
says what the parent waits for:

* `.waitCompleted` (default): until the child has closed.
* `.waitRequested`: until the Temporal Service has accepted the cancel
  request.
* `.tryCancel`: nothing; the child is asked to cancel, and the call resolves
  as cancelled at once.
* `.abandon`: nothing; the child is not told and runs on.

When the parent closes, its Child Workflows that are still running are
terminated, Temporal's default parent close policy.

# Terminate a Workflow Execution

`h.terminate` ends the Workflow at once; none of its code runs any more, no
cleanup included, and `h.result` gives a failure of kind `.terminated` (see
{ref "temporal-client"}[Temporal Client]). The CLI's
`temporal workflow terminate` does the same. Use it for a Workflow that
cannot end by itself, such as one whose code is stuck on a bug.

# Reset a Workflow Execution

A reset terminates the current run and starts a new one from a point in its
Event History, for example to let a Workflow continue after a fix to code
that made it fail. The Lean Client does not offer it; use the Temporal UI or
the CLI:

```
temporal workflow reset --workflow-id batch-7 --type LastWorkflowTask --reason "fixed the bug"
```

See the CLI's
[`temporal workflow reset`](https://docs.temporal.io/cli/command-reference/workflow).

# Test cancellation

In the test harness of {ref "test-without-server"}[Test without a server],
the message `.cancel` is a cancel request at the given time:

```anchor testDefault
/-- A cancel request an hour after the start. -/
def reminderCancelled : Result :=
  runDef reminderDef reminder "Ada" (messages := [(60 * 60 * 1000, .cancel)])

#guard reminderCancelled.ending.text == "cancelled"
-- The timer is cancelled, and the Workflow closes as Canceled, in one Workflow Task.
#guard reminderCancelled.commands ==
  [["timer 1: 86400000 ms"], ["cancel timer 1", "cancel workflow"]]
```

```anchor testCleanup
/-- The batch takes ten seconds; the cancel request comes after three. -/
def batchCancelled : Result :=
  runDef batchDef batch 10
    [processFilesDef.stub id (afterMs := 10000), removePartialOutputDef.stub fun _ => ()]
    (messages := [(3000, .cancel)])

#guard batchCancelled.ending.text == "cancelled"
-- The cleanup Activity starts when the request arrives.
#guard batchCancelled.callTexts ==
  ["activity process_files(10) (operation 1, at 0 ms)",
   "activity remove_partial_output(10) (operation 2, at 3000 ms)"]
```

```anchor testFirst
/-- Ten seconds of work against a five-second deadline. -/
def tooSlow : Result :=
  runDef deadlineDef withDeadline (10, 5000) [processFilesDef.stub id (afterMs := 10000)]

#guard (tooSlow.output deadlineDef.output).toOption == some none
-- The timer fires first, and the Activity is cancelled.
#guard tooSlow.commands.getLast? == some ["cancel activity 1", "complete null"]
```

The harness simplifies one thing: a cancelled Activity, local Activity or
Child Workflow resolves as cancelled at once, whatever its `cancellation`
option, as if the Activity had stopped right away. How an Activity reacts to
a cancellation, and what `.waitCompleted` waits for, the integration test
checks against a dev server.

# Not supported yet

* A cancellation scope that cancels a group of operations at once; cancel
  each with `Future.cancel`, or race them with `Wf.first`.
* Cancelling another Workflow from a Workflow (an external Workflow handle);
  a Client in an Activity can.
* Setting a Child Workflow's parent close policy; children are terminated
  when the parent closes.
* Resetting a Workflow from the Lean Client.
