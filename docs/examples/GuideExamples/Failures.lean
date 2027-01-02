import HelloTemporal
import Temporal.Testing

/-!
The examples of the guide's page "Failure handling": an Activity that fails
with a typed failure, retry policies and timeouts, a Workflow that handles
the failure, and a Client that reads how a Workflow failed. Compiled with the
guide; the `#guard` lines run the Workflow through the test harness when this
module is compiled.
-/

open Temporal Testing

namespace GuideExamples.Failures

-- ANCHOR: activityFailure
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
-- ANCHOR_END: activityFailure

-- ANCHOR: retryPolicy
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
-- ANCHOR_END: retryPolicy

-- ANCHOR: timedOut
/-- Whether an Activity failed because it timed out: the Activity failure's
cause is then a timeout failure, with the timeout's type. -/
def timedOut (f : Failure) : Bool :=
  match f.cause with
  | some { info := .timeout _, .. } => true
  | _ => false
-- ANCHOR_END: timedOut

-- ANCHOR: handle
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
-- ANCHOR_END: handle

-- ANCHOR: workflowRetry
/-- Starts the Workflow with a retry policy: a failed run is retried up to
two times, unless it failed with a `SoldOut` failure. -/
def startReservation (client : Client) (item : String) : IO (WorkflowHandle Nat) :=
  client.start reserveItemDef item
    { id := s!"reserve-{item}", taskQueue := "hello-temporal"
      retry := some { maximumAttempts := some 3, nonRetryableErrorTypes := #["SoldOut"] } }
-- ANCHOR_END: workflowRetry

-- ANCHOR: clientResult
/-- How the Workflow ended, as a Client sees it: the Workflow's own failure,
whose cause chain holds the Activity's. -/
def printReservation (h : WorkflowHandle Nat) : IO Unit := do
  match ← h.result with
  | .ok left => IO.println s!"reserved, {left} left"
  | .error f => match f.applicationCause? with
    | some { info := .application "SoldOut" .., msg, .. } => IO.println s!"sold out: {msg}"
    | _ => IO.eprintln s!"reservation failed: {f}"
-- ANCHOR_END: clientResult

-- ANCHOR: test
/-- The stub fails as the Activity does; the harness wraps the failure in an
Activity failure, as the server does. -/
def soldOut : Result :=
  runDef reserveItemDef reserveItem "widget"
    [reserveDef.stubExcept fun item => .error (.application s!"{item} is out of stock" "OutOfStock"
      (nonRetryable := true) (details := #[Payload.ofString item, Payload.ofValue (0 : Nat)]))]

#guard soldOut.ending.text == "failed: SoldOut: widget is sold out (0 left)"
-- ANCHOR_END: test

-- ANCHOR: testTimeout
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
-- ANCHOR_END: testTimeout

end GuideExamples.Failures
