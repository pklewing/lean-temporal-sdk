import VersoManual

open Verso.Genre Manual
open Verso.Code.External

set_option verso.exampleProject "examples"
set_option verso.exampleModule "GuideExamples.MessagePassing"

#doc (Manual) "Workflow message passing" =>
%%%
tag := "message-passing"
file := "message-passing"
htmlSplit := .never
%%%

A running Workflow can receive messages, like a small stateful service:

* a _Query_ reads the Workflow's state and answers; it changes nothing;
* a _Signal_ changes the state and answers nothing; the sender does not wait
  for the Workflow to handle it;
* an _Update_ changes the state and answers with a result; the sender waits
  for it, and a _validator_ can reject it before it changes anything.

Clients send them, from Lean, from another SDK or from the `temporal` CLI.
See Temporal's
[Workflow message passing](https://docs.temporal.io/encyclopedia/workflow-message-passing).

# Write message handlers

In Lean, the Workflow's state is a value of a type of your own, and each
handler is a pure function of it. A Workflow with state has a body of type
`StWf σ α` instead of `Wf α`; see
{ref "workflow-basics"}[Access Workflow state].

Each message has a _definition_, like a Workflow or an Activity: its name and
the codecs of its input and result. The Workflow's handlers and the Clients
that send the message use the same definition, so both sides agree on the
name and the types. The name is what other SDKs and the CLI send, so pick
one that they can spell.

```anchor definitions
/-- The Workflow's state: what the handlers read and change. -/
structure Order where
  items : List String := []
  approved : Bool := false

/-- A Signal: its name and the codec of its input. -/
def addItem : Signal.Definition String := { name := "add_item", input := .json String }

/-- A Query: its name and the codecs of its input and answer. -/
def itemsQuery : Query.Definition Unit (List String) :=
  { name := "items", input := .ignore, output := .json (List String) }

/-- An Update: its name and the codecs of its input and result. -/
def approve : Update.Definition Unit Nat := { name := "approve", input := .ignore, output := .json Nat }

/-- The Workflow: no input, a greeting for each item as its result. -/
def orderDef : Workflow.Definition Unit String :=
  { name := "order", input := .ignore, output := .json String }
```

As for Workflows, pass a structure as the input of a message that may get
more fields later; `Codec.ignore` is for messages without input.

## Query handlers

`Query.Definition.handle` turns a function from the state and the Query's
input to the answer into a handler. Its type gives it no way to change the
state, so a Query cannot change the Workflow, whatever the handler does:

```anchor queryHandler
/-- Answers from the state; it cannot change it. -/
def onItems : String × QueryHandler Order :=
  itemsQuery.handle fun s _ => s.items
```

A Query is answered at once, also while the body waits for an Activity or a
timer, and adds no event to the Workflow's history.

## Signal handlers

`Signal.Definition.handle` takes a function from the state and the Signal's
input to the new state:

```anchor signalHandler
/-- Gives the new state. -/
def onAddItem : String × SignalHandler Order :=
  addItem.handle fun s item => { s with items := s.items ++ [item] }
```

A Signal whose input does not decode, or that has no handler, is dropped: the
state stays as it was, and the test harness lists it in
`Result.droppedSignals`.

## Update handlers and validators

`Update.Definition.handle` takes a function from the state and the Update's
input to the new state and the result, and an optional validator, which
accepts the Update (`.ok ()`) or rejects it with a reason:

```anchor updateHandler
/-- Gives the new state and the Update's result; the validator rejects the
Update before it changes anything. -/
def onApprove : String × UpdateHandler Order :=
  approve.handle (fun s _ => ({ s with approved := true }, s.items.length))
    (validate := fun s _ =>
      if s.items.isEmpty then .error "the order has no items"
      else if s.approved then .error "the order is already approved"
      else .ok ())
```

A rejected Update leaves the Workflow as it was, and adds nothing to its
history; the sender gets the reason as a `Failure`. This is proved for the
interpreter that runs the Workflow (`applyUpdate_rejected` in
`Temporal.MachineTheorems`). An Update whose input does not decode is
rejected the same way. Without a validator, every Update is accepted.

## Register the handlers

`Workflow.Definition.implWith` takes the initial state, the handlers by
message name and the body:

```anchor workflow
/-- The handlers, by message name. -/
def orderHandlers : Handlers Order :=
  { signals := [onAddItem], queries := [onItems], updates := [onApprove] }

/-- Waits until an Update approves the order, then greets every item. -/
def orderBody (_ : Unit) : StWf Order String := do
  Wf.waitUntil (·.approved)
  let s ← Wf.get
  let greetings ← Wf.executeAll composeGreetingDef s.items
  return String.intercalate " " greetings

/-- The initial state, the handlers and the body. -/
def order : Workflow := orderDef.implWith {} orderHandlers orderBody
```

The handlers are part of the Workflow from its start, so no message arrives
before its handler exists.

# Send messages

A Client sends messages through a `WorkflowHandle`, from `client.start` or
from `client.handle` with a Workflow Id (see
{ref "temporal-client"}[Temporal Client]). The calls are typed by the same
definitions as the handlers:

```anchor startOrder
/-- Starts an order; it waits for items and an approval. -/
def startOrder (client : Client) (orderId : String) : IO (WorkflowHandle String) :=
  client.start orderDef () { id := s!"order-{orderId}", taskQueue := "hello-temporal" }
```

Messages go to the Workflow's latest run, so a Workflow that continued as
new still gets them.

## Send a Query

`h.query` asks the Workflow and decodes the answer. A Worker must be polling
the Workflow's Task Queue to answer it:

```anchor sendQuery
/-- The items so far, or why the Query failed. -/
def printItems (h : WorkflowHandle String) : IO Unit := do
  match ← h.query itemsQuery () with
  | .ok items => IO.println s!"{h.workflowId}: {items}"
  | .error f => IO.eprintln s!"query failed: {f}"
```

A Query the Workflow cannot answer (no handler, input that does not decode)
gives a `Failure` of type `QueryFailed`, and an answer that does not decode
one of type `DecodeError`.

## Send a Signal

`h.signal` returns once the Temporal Service has recorded the Signal in the
Workflow's history, not when the Workflow has handled it; the Workflow handles
it at its next Workflow Task:

```anchor sendSignal
/-- Returns once the Temporal Service has recorded the Signal. -/
def addTea (h : WorkflowHandle String) : IO Unit :=
  h.signal addItem "tea"
```

A Workflow cannot signal another Workflow yet; an Activity can, with a
Client.

## Signal-With-Start

`client.signalWithStart` sends a Signal to the running Workflow with the
given Workflow Id, or starts the Workflow and sends the Signal to it, in one
call. One Workflow per customer, order or other entity then needs no check
whether it is running:

```anchor signalWithStart
/-- Adds an item to the order's Workflow, and starts the Workflow first if it
is not running. -/
def addToOrder (client : Client) (orderId item : String) : IO (WorkflowHandle String) :=
  client.signalWithStart orderDef () { id := s!"order-{orderId}", taskQueue := "hello-temporal" }
    addItem item
```

A Workflow that this call starts handles the Signal before its body's first
step. If a run with the Workflow Id is running, the Signal goes to that run,
both with the default `onConflict := .fail` and with `.useExisting`: failing
would defeat the call. `onConflict := .terminateExisting` terminates the
running run and starts a new one. The returned handle refers to the run that
got the Signal.

## Send an Update

`h.update` sends an Update and waits for its result. A rejected Update, or
one whose handler cannot take the input, gives its reason as a `Failure`:

```anchor sendUpdate
/-- Waits for the Update's result: the number of items, or why the validator
rejected it. -/
def approveOrder (h : WorkflowHandle String) : IO Unit := do
  match ← h.update approve () with
  | .ok n => IO.println s!"approved {n} items"
  | .error f => IO.eprintln s!"not approved: {f}"
```

A Worker must be polling the Workflow's Task Queue: the Update waits until
the Workflow has handled it.

### Start an Update

`h.startUpdate` returns an `UpdateHandle` once the Workflow has accepted or
rejected the Update, without its result; `UpdateHandle.result` waits for it.
An Update Id names the Update: sending the same Id again gives the same
Update instead of running it twice, so a caller can retry safely. Without
one, each call gets a new UUID:

```anchor startUpdate
/-- Returns once the Workflow has accepted or rejected the Update; the result
comes later. With an Update Id, sending it again does not run it twice. -/
def approveLater (h : WorkflowHandle String) : IO (UpdateHandle Nat) :=
  h.startUpdate approve () (updateId := some s!"{h.workflowId}-approve")
```

In this SDK, an accepted Update's handler has already run when the Workflow
accepts it, so its result is there at once; `startUpdate` matters for an
Update sent to a Workflow whose Worker is slow or busy, and for a retry by
Update Id.

### Update-With-Start

`client.updateWithStart` sends an Update to the running Workflow with the
given Workflow Id, or starts the Workflow and sends the Update to it, in one
call, and waits for the Update's result:

```anchor updateWithStart
/-- Approves the order's Workflow, and starts it first if it is not running. -/
def approveNow (client : Client) (orderId : String) : IO (Except Failure Nat) := do
  let (_, r) ← client.updateWithStart orderDef ()
    { id := s!"order-{orderId}", taskQueue := "hello-temporal" } approve ()
  return r
```

As with Signal-With-Start, the default `onConflict := .fail` uses the running
run, like `.useExisting`; `.terminateExisting` starts a new one. If the
validator rejects the Update, a run that the call started keeps running.
`client.startUpdateWithStart` returns once the Update is accepted or
rejected, with the Workflow's handle, whether this call started the run, and
the `UpdateHandle`.

# Message handler patterns

## Wait for a condition

`Wf.waitUntil cond` waits until `cond` holds for the state. The condition is
checked at once and again after each batch of messages the Workflow handles,
so the body continues in the Workflow Task in which a handler made it true.
This is how the body reacts to messages: a handler records the request in
the state, and the body waits for it.

If the Workflow is asked to cancel while it waits, `Wf.waitUntil` ends the
Workflow as Canceled; `Wf.tryWaitUntil` returns the cancellation as an
`Except.error` instead, so the body can clean up first.

## Do the work in the body

Handlers are pure functions: they cannot call an Activity, start a timer or
wait. In other SDKs a handler can be `async` and do such work itself, running
alongside the Workflow's main code. In Lean, the handler records what is to
be done, and the body does it, as the `order` Workflow above does: the
Update `approve` only sets `approved`, and the body then runs the Activities.

So an Update's result is what the handler computes from the state, not the
result of an Activity. A Client that needs the work's outcome reads it with
a Query, or waits for the Workflow's result.

## Handlers finish before the Workflow completes

Other SDKs wait for unfinished `async` handlers before the Workflow
completes, so that no sender is left without an answer. A Lean handler
finishes in the Workflow Task in which its message arrives, so there is
nothing to wait for. An Update that arrives after the Workflow has completed
is rejected.

# Test the handlers

The test harness of {ref "test-without-server"}[Test without a server]
delivers messages at simulated times: `addItem.message "tea"` for a Signal,
`approve.message "u1" ()` for an Update and `itemsQuery.message "q1" ()` for
a Query, where `"u1"` and `"q1"` name the answers in the result:

```anchor test
/-- Two items, a Query in between, then the approval; the Activity is a stub. -/
def orderRun : Result :=
  runDef orderDef order ()
    [composeGreetingDef.stub (fun name => s!"Hello, {name}!") (afterMs := 100)]
    (messages := [(1000, addItem.message "tea"), (1500, itemsQuery.message "q1" ()),
                  (2000, addItem.message "cake"), (3000, approve.message "u1" ())])

#guard (orderRun.output orderDef.output).toOption == some "Hello, tea! Hello, cake!"
#guard (orderRun.query itemsQuery "q1").toOption == some ["tea"]
#guard (orderRun.update approve "u1").toOption == some 2
-- The Activities start when the Update arrives, and take 100 ms.
#guard orderRun.elapsedMs == 3100
```

A rejected Update shows in the result too, and a Workflow that waits for a
message the test does not send ends as `waiting`:

```anchor testRejected
/-- An approval before any item: the validator rejects it, and the Workflow
keeps waiting. -/
def tooEarly : Result := runDef orderDef order () (messages := [(1000, approve.message "u1" ())])

-- The validator's reason.
#guard (tooEarly.update approve "u1") matches .error "rejected: the order has no items"
#guard tooEarly.ending.text == "waiting: for a condition on its state (`Wf.waitUntil`)"
```

# Not supported yet

* Handlers that call Activities, Child Workflows or timers, or wait, before
  they answer (`async` handlers in other SDKs); do the work in the body.
* A timeout on `Wf.waitUntil` (`wait_condition` with a timeout in other
  SDKs).
* Signalling or cancelling another Workflow from a Workflow (an external
  Workflow handle).
* Dynamic handlers, for message names that are not known in advance, and
  handlers added while the Workflow runs.
* Reading the Update's id or other information about the message in a
  handler.
