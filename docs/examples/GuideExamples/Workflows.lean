import HelloTemporal
import Temporal.Testing

/-!
The examples of the guide's page "Workflow basics". Compiled with the guide;
the `#guard` lines run the workflows through the test harness when this
module is compiled.
-/

open Temporal Testing
open HelloTemporal

namespace GuideExamples.Workflows

-- ANCHOR: params
/-- One structure as the input, so fields can be added later. -/
structure GreetingsInput where
  names : List String
  pauseMs : Nat := 1000
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, JsonDefaults

/-- The result, a structure as well. -/
structure GreetingsResult where
  greetings : List String
  startedMs : Nat
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, BEq
-- ANCHOR_END: params

-- ANCHOR: definition
/-- The workflow type's name and its codecs, shared by the worker that runs
it and the clients and parent workflows that start it. -/
def greetingsDef : Workflow.Definition GreetingsInput GreetingsResult :=
  { name := "greetings", input := .jsonDefaults GreetingsInput, output := .json GreetingsResult }
-- ANCHOR_END: definition

-- ANCHOR: body
/-- Greets each name in turn, pausing between them. -/
def greetingsBody (input : GreetingsInput) : Wf GreetingsResult := do
  if input.names.isEmpty then
    Wf.failWith "nobody to greet" "NoNames" (nonRetryable := true)
  let startedMs ← Wf.now                    -- the workflow's time, not the clock's
  let mut greetings := []
  for name in input.names do
    let g ← Wf.executeActivity composeGreetingDef name
    greetings := greetings ++ [g]
    Wf.sleepMs input.pauseMs                -- a durable timer
  return { greetings, startedMs }

def greetings : Workflow := greetingsDef.impl greetingsBody
-- ANCHOR_END: body

-- ANCHOR: test
/-- A test without a server: the activity answered by a stub, the timers
skipped on a simulated clock. -/
def twoNames : Result :=
  runDef greetingsDef greetings { names := ["Ada", "Lean"] }
    [composeGreetingDef.stub fun n => s!"Hello, {n}!"]

#guard ((twoNames.output greetingsDef.output).toOption.map (·.greetings)) ==
  some ["Hello, Ada!", "Hello, Lean!"]
#guard twoNames.elapsedMs == 2000
-- ANCHOR_END: test

-- ANCHOR: state
/-- The state of a workflow that counts what it did. -/
structure Progress where
  done : Nat := 0

/-- A workflow with state: `StWf Progress` instead of `Wf`. `Wf.get` reads the
state and `Wf.modify` changes it; signal, query and update handlers see the
same state. -/
def countedBody (names : List String) : StWf Progress Nat := do
  for name in names do
    let _ ← Wf.executeActivity composeGreetingDef name
    Wf.modify fun s => { s with done := s.done + 1 }
  return (← Wf.get).done

def countedDef : Workflow.Definition (List String) Nat :=
  { name := "counted", input := .json (List String), output := .json Nat }

def counted : Workflow := countedDef.implWith {} {} countedBody
-- ANCHOR_END: state

-- ANCHOR: deterministic
/-- Time, random numbers and UUIDs come from the workflow, so a replay sees
the same values as the first run. -/
def pickBody (options : List String) : Wf String := do
  let i ← Wf.randomBelow options.length
  let id ← Wf.uuid4
  let info ← Wf.info
  return s!"{options.getD i "none"} ({id}, attempt {info.attempt})"
-- ANCHOR_END: deterministic

end GuideExamples.Workflows
