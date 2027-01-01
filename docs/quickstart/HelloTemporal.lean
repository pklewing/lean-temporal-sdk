import Temporal

/-!
The workflow and activity of the guide's first quickstart ("Quickstart: a
first workflow"). This directory is the whole package the quickstart builds;
`scripts/quickstart-test.sh` runs its commands against a dev server, and the
guide shows the parts between `ANCHOR` comments.
-/

open Temporal

namespace HelloTemporal

-- ANCHOR: activity
/-- The activity's name and the codecs of its input and result. -/
def composeGreetingDef : Activity.Definition String String :=
  { name := "compose_greeting", input := .json String, output := .json String,
    options := { startToCloseMs := 10000 } }

/-- An activity is ordinary `IO` code: it may call services, read files, fail
and be retried. -/
def composeGreeting : Activity := composeGreetingDef.impl fun name =>
  return s!"Hello, {name}!"
-- ANCHOR_END: activity

-- ANCHOR: workflow
/-- The workflow's name and the codecs of its input and result. -/
def greetingDef : Workflow.Definition String String :=
  { name := "greeting", input := .json String, output := .json String }

/-- A workflow is a pure program of steps: here an activity call and a
durable timer. It is replayed from history, so it must not do IO itself. -/
def greetingBody (name : String) : Wf String := do
  let greeting ← Wf.executeActivity composeGreetingDef name
  Wf.sleepMs 1000
  return greeting

def greeting : Workflow := greetingDef.impl greetingBody
-- ANCHOR_END: workflow

end HelloTemporal
