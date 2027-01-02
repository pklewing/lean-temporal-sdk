import VersoManual

open Verso.Genre Manual
open Verso.Code.External

set_option verso.exampleProject "examples"
set_option verso.exampleModule "GuideExamples.Activities"

#doc (Manual) "Activity basics" =>
%%%
tag := "activity-basics"
file := "basics"
htmlSplit := .never
%%%

# Develop a basic Activity

One of the primary things that Workflows do is orchestrate the execution of
Activities. An Activity is ordinary `IO` code that can do anything: call a
service, query a database, write a file. Temporal retries an Activity that
fails, and records its result in the Workflow's Event History, so a Workflow
that is replayed does not run its Activities again. See Temporal's
[Activity Definition](https://docs.temporal.io/activity-definition).

In Lean, an Activity has two parts:

* a _definition_, `Activity.Definition In Out`: the Activity Type's name, the
  codecs that encode its input and result, and default options for the
  Workflows that call it. Workflows need only the definition;
* an _implementation_, `Activity`: the `IO` code, which the Worker registers
  and runs.

Keeping them apart lets a Workflow call an Activity that another Worker, even
one written in another SDK, implements.

# Define Activity parameters

An Activity takes one input value and returns one result, each encoded as a
Temporal payload by its codec. Pass a structure, so that fields can be added
later without changing every caller:

```anchor params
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
```

`Lean.ToJson` and `Lean.FromJson` give the JSON that the `temporal` CLI and
the other SDKs read and write. `JsonRoundTrip` proves that decoding gives back
what was encoded, and `JsonDefaults` lets callers leave out fields that have a
default (`Codec.jsonDefaults`); see {ref "prove-a-property"}[Prove a property].

The definition names the Activity Type and picks the codecs:

```anchor definition
/-- The definition: the activity type's name, the codecs of its input and
result, and default options for callers. -/
def shipDef : Activity.Definition ShipmentRequest Shipment :=
  { name := "ship_order", input := .jsonDefaults ShipmentRequest, output := .json Shipment,
    options := { startToCloseMs := 30000, retry := { maximumAttempts := some 5 } } }
```

Payloads are stored in the Event History, and Temporal limits their size (2
MB per payload by default). Pass references, such as a storage key, to large
data instead of the data itself.

The codecs `Codec.json`, `Codec.jsonDefaults`, `Codec.null` (no value),
`Codec.bytes` (raw bytes) and `Codec.protobuf` write the encodings of the
other SDKs' default data converter, so a Lean Workflow can call a Python or
TypeScript Activity and the other way round.

# Define Activity return values

The implementation returns the result, or fails. `Activity.Definition.impl`
takes `IO` code; an `IO` error fails the attempt with a retryable failure of
type `IOError`. `implExcept` takes code whose errors are Temporal
`Failure`s, so it can choose the failure's type and whether it is retried:

```anchor impl
/-- The implementation: `IO` code whose errors are `Failure`s. A
non-retryable failure is not retried, whatever the retry policy says. -/
def ship : Activity := shipDef.implExcept fun req => do
  if req.items.isEmpty then
    throw (.application s!"order {req.orderId} has no items" "EmptyOrder" (nonRetryable := true))
  -- Any `IO` code can run here: call a service, write a file.
  let trackingId := s!"{if req.express then "X" else "S"}-{req.orderId}"
  return { trackingId, items := req.items.length }
```

A failure reaches the calling Workflow as an Activity failure, with the
application failure as its cause, its type and its details intact, also
across SDKs. A retry policy can name failure types that are never retried
(`RetryPolicy.nonRetryableErrorTypes`). See
{ref "failure-handling"}[Failure handling].

# Use the Activity context

`implWith` gives the code the Activity's context: its type, id, attempt and
Workflow id, the details of its last heartbeat, and the means to heartbeat.
A long Activity heartbeats to report progress, and learns through its
heartbeats that it was cancelled:

```anchor heartbeat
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
```

With a heartbeat timeout, an attempt that stops heartbeating counts as failed
and is retried; the next attempt finds the last details in
`ctx.heartbeatDetails` and can continue from there. See
{ref "cancellation"}[Cancellation] for how an Activity stops when it is
cancelled.

# Customize your Activity Type

The Activity Type is the definition's `name`, here `ship_order`. Workflows
schedule Activities by this name, and Workers find the implementation by it,
so it is the name to use from other SDKs. There is no default derived from
the Lean name: renaming the Lean definition changes nothing on the wire, and
changing `name` is a change that running Workflows notice.
