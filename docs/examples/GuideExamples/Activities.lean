import HelloTemporal

/-!
The examples of the guide's pages "Activity basics" and "Activity
execution". Compiled with the guide; the `#guard` lines run the workflows
through the test harness when this module is compiled.
-/

open Temporal

namespace GuideExamples.Activities

-- ANCHOR: params
/-- One structure as the input: fields can be added later without changing
the activity's signature. -/
structure ShipmentRequest where
  orderId : String
  items : List String
  express : Bool := false
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, JsonDefaults

structure Shipment where
  trackingId : String
  items : Nat
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, BEq
-- ANCHOR_END: params

-- ANCHOR: definition
/-- The definition: the activity type's name, the codecs of its input and
result, and default options for callers. -/
def shipDef : Activity.Definition ShipmentRequest Shipment :=
  { name := "ship_order", input := .jsonDefaults ShipmentRequest, output := .json Shipment,
    options := { startToCloseMs := 30000, retry := { maximumAttempts := some 5 } } }
-- ANCHOR_END: definition

-- ANCHOR: impl
/-- The implementation: `IO` code whose errors are `Failure`s. A
non-retryable failure is not retried, whatever the retry policy says. -/
def ship : Activity := shipDef.implExcept fun req => do
  if req.items.isEmpty then
    throw (.application s!"order {req.orderId} has no items" "EmptyOrder" (nonRetryable := true))
  -- Any `IO` code can run here: call a service, write a file.
  let trackingId := s!"{if req.express then "X" else "S"}-{req.orderId}"
  return { trackingId, items := req.items.length }
-- ANCHOR_END: impl

-- ANCHOR: heartbeat
def importRowsDef : Activity.Definition Nat Nat :=
  { name := "import_rows", input := .json Nat, output := .json Nat,
    options := { startToCloseMs := 600000, heartbeatTimeoutMs := some 10000 } }

/-- A long activity reports progress with heartbeats, and through them learns
that it was cancelled. -/
def importRows : Activity := importRowsDef.implWith fun ctx rows => do
  for row in [0:rows] do
    ctx.heartbeat #[Payload.ofValue row]   -- progress, kept for the next attempt
    ctx.checkCancelled                     -- stops here once cancelled
    IO.sleep 10
  return rows
-- ANCHOR_END: heartbeat

-- ANCHOR: execute
/-- Calls the activity and waits for its result; a failure of the activity
(after its retries) fails the workflow. -/
def shipBody (req : ShipmentRequest) : Wf Shipment :=
  Wf.executeActivity shipDef req
-- ANCHOR_END: execute

-- ANCHOR: options
/-- Options for one call, overriding the definition's defaults. -/
def shipFast (req : ShipmentRequest) : Wf Shipment :=
  Wf.executeActivity shipDef req
    { shipDef.options with startToCloseMs := 5000, retry := { maximumAttempts := some 2 } }
-- ANCHOR_END: options

-- ANCHOR: try
/-- `tryExecuteActivity` returns the failure instead, for the workflow to
decide. -/
def shipOrNote (req : ShipmentRequest) : Wf String := do
  match ← Wf.tryExecuteActivity shipDef req with
  | .ok s => return s.trackingId
  | .error f => return s!"not shipped: {f.text}"
-- ANCHOR_END: try

-- ANCHOR: parallel
/-- Two activities at once: `startActivity` returns a `Future` without
waiting, and `Wf.both` waits for both. -/
def shipBoth (a b : ShipmentRequest) : Wf (List String) := do
  let fa ← Wf.startActivity shipDef a
  let fb ← Wf.startActivity shipDef b
  let (ra, rb) ← Wf.both fa fb
  return [ra, rb].map fun r => match r with
    | .ok s => s.trackingId
    | .error f => f.text
-- ANCHOR_END: parallel

end GuideExamples.Activities
