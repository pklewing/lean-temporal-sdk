import VersoManual

open Verso.Genre Manual
open Verso.Code.External

set_option verso.exampleProject "examples"
set_option verso.exampleModule "GuideExamples.Failures"

#doc (Manual) "Failure handling" =>
%%%
tag := "failure-handling"
file := "failure-handling"
htmlSplit := .never
%%%

Activities fail, time out and are retried; Workflows fail; and the failures
travel between them, to Clients and to other SDKs. Temporal passes every
error as a structured _Failure_ with a message, a kind and a cause, and every
SDK maps its own errors to and from that shape. In Lean, a failure is a
value of type `Temporal.Failure`: code that can fail returns it as an
`Except.error`, or ends with it. See Temporal's
[Temporal Failures](https://docs.temporal.io/references/failures) and
[Detecting Activity failures](https://docs.temporal.io/encyclopedia/detecting-activity-failures).

# The Failure type

A `Failure` has a message (`msg`), a kind with the kind's fields (`info`),
and the failure that caused it (`cause`). It also records the SDK it came
from (`source`, `"LeanSDK"` for Lean code) and a stack trace, if that SDK
sent one. The kinds are:

* `.application type nonRetryable details`: an error raised by Workflow or
  Activity code. `type` names the error, as an exception class does in other
  SDKs; a non-retryable failure is not retried, whatever the retry policy
  says; `details` are payloads that go with it.
* `.activity`: an Activity failed; the cause says why (its own error, a
  timeout, a cancellation).
* `.childWorkflow`: a Child Workflow failed; the cause says why.
* `.timeout timeoutType`: a timeout expired.
* `.canceled details`: the operation was cancelled (see
  {ref "cancellation"}[Cancellation]).
* `.terminated`: the Workflow was terminated.
* `.server nonRetryable`: the Temporal Service failed the operation.
* `.other`: a kind this SDK does not model, such as a Nexus failure.

`Failure.text` (also `toString`) gives the message followed by the causes',
each with its type: `Activity task failed: OutOfStock: widget is out of
stock`. `Failure.applicationCause?` finds the application failure in the
cause chain, the error that someone's code raised, under the Activity or
Child Workflow failure that wraps it. `Failure.isCanceled` says whether the
failure is a cancellation or wraps one, and `Failure.nonRetryable` whether
Temporal must not retry it.

A `Failure` holds nothing that is lost on the way to the wire type and back:
`Failure.ofProto_toProto` in `Temporal.Failure` proves it, causes included.

# Raise a failure from an Activity

An Activity implemented with `Activity.Definition.impl` runs `IO` code: an
`IO` error fails the attempt with a retryable failure of type `IOError`. With
`implExcept` (or `implWith`, which also gets the Activity's context), the
code's errors are `Failure`s, so it chooses the type, the details and whether
the failure is retried:

```anchor activityFailure
/-- Reserves an item in the inventory; its result is the number of items
left. -/
def reserveDef : Activity.Definition String Nat :=
  { name := "reserve", input := .json String, output := .json Nat }

/-- A failure with a type, details and `nonRetryable`: an item that is out of
stock stays out of stock, so retrying cannot help. -/
def reserve : Activity := reserveDef.implExcept fun item => do
  -- A call to the inventory service goes here; this one has no widgets.
  if item == "widget" then
    throw (.application s!"{item} is out of stock" "OutOfStock" (nonRetryable := true)
      (details := #[Payload.ofString item, Payload.ofValue (0 : Nat)]))
  return 41
```

Mark a failure non-retryable when another attempt cannot succeed, such as
for invalid input or a declined card. Input that does not decode fails with
a non-retryable `DecodeError` on its own, and an Activity Type that the
Worker does not know with a retryable `NotFoundError`, since another Worker
may know it.

# Set Activity retries and timeouts

Temporal retries a failed Activity attempt by the call's _retry policy_,
until an attempt succeeds, the failure is non-retryable, or the policy allows
no more attempts. The policy is part of the `ActivityOptions`, given by the
definition or by the call (see
{ref "activity-execution"}[Activity execution]):

```anchor retryPolicy
/-- Charges a card. Each attempt may take 30 seconds; a failed attempt is
retried after 2, 4, 8, … seconds, at most one minute apart, and after ten
attempts in all the Activity fails. A `CardDeclined` failure is not retried. -/
def chargeDef : Activity.Definition Nat String :=
  { name := "charge", input := .json Nat, output := .json String
    options := {
      startToCloseMs := 30000
      retry := {
        initialIntervalMs := some 2000
        backoffCoefficient := some 2.0
        maximumIntervalMs := some 60000
        maximumAttempts := some 10
        nonRetryableErrorTypes := #["CardDeclined"] } } }
```

The fields of `RetryPolicy`, each optional:

* `initialIntervalMs`: the wait before the first retry (default 1 second).
* `backoffCoefficient`: how much each wait grows over the one before
  (default 2).
* `maximumIntervalMs`: the longest wait (default 100 times the initial
  interval).
* `maximumAttempts`: attempts in all, the first included (default: no limit);
  `some 1` means no retries.
* `nonRetryableErrorTypes`: application failure types that are never
  retried, as if raised non-retryable.

Two timeouts end an attempt that does not finish: `startToCloseMs`, the
longest time one attempt may take (default 60 seconds), and
`heartbeatTimeoutMs`, the longest time between two heartbeats of a running
attempt (default: none). An attempt that times out fails with a timeout
failure and is retried like any other failed attempt. Set
`startToCloseMs` a little above the longest time an attempt should take;
Temporal relies on it to notice a Worker that crashed during an attempt.
A long Activity also sets a heartbeat timeout, so that a crashed attempt is
noticed early, and heartbeats (see
{ref "activity-basics"}[Activity basics]); its last heartbeat's details
reach the next attempt.

# Handle an Activity failure in a Workflow

`Wf.executeActivity` fails the Workflow with the Activity's failure once the
retry policy gives up. `Wf.tryExecuteActivity` returns it as an
`Except.error` instead, for the Workflow to decide. The failure the Workflow
sees is an Activity failure (`.activity`, with the Activity Type and id),
whose cause is the failure of the last attempt: the application failure the
Activity raised, or a timeout failure. This Workflow tells them apart:

```anchor timedOut
/-- Whether an Activity failed because it timed out: the Activity failure's
cause is then a timeout failure, with the timeout's type. -/
def timedOut (f : Failure) : Bool :=
  match f.cause with
  | some { info := .timeout _, .. } => true
  | _ => false
```

```anchor handle
def reserveItemDef : Workflow.Definition String Nat :=
  { name := "reserve-item", input := .json String, output := .json Nat }

/-- Reserves an item, and tells a sold-out item and an inventory that does
not answer apart from other failures. -/
def reserveItemBody (item : String) : Wf Nat := do
  match ← Wf.tryExecuteActivity reserveDef item with
  | .ok left => return left
  | .error f =>
    if timedOut f then
      Wf.failWith s!"the inventory did not answer for {item}" "InventoryUnavailable"
    else match f.applicationCause? with
      | some { info := .application "OutOfStock" _ details, .. } =>
        -- The details are payloads; decode them with their types.
        let left : Nat := (details[1]?.bind fun p => (p.toValue : Except String Nat).toOption).getD 0
        Wf.failWith s!"{item} is sold out ({left} left)" "SoldOut" (nonRetryable := true)
      | _ => Wf.throw f

def reserveItem : Workflow := reserveItemDef.impl reserveItemBody
```

Matching on the type is how other SDKs catch an exception class. A
Workflow can also compensate here, running other Activities to undo what
earlier ones did, before it fails or completes.

Local Activities (`Wf.tryExecuteLocalActivity`) fail in the same shape, and
so do Child Workflows (`Future.await` on `Wf.startChild`), whose failure is
a Child Workflow failure (`.childWorkflow`) with the child's own failure as
its cause.

# Fail a Workflow

A Workflow fails when its body ends with a failure: `Wf.failWith msg type`
raises an application failure, `Wf.throw f` ends with a failure the body
already has, such as an Activity's, and `Wf.executeActivity` ends with the
Activity's failure when the body does not handle it. The Workflow Execution
then closes as Failed, with that failure.

A Workflow is not retried by default. A Client can start it with a retry
policy for the whole Workflow; a non-retryable failure, or one whose type the
policy lists, is not retried:

```anchor workflowRetry
/-- Starts the Workflow with a retry policy: a failed run is retried up to
two times, unless it failed with a `SoldOut` failure. -/
def startReservation (client : Client) (item : String) : IO (WorkflowHandle Nat) :=
  client.start reserveItemDef item
    { id := s!"reserve-{item}", taskQueue := "hello-temporal"
      retry := some { maximumAttempts := some 3, nonRetryableErrorTypes := #["SoldOut"] } }
```

Each retry is a new run of the Workflow from the start. The Workflow's own
timeouts (`executionTimeoutMs`, `runTimeoutMs`) are set by the Client too;
see {ref "temporal-client"}[Temporal Client].

A Client gets the failure from `h.result`, and a parent Workflow from the
child's Future. It is the failure the Workflow ended with, so the
Activity's failure is in its cause chain when the Workflow ended with it:

```anchor clientResult
/-- How the Workflow ended, as a Client sees it: the Workflow's own failure,
whose cause chain holds the Activity's. -/
def printReservation (h : WorkflowHandle Nat) : IO Unit := do
  match ← h.result with
  | .ok left => IO.println s!"reserved, {left} left"
  | .error f => match f.applicationCause? with
    | some { info := .application "SoldOut" .., msg, .. } => IO.println s!"sold out: {msg}"
    | _ => IO.eprintln s!"reservation failed: {f}"
```

## Workflow Task failures

A failure of the Workflow differs from a failure of a _Workflow Task_, one
step of the Worker's work on it. A Workflow Task fails when the Worker cannot
process it: the Workflow's code no longer matches its Event History (see
{ref "replay-tests"}[Replay tests]), the Workflow Type is not registered, or
a payload codec cannot decode a payload. Temporal retries a failed Workflow
Task and the Workflow keeps running, so a deployment with the fix lets it
continue where it stopped. Workflow code raises no exceptions that could fail
a Workflow Task instead of the Workflow: a `Wf` program ends only by
completing, failing, or continuing as new.

# Failures across SDKs

Failures keep their shape between SDKs. A Python Activity that raises
`ApplicationError("bad input", type="ValueError", non_retryable=True)`
reaches a Lean Workflow as an application failure with type `ValueError`,
`nonRetryable` set, its details and Python's stack trace. A Python exception of another class, such as `RuntimeError`,
arrives as a retryable application failure whose type is the class's name.
The other way round, a Lean Activity's or Child Workflow's failure reaches a
Python Workflow as an `ActivityError` or `ChildWorkflowError` whose cause is
an `ApplicationError` with the Lean failure's type, retryability and details.
The SDK's integration test checks both directions against the Python SDK.

SDKs that encrypt payloads can also move the message and stack trace of a
failure into its encoded attributes (`encode_common_attributes` in other
SDKs). The Lean SDK reads such failures back when the attributes are plain
JSON, after the payload codecs have decoded them.

# Test failure handling

In the test harness of {ref "test-without-server"}[Test without a server],
a stub made with `stubExcept` fails as the Activity would, with the failure
of its last attempt; the harness wraps it in an Activity failure, as the
server does:

```anchor test
/-- The stub fails as the Activity does; the harness wraps the failure in an
Activity failure, as the server does. -/
def soldOut : Result :=
  runDef reserveItemDef reserveItem "widget"
    [reserveDef.stubExcept fun item => .error (.application s!"{item} is out of stock" "OutOfStock"
      (nonRetryable := true) (details := #[Payload.ofString item, Payload.ofValue (0 : Nat)]))]

#guard soldOut.ending.text == "failed: SoldOut: widget is sold out (0 left)"
```

A stub can fail with a timeout failure too, and a failure that the Workflow
does not handle ends it:

```anchor testTimeout
/-- The Activity's last attempt timed out. -/
def noAnswer : Result :=
  runDef reserveItemDef reserveItem "tea"
    [reserveDef.stubExcept fun _ =>
      .error { msg := "activity StartToClose timeout", info := .timeout .TIMEOUT_TYPE_START_TO_CLOSE }]

#guard noAnswer.ending.text == "failed: InventoryUnavailable: the inventory did not answer for tea"

/-- Any other failure fails the Workflow with the Activity's failure. -/
def otherFailure : Result :=
  runDef reserveItemDef reserveItem "tea"
    [reserveDef.stubExcept fun _ => .error (.application "connection refused" "IOError")]

#guard otherFailure.ending.text == "failed: Activity task failed: IOError: connection refused"
```

The harness does not retry: a stub's answer is the outcome after all
attempts. Retry policies, timeouts and heartbeats are Temporal's work, which
the integration test checks against a dev server.

# Not supported yet

* Schedule-to-close and schedule-to-start timeouts of an Activity (local
  Activities have `scheduleToCloseMs`); limit the attempts with the retry
  policy instead.
* A failure that sets the delay before the next retry (`next_retry_delay`
  in other SDKs), and failure categories such as _benign_.
* The last heartbeat's details in a heartbeat timeout failure: the
  `.timeout` kind carries only the timeout's type.
* Configuring which failures of the Workflow's code fail the Workflow Task
  instead of the Workflow (`failure_exception_types` in other SDKs); a Lean
  Workflow always fails the Workflow.
