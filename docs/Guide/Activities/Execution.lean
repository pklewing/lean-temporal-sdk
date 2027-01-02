import VersoManual

open Verso.Genre Manual
open Verso.Code.External

set_option verso.exampleProject "examples"
set_option verso.exampleModule "GuideExamples.Activities"

#doc (Manual) "Activity execution" =>
%%%
tag := "activity-execution"
file := "execution"
htmlSplit := .never
%%%

# Start an Activity Execution

Calls to run an Activity are made from Workflow code. `Wf.executeActivity`
schedules the Activity: the Worker sends a `ScheduleActivityTask` command,
and the Event History records the Activity as scheduled, started and closed.
The Workflow continues with the result once the Activity has completed. See
Temporal's [Activity Execution](https://docs.temporal.io/activity-execution).

```anchor execute
/-- Calls the activity and waits for its result; a failure of the activity
(after its retries) fails the workflow. -/
def shipBody (req : ShipmentRequest) : Wf Shipment :=
  Wf.executeActivity shipDef req
```

The call is typed by the definition: the input is encoded with its input
codec, and the result decoded with its output codec. A result that does not
decode fails the Workflow with a `DecodeError`.

# Set the Activity timeouts and retries

Each call has `ActivityOptions`, from the definition unless the call passes
its own:

* `startToCloseMs`: the maximum time of one attempt, in milliseconds
  (default 60 seconds). An attempt that takes longer fails with a timeout and
  is retried.
* `retry`: the retry policy. Unset fields take the server's defaults: one
  second before the first retry, doubling up to 100 seconds, and no limit on
  attempts.
* `heartbeatTimeoutMs`: the longest time between two heartbeats of a running
  attempt.
* `taskQueue`: the Task Queue of the Worker that runs the Activity, if not the
  Workflow's own.
* `cancellation`: what cancelling the call waits for; see
  {ref "cancellation"}[Cancellation].

```anchor options
/-- Options for one call, overriding the definition's defaults. -/
def shipFast (req : ShipmentRequest) : Wf Shipment :=
  Wf.executeActivity shipDef req
    { shipDef.options with startToCloseMs := 5000, retry := { maximumAttempts := some 2 } }
```

Schedule-to-close and schedule-to-start timeouts are not supported yet; limit
the attempts with the retry policy instead; see
{ref "failure-handling"}[Failure handling]. See Temporal's
[Activity timeouts](https://docs.temporal.io/encyclopedia/detecting-activity-failures).

# Get the results of an Activity Execution

`Wf.executeActivity` fails the Workflow with the Activity's failure once its
retries are exhausted. `Wf.tryExecuteActivity` returns the result or the
failure as an `Except`, for the Workflow to handle:

```anchor try
/-- `tryExecuteActivity` returns the failure instead, for the workflow to
decide. -/
def shipOrNote (req : ShipmentRequest) : Wf String := do
  match ← Wf.tryExecuteActivity shipDef req with
  | .ok s => return s.trackingId
  | .error f => return s!"not shipped: {f.text}"
```

To run Activities at the same time, start them without waiting:
`Wf.startActivity` returns a `Future`, and `Future.await`, `Wf.both`,
`Wf.all`, `Wf.race` and `Wf.first` wait for one, two, all or the first of
them. The Workflow stays one sequential program; the Activities run in
parallel on the Workers.

```anchor parallel
/-- Two activities at once: `startActivity` returns a `Future` without
waiting, and `Wf.both` waits for both. -/
def shipBoth (a b : ShipmentRequest) : Wf (List String) := do
  let fa ← Wf.startActivity shipDef a
  let fb ← Wf.startActivity shipDef b
  let (ra, rb) ← Wf.both fa fb
  return [ra, rb].map fun r => match r with
    | .ok s => s.trackingId
    | .error f => f.text
```

`Wf.executeAll` runs one Activity for a list of inputs at once. Timers are
Futures too (`Wf.startTimer`), so `Wf.race` can put a deadline on an
Activity, and `Wf.first` cancels the ones that lose (see
{ref "cancellation"}[Cancellation]).

A short Activity can also run as a _local Activity_, in the Worker that runs
the Workflow and without a round trip through the server:
`Wf.executeLocalActivity` takes the same definition. The README's
[feature tour](https://github.com/pklewing/lean-temporal-sdk#local-activities)
shows it.
