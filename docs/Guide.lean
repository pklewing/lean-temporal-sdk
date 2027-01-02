import VersoManual

import Guide.Quickstart
import Guide.Activities
import Guide.Workflows
import Guide.Workers
import Guide.Client
import Guide.Testing
import Guide.Proofs

open Verso.Genre Manual
open Verso.Code.External

-- Lean code shown in the guide comes from the example package in
-- `examples/`, which requires the SDK and is compiled when the guide is
-- built. The path is relative to this package's directory.
set_option verso.exampleProject "examples"
set_option verso.exampleModule "HelloTemporal"

#doc (Manual) "Lean SDK developer guide" =>
%%%
shortTitle := "Lean SDK guide"
%%%

The Lean Temporal SDK, the Lake package `lean-temporal-sdk`, lets you write
[Temporal](https://temporal.io) Workflows and Activities in
[Lean 4](https://lean-lang.org). A Workflow is a pure Lean value: replaying it
from its Event History gives the same steps by construction, and its
properties can be proved in Lean. Activities are ordinary `IO` code. Workers
run on Temporal's Rust Core SDK, the engine of Temporal's TypeScript, Python,
.NET and Ruby SDKs.

This is an independent project, not affiliated with or endorsed by Temporal
Technologies, Inc.

*Install and get started*

The {ref "quickstart"}[Quickstart] adds the SDK to a Lean package, starts a
local Temporal Service, and runs a Workflow that calls an Activity. Then
continue with these pages:

* {ref "activity-basics"}[Activity basics]
* {ref "workflow-basics"}[Workflow basics]
* {ref "activity-execution"}[Start an Activity Execution]
* {ref "worker-process"}[Run a Worker]
* {ref "temporal-client"}[Temporal Client]

*Temporal code in Lean*

To define an Activity, give it a _definition_: the Activity Type's name and
the codecs of its input and result. Implement it with ordinary `IO` code:

```anchor activity
/-- The activity's name and the codecs of its input and result. -/
def composeGreetingDef : Activity.Definition String String :=
  { name := "compose_greeting", input := .json String, output := .json String,
    options := { startToCloseMs := 10000 } }

/-- An activity is ordinary `IO` code: it may call services, read files, fail
and be retried. -/
def composeGreeting : Activity := composeGreetingDef.impl fun name =>
  return s!"Hello, {name}!"
```

To define a Workflow, give it a definition as well, and write its body as a
`Wf` program: a `do` block of Workflow steps, here an Activity call with
`Wf.executeActivity` and a durable timer:

```anchor workflow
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
```

A Worker registers the Workflow and the Activities, then polls a Task Queue
for work. Clients, parent Workflows and the Worker share the definitions, so
every call is typed on both sides.

*Features of Temporal in Lean*

Workflow code cannot perform `IO`: a `Wf` program only describes steps, and
the SDK's interpreter turns them into commands for Temporal. Time, random
numbers and UUIDs come from the Workflow (`Wf.now`, `Wf.random`,
`Wf.uuid4`), and concurrency from Futures (`Wf.startActivity`, `Wf.all`,
`Wf.race`), so replay is deterministic without a sandbox or lint rules.
`#check_workflow_purity` closes Lean's escape hatches (`unsafe` code,
`@[extern]` and the like) at build time. See {ref "workflow-basics"}[Workflow basics].

Because the interpreter is a pure function, a Workflow can be tested in
microseconds without a server ({ref "test-without-server"}[Test without a server]),
replayed against recorded histories ({ref "replay-tests"}[Replay tests]), and
its properties proved in Lean ({ref "prove-a-property"}[Prove a property]).

The SDK also supports signals, queries and updates, child Workflows,
cancellation, continue-as-new, patching and Worker Deployment Versioning,
local Activities, payload codecs and search attributes. Until each has a
page here, the [feature tour](https://github.com/pklewing/lean-temporal-sdk#feature-tour)
in the README shows it. Nexus is not supported yet, and neither is Windows.

*Temporal Lean technical resources*

* {ref "quickstart"}[Lean SDK Quickstart: setup guide]
* [Lean SDK on GitHub](https://github.com/pklewing/lean-temporal-sdk), with
  the [changelog](https://github.com/pklewing/lean-temporal-sdk/blob/main/CHANGELOG.md)
* The API is documented in the SDK's sources: `Temporal/Workflow.lean`
  (Workflow steps), `Temporal/Worker.lean` (Activities and Workers),
  `Temporal/Client.lean` (the {ref "temporal-client"}[Client])
* [Temporal's documentation](https://docs.temporal.io/), for Temporal's
  concepts, and [Lean's documentation](https://lean-lang.org/learn/), for Lean

*Get connected*

Questions, bugs and ideas are welcome as
[issues on GitHub](https://github.com/pklewing/lean-temporal-sdk/issues).

{include 1 Guide.Quickstart}

{include 1 Guide.Activities}

{include 1 Guide.Workflows}

{include 1 Guide.Workers}

{include 1 Guide.Client}

{include 1 Guide.Testing}

{include 1 Guide.Proofs}
