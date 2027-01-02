import HelloTemporal
import Temporal.Testing

/-!
The examples of the guide's page "Workflow message passing": a Workflow with
state and Signal, Query and Update handlers, and a Client that sends them.
Compiled with the guide; the `#guard` lines run the Workflow through the test
harness when this module is compiled.
-/

open Temporal Testing
open HelloTemporal

namespace GuideExamples.MessagePassing

-- ANCHOR: definitions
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
-- ANCHOR_END: definitions

-- ANCHOR: queryHandler
/-- Answers from the state; it cannot change it. -/
def onItems : String × QueryHandler Order :=
  itemsQuery.handle fun s _ => s.items
-- ANCHOR_END: queryHandler

-- ANCHOR: signalHandler
/-- Gives the new state. -/
def onAddItem : String × SignalHandler Order :=
  addItem.handle fun s item => { s with items := s.items ++ [item] }
-- ANCHOR_END: signalHandler

-- ANCHOR: updateHandler
/-- Gives the new state and the Update's result; the validator rejects the
Update before it changes anything. -/
def onApprove : String × UpdateHandler Order :=
  approve.handle (fun s _ => ({ s with approved := true }, s.items.length))
    (validate := fun s _ =>
      if s.items.isEmpty then .error "the order has no items"
      else if s.approved then .error "the order is already approved"
      else .ok ())
-- ANCHOR_END: updateHandler

-- ANCHOR: workflow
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
-- ANCHOR_END: workflow

-- ANCHOR: test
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
-- ANCHOR_END: test

-- ANCHOR: testRejected
/-- An approval before any item: the validator rejects it, and the Workflow
keeps waiting. -/
def tooEarly : Result := runDef orderDef order () (messages := [(1000, approve.message "u1" ())])

-- The validator's reason.
#guard (tooEarly.update approve "u1") matches .error "rejected: the order has no items"
#guard tooEarly.ending.text == "waiting: for a condition on its state (`Wf.waitUntil`)"
-- ANCHOR_END: testRejected

-- ANCHOR: startOrder
/-- Starts an order; it waits for items and an approval. -/
def startOrder (client : Client) (orderId : String) : IO (WorkflowHandle String) :=
  client.start orderDef () { id := s!"order-{orderId}", taskQueue := "hello-temporal" }
-- ANCHOR_END: startOrder

-- ANCHOR: sendQuery
/-- The items so far, or why the Query failed. -/
def printItems (h : WorkflowHandle String) : IO Unit := do
  match ← h.query itemsQuery () with
  | .ok items => IO.println s!"{h.workflowId}: {items}"
  | .error f => IO.eprintln s!"query failed: {f}"
-- ANCHOR_END: sendQuery

-- ANCHOR: sendSignal
/-- Returns once the Temporal Service has recorded the Signal. -/
def addTea (h : WorkflowHandle String) : IO Unit :=
  h.signal addItem "tea"
-- ANCHOR_END: sendSignal

-- ANCHOR: signalWithStart
/-- Adds an item to the order's Workflow, and starts the Workflow first if it
is not running. -/
def addToOrder (client : Client) (orderId item : String) : IO (WorkflowHandle String) :=
  client.signalWithStart orderDef () { id := s!"order-{orderId}", taskQueue := "hello-temporal" }
    addItem item
-- ANCHOR_END: signalWithStart

-- ANCHOR: sendUpdate
/-- Waits for the Update's result: the number of items, or why the validator
rejected it. -/
def approveOrder (h : WorkflowHandle String) : IO Unit := do
  match ← h.update approve () with
  | .ok n => IO.println s!"approved {n} items"
  | .error f => IO.eprintln s!"not approved: {f}"
-- ANCHOR_END: sendUpdate

-- ANCHOR: startUpdate
/-- Returns once the Workflow has accepted or rejected the Update; the result
comes later. With an Update Id, sending it again does not run it twice. -/
def approveLater (h : WorkflowHandle String) : IO (UpdateHandle Nat) :=
  h.startUpdate approve () (updateId := some s!"{h.workflowId}-approve")
-- ANCHOR_END: startUpdate

-- ANCHOR: updateWithStart
/-- Approves the order's Workflow, and starts it first if it is not running. -/
def approveNow (client : Client) (orderId : String) : IO (Except Failure Nat) := do
  let (_, r) ← client.updateWithStart orderDef ()
    { id := s!"order-{orderId}", taskQueue := "hello-temporal" } approve ()
  return r
-- ANCHOR_END: updateWithStart

end GuideExamples.MessagePassing
