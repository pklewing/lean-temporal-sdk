import VersoManual

open Verso.Genre Manual
open Verso.Code.External

set_option verso.exampleProject "examples"
set_option verso.exampleModule "GuideExamples.Workflows"

#doc (Manual) "Workflow basics" =>
%%%
tag := "workflow-basics"
file := "basics"
htmlSplit := .never
%%%

# Develop a Workflow

Workflows are the fundamental unit of a Temporal Application. In Lean, a
Workflow has two parts, like an Activity:

* a _definition_, `Workflow.Definition In Out`: the Workflow Type's name and
  the codecs of its input and result, shared by the Worker that runs it and by
  the Clients and parent Workflows that start it;
* an _implementation_, `Workflow`: the body, a `Wf` program, which the Worker
  registers.

The body is a function from the input to a `Wf` program, written as a `do`
block. A `Wf` program is a pure Lean value that describes the Workflow's
steps; the SDK's interpreter runs it and turns its steps into commands for
Temporal. See Temporal's
[Workflow Definition](https://docs.temporal.io/workflow-definition).

# Define Workflow parameters

A Workflow takes one input value, encoded by its input codec. As for
Activities, pass a structure, so that fields can be added later; with
`Codec.jsonDefaults`, callers that do not know a new field yet can leave it
out:

```anchor params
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
```

# Define the Workflow and its return value

The definition names the Workflow Type and picks the codecs. The Workflow
Type is the name Clients start it by, from Lean, from the CLI or from another
SDK:

```anchor definition
/-- The workflow type's name and its codecs, shared by the worker that runs
it and the clients and parent workflows that start it. -/
def greetingsDef : Workflow.Definition GreetingsInput GreetingsResult :=
  { name := "greetings", input := .jsonDefaults GreetingsInput, output := .json GreetingsResult }
```

The body returns the result, which the output codec encodes. It fails the
Workflow with `Wf.failWith`, an application failure with a type and,
optionally, marked non-retryable; an Activity failure that the body does not
handle fails the Workflow as well. `Workflow.Definition.impl` puts definition
and body together:

```anchor body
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
```

Loops, conditions, `let mut` and local functions work as anywhere in Lean.
The same Workflow, tested without a server
({ref "test-without-server"}[Test without a server]):

```anchor test
/-- A test without a server: the activity answered by a stub, the timers
skipped on a simulated clock. -/
def twoNames : Result :=
  runDef greetingsDef greetings { names := ["Ada", "Lean"] }
    [composeGreetingDef.stub fun n => s!"Hello, {n}!"]

#guard ((twoNames.output greetingsDef.output).toOption.map (·.greetings)) ==
  some ["Hello, Ada!", "Hello, Lean!"]
#guard twoNames.elapsedMs == 2000
```

# Workflow logic requirements

Temporal replays a Workflow from its Event History, for example after a
Worker restarts, and the replay must issue the same commands as the first
run. Other SDKs ask Workflow code to avoid system time, randomness, threads
and I/O by convention. In Lean, a `Wf` program cannot perform `IO` at all, so
the rules hold by construction:

* I/O, such as calls to services, files and the clock, goes into Activities.
* Time, random numbers and UUIDs come from the Workflow: `Wf.now`,
  `Wf.random`, `Wf.randomBelow`, `Wf.uuid4`. They are recorded, so a replay
  sees the same values.
* Waiting is a durable timer (`Wf.sleepMs`, `Wf.startTimer`), and concurrency
  is Futures (`Wf.startActivity`, `Wf.all`, `Wf.race`), never threads.

```anchor deterministic
/-- Time, random numbers and UUIDs come from the workflow, so a replay sees
the same values as the first run. -/
def pickBody (options : List String) : Wf String := do
  let i ← Wf.randomBelow options.length
  let id ← Wf.uuid4
  let info ← Wf.info
  return s!"{options.getD i "none"} ({id}, attempt {info.attempt})"
```

`Wf.info` gives the run's ids, Workflow Type, Task Queue, attempt, start time
and the size of its history.

Lean has escape hatches from purity: `unsafe` code, `@[implemented_by]`,
`@[extern]`, `unsafeBaseIO`, `dbg_trace`. `#check_workflow_purity` fails the
build if Workflow code reaches one; see
{ref "prove-a-property"}[Prove a property]. Changing a Workflow while runs of
the old code are open needs care as in every SDK: see
{ref "replay-tests"}[Replay tests].

# Access Workflow state

A Workflow with state has a body of type `StWf σ α` instead of `Wf α` (which
is `StWf Unit α`). `Wf.get` reads the state, `Wf.set` and `Wf.modify` change
it, and `Wf.waitUntil` waits until a condition on it holds.
`Workflow.Definition.implWith` gives the initial state and the handlers:

```anchor state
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
```

The state is what signal, query and update handlers work on: a query reads
it, a signal or an update changes it, and the body waits for a change with
`Wf.waitUntil`. The README's
[feature tour](https://github.com/pklewing/lean-temporal-sdk#signals-queries-and-updates)
shows handlers until they have a page here.
