import HelloTemporal
import Temporal.Testing

/-!
The examples of the guide's page "Cancellation": what a cancel request does to
a Workflow, cleanup before closing as Canceled, an Activity that heartbeats
and stops when cancelled, and a deadline with `Wf.first`. Compiled with the
guide; the `#guard` lines run the Workflows through the test harness when
this module is compiled.
-/

open Temporal Testing
open HelloTemporal

namespace GuideExamples.Cancellation

-- ANCHOR: default
def reminderDef : Workflow.Definition String String :=
  { name := "reminder", input := .json String, output := .json String }

/-- Sends a greeting after a day. It has no code for cancellation: a cancel
request cancels the timer, `sleepMs` fails with the cancellation, and the
Workflow closes as Canceled. -/
def reminderBody (name : String) : Wf String := do
  Wf.sleepMs (24 * 60 * 60 * 1000)
  Wf.executeActivity composeGreetingDef name

def reminder : Workflow := reminderDef.impl reminderBody
-- ANCHOR_END: default

-- ANCHOR: testDefault
/-- A cancel request an hour after the start. -/
def reminderCancelled : Result :=
  runDef reminderDef reminder "Ada" (messages := [(60 * 60 * 1000, .cancel)])

#guard reminderCancelled.ending.text == "cancelled"
-- The timer is cancelled, and the Workflow closes as Canceled, in one Workflow Task.
#guard reminderCancelled.commands ==
  [["timer 1: 86400000 ms"], ["cancel timer 1", "cancel workflow"]]
-- ANCHOR_END: testDefault

-- ANCHOR: complete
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
-- ANCHOR_END: complete

-- ANCHOR: activity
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
-- ANCHOR_END: activity

-- ANCHOR: cleanup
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
-- ANCHOR_END: cleanup

-- ANCHOR: testCleanup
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
-- ANCHOR_END: testCleanup

-- ANCHOR: first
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
-- ANCHOR_END: first

-- ANCHOR: testFirst
/-- Ten seconds of work against a five-second deadline. -/
def tooSlow : Result :=
  runDef deadlineDef withDeadline (10, 5000) [processFilesDef.stub id (afterMs := 10000)]

#guard (tooSlow.output deadlineDef.output).toOption == some none
-- The timer fires first, and the Activity is cancelled.
#guard tooSlow.commands.getLast? == some ["cancel activity 1", "complete null"]
-- ANCHOR_END: testFirst

-- ANCHOR: cancel
/-- Asks the batch to cancel; its code decides how it ends. -/
def cancelBatch (client : Client) (workflowId : String) : IO Unit :=
  (client.handle batchDef workflowId).cancel (reason := "the files are no longer needed")
-- ANCHOR_END: cancel

end GuideExamples.Cancellation
