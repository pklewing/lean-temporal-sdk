import VersoManual

open Verso.Genre Manual
open Verso.Code.External

set_option verso.exampleProject "examples"
set_option verso.exampleModule "HelloTemporal"

#doc (Manual) "Quickstart" =>
%%%
tag := "quickstart"
file := "quickstart"
htmlSplit := .never
%%%

Configure your local development environment to get started developing with
Temporal in Lean: install Lean, Rust and the Temporal CLI, create a Lean
package that uses the SDK, and run a Workflow on a Temporal Service on your
machine. It takes about half an hour, most of it the first build. It works on
Linux and macOS; Windows is not supported yet.

A Temporal _Workflow_ is a durable program: Temporal records each of its
steps in an Event History, and if the Worker that runs it stops, another
Worker continues from the history. Work that talks to the outside world runs
in _Activities_, which Temporal retries until they succeed. _Workers_ are your
programs: they poll a _Task Queue_ on the Temporal Service and run the
Workflows and Activities they know. If these words are new, Temporal's
[Understanding Temporal](https://docs.temporal.io/evaluate/understanding-temporal)
explains them in ten minutes.

# Install Lean

Install `elan`, Lean's version manager, as
[Lean's install guide](https://lean-lang.org/install/) describes. Without an
editor, the [manual install](https://lean-lang.org/install/manual) is one line:

```
curl https://elan.lean-lang.org/elan-init.sh -sSf | sh
```

`elan` installs the Lean version each package asks for, together with `lake`,
Lean's build tool. For an editor, install Visual Studio Code with the Lean 4
extension, as the install guide shows. Check the installation:

```
elan --version
```

# Install Rust

The SDK talks to Temporal through Temporal's Rust Core SDK, which the first
build compiles. Install Rust and Cargo with [rustup](https://rustup.rs), and
check the installation:

```
cargo --version
```

On macOS, the build also needs the Xcode command line tools
(`xcode-select --install`). On Linux nothing more is needed: Lean brings its
own C toolchain.

# Create a project

A Lean package is a directory with a `lakefile.toml`, which names its
dependencies and what to build, and a `lean-toolchain`, which names the Lean
version. Make a directory `hello-temporal` for the project.

# Add the Temporal Lean SDK dependency

Create `lean-toolchain`. It must name the Lean version the SDK is built with:

```
leanprover/lean4:v4.32.0
```

Create `lakefile.toml`. It requires the SDK and declares a library for the
Workflow and two programs, a Worker and a starter:

```
name = "hello-temporal"
defaultTargets = ["worker", "starter"]

[[require]]
name = "lean-temporal-sdk"
git = "https://github.com/pklewing/lean-temporal-sdk"
rev = "v0.3.0"

[[lean_lib]]
name = "HelloTemporal"

[[lean_exe]]
name = "worker"
root = "Worker"

[[lean_exe]]
name = "starter"
root = "Starter"
```

The
[Lake reference](https://lean-lang.org/doc/reference/latest/Build-Tools-and-Distribution/Lake/)
explains each field. The whole project is also in the SDK's repository, in
[`docs/quickstart`](https://github.com/pklewing/lean-temporal-sdk/tree/v0.3.0/docs/quickstart).

# Install the Temporal CLI

The Temporal CLI starts and inspects Workflows, and runs a local Temporal
Service for development. See
[Install the Temporal CLI](https://docs.temporal.io/cli/setup-cli):
`brew install temporal` on macOS, or a download for your platform. Check the
installation:

```
temporal --version
```

# Start the development server

Start a Temporal development server in a terminal of its own:

```
temporal server start-dev
```

It listens on `localhost:7233`, keeps its data in memory, and serves the
Temporal Web UI at [localhost:8233](http://localhost:8233). Leave it running.
More in Temporal's
[Run a development server](https://docs.temporal.io/develop/run-a-development-server).

# Run Hello World: test your installation

The project has three Lean files: `HelloTemporal.lean` with the Activity and
the Workflow, `Worker.lean` and `Starter.lean`.

## Define your Activity

Create `HelloTemporal.lean`, starting with `import Temporal` and
`open Temporal`, then `namespace HelloTemporal`. First the Activity: a
_definition_ gives its name and how its input and result are encoded (JSON
here), and the implementation is ordinary `IO` code.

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

## Define your Workflow

Then the Workflow. Its body is a `Wf` program: a pure Lean value that
describes the steps, here an Activity call and a durable timer. Because it
cannot do `IO`, replaying it from history gives the same steps every time,
which is what Temporal requires of
[Workflow code](https://docs.temporal.io/workflows). The timer is durable: a
Worker that restarts during the second does not start it again.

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

End the file with `end HelloTemporal`.

## Create and run a Worker

`Worker.lean` runs the Workflow and the Activity on the Task Queue
`hello-temporal`:

```anchor worker (module := Worker)
/-- Polls the task queue `hello-temporal` and runs the workflow and the
activity, until stopped with Ctrl-C. -/
def main : IO Unit := do
  -- localhost:7233 unless TEMPORAL_ADDRESS (and TLS or an API key) are set,
  -- as for the `temporal` CLI.
  let connection ← ConnectionOptions.fromEnv
  IO.println "Worker started on task queue hello-temporal; Ctrl-C to stop."
  runWorker { connection, taskQueue := "hello-temporal" } #[greeting] #[composeGreeting]
```

`Starter.lean` is a Client: it starts the Workflow and waits for its result.
The Workflow's definition types the call, so the input and the result are
`String`s, encoded and decoded as the Worker does.

```anchor starter (module := Starter)
/-- Starts the workflow with the name given on the command line and prints
its result. -/
def main (args : List String) : IO UInt32 := do
  let name := args.headD "Lean"
  let connection ← ConnectionOptions.fromEnv
  let client ← Client.connect connection
  -- The definition types the call: the input is a `String`, and so is the result.
  let h ← client.start greetingDef name { id := s!"hello-{name}", taskQueue := "hello-temporal" }
  IO.println s!"Started workflow {h.workflowId}"
  match ← h.result with
  | .ok greeting =>
    IO.println s!"Result: {greeting}"
    return 0
  | .error f =>
    IO.eprintln s!"Workflow failed: {f}"
    return 1
```

Both files start with `import HelloTemporal` and `open Temporal HelloTemporal`.

Build the project in `hello-temporal`:

```
lake build
```

The first build takes a while, about ten to fifteen minutes: Lake downloads
the SDK and its dependencies, compiles the SDK's protobuf types, and runs
`cargo` to build the SDK's Rust bridge. Later builds compile only what
changed.

Start the Worker in a second terminal:

```
lake exe worker
```

## Start a Workflow

Start the Workflow from a third terminal:

```
lake exe starter Lean
```

```
Started workflow hello-Lean
Result: Hello, Lean!
```

The run is in the Web UI with its Event History: the Activity scheduled,
started and completed, the timer started and fired, and the result. The CLI
can start the same Workflow; the input is JSON:

```
temporal workflow execute --type greeting --task-queue hello-temporal --input '"Temporal"'
```

To see durability at work, stop the Worker with Ctrl-C right after starting a
Workflow, then start it again: the run continues where it was.

If the Worker cannot connect: the programs use `localhost:7233` unless
`TEMPORAL_ADDRESS` is set. If `localhost` resolves to an address the server
does not listen on, set `TEMPORAL_ADDRESS=127.0.0.1:7233`. The `temporal` CLI
reads its own configuration as well (profiles in `temporal.toml`), so a CLI
configured for another server needs `--address 127.0.0.1:7233`.

# Next steps

* Write Activities and Workflows of your own: {ref "activity-basics"}[Activity basics],
  {ref "workflow-basics"}[Workflow basics] and {ref "activity-execution"}[Activity execution].
* Run Workers against Temporal Cloud and tune them: {ref "worker-process"}[Run a Worker].
* Test the Workflow in microseconds, without a server: {ref "test-without-server"}[Test without a server].
* Learn Lean with [Functional Programming in Lean](https://lean-lang.org/functional_programming_in_lean/),
  and proving with [Theorem Proving in Lean 4](https://lean-lang.org/theorem_proving_in_lean4/).
* Learn Temporal's concepts in [Temporal's documentation](https://docs.temporal.io/):
  [Workflows](https://docs.temporal.io/workflows),
  [Activities](https://docs.temporal.io/activities),
  [Workers](https://docs.temporal.io/workers) and
  [Task Queues](https://docs.temporal.io/task-queue).
