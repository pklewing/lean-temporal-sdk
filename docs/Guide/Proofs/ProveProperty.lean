import VersoManual

open Verso.Genre Manual
open Verso.Code.External

set_option verso.exampleProject "examples"
set_option verso.exampleModule "GuideExamples.ProveProperty"

#doc (Manual) "Prove a property" =>
%%%
tag := "prove-a-property"
file := "prove-a-property"
htmlSplit := .never
%%%

A test checks a workflow for the inputs it tries. A proof covers every input,
and Lean checks it when the module is compiled. Because a workflow is a pure
Lean value and the SDK's interpreter is a pure function, a proof can speak
about the code that runs: this page proves what the Quickstart's workflow does
first and that an input codec decodes what it encodes, then runs the checks
that keep workflow code pure.

Proofs in Lean are written with _tactics_; if they are new to you,
[Theorem Proving in Lean 4](https://lean-lang.org/theorem_proving_in_lean4/)
introduces them. The examples here are in a module that imports
`HelloTemporal` from the Quickstart and `Temporal.Purity`.

# A property of the workflow's steps

`Machine.advance` is the interpreter step the worker runs when a workflow
starts or wakes up. The theorem says: whatever name the workflow is started
with, its first activation starts operation 1, the activity, and then waits
for it. No input can make it skip the activity or do something else first.

```anchor steps
/-- Whatever the name, the greeting workflow's first step is the activity
call: a new run starts operation 1 and waits for it. -/
theorem greeting_starts_with_activity (env : Machine.Env) (now : Machine.Tick) (gen : Random.Gen)
    (args : Array Payload) (name : String)
    (h : greetingDef.input.decode (inputPayload args) = .ok name) :
    ∃ k, (Machine.advance env now { nextSeq := 1, gen } greeting.init (greeting.run args)).1.blocked =
      .waiting [⟨1⟩] .all k := by
  -- The run decodes its input and continues with the body.
  rw [greeting, Workflow.Definition.impl_run _ _ _ _ h]
  -- The body starts the activity, then waits for it.
  obtain ⟨k, hk⟩ : ∃ k : Handle → List (Handle × Outcome) → StWf Unit Payload,
      (StWf.bind (greetingBody name) fun o => StWf.pure (greetingDef.output.encode o)) =
      .start (.activity composeGreetingDef.name #[composeGreetingDef.input.encode name]
        composeGreetingDef.options) fun h => .await [h] .all (k h) := ⟨_, rfl⟩
  rw [hk]
  -- The interpreter's own theorems say what these two steps do.
  erw [Machine.advance_start]
  dsimp only
  erw [Machine.advance_await]
  exact ⟨_, rfl⟩
```

The proof rests on theorems the SDK proves about its interpreter
(`Temporal/MachineTheorems.lean`), among them that each started operation gets
the next number, that every operation is pending or resolved exactly once, and
that replaying a run's history after an eviction yields the same commands.

# A round-trip law of an input codec

A definition's codecs encode the input on the client and decode it in the
worker. A codec is _lawful_ if decoding gives back what was encoded. For your
own structures, deriving `Temporal.JsonRoundTrip` proves the law; the JSON
stays exactly what Lean's derived `ToJson` writes, so the `temporal` CLI and
the other SDKs read and write it.

Here the input has a field with a default. `Codec.jsonDefaults` lets callers
leave such fields out, and deriving `Temporal.JsonDefaults` provides the
defaults:

```anchor request
/-- A richer input: callers may leave out `greeting`. -/
structure GreetingRequest where
  name : String
  greeting : String := "Hello"
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, JsonDefaults

def greetRequestDef : Workflow.Definition GreetingRequest String :=
  { name := "greet_request", input := .jsonDefaults GreetingRequest, output := .json String }
```

```anchor defaults
-- A caller that leaves out `greeting` gets the structure's default.
#guard (greetRequestDef.input.decode (Payload.ofJson (json% {"name": "Ada"}))).toOption.map
  (·.greeting) == some "Hello"
-- A field without a default is still required.
#guard (greetRequestDef.input.decode (Payload.ofJson (json% {"greeting": "Hi"}))).toOption.isNone
```

Filling in defaults must not change a value that was encoded in full.
Deriving `JsonDefaults` after `ToJson` proves that too, so the law needs no
condition about the structure:

```anchor law
/-- The input codec decodes every request it encodes. The JSON text layer
(`text`: parsing what was printed gives the same JSON) is trusted, as for
every `Codec.json`; the rest is proved by the derived instances. -/
theorem greetRequest_input_lawful
    (text : ∀ r : GreetingRequest,
      Payload.toJson (Payload.ofJson (Lean.toJson r)) = .ok (Lean.toJson r)) :
    greetRequestDef.input.Lawful :=
  Codec.jsonDefaults_lawful text
```

The one assumption, `text`, is about Lean's JSON printer and parser, which the
SDK trusts and tests rather than proves. Deriving covers structures and enums
without parameters that are not recursive.

# Keep workflow code pure

"A workflow cannot do IO" has exceptions in any Lean program: `unsafe` code,
`@[implemented_by]`, `@[extern]`, `unsafeBaseIO`, `dbg_trace`, and `sorry` in
a proof. `#check_workflow_purity` walks everything reachable from the
workflows you name, down to Lean's own library, and fails the build on any of
them, with the path that leads there.

The constructors of the program type `StWf` are internal: later versions of
the SDK add constructors for new workflow steps. `#check_workflow_api` fails
the build on code that takes a program apart (a `match` over all
constructors, induction, recursion), and allows naming single steps, as the
theorem above does.

```anchor checks
-- The workflow reaches no `unsafe` code, `implemented_by`, `extern`,
-- `sorry` or other escape hatch, down to Lean's own library.
#check_workflow_purity HelloTemporal.greeting

-- Nothing here takes a workflow program apart (the theorem above names
-- single steps, which is allowed).
#check_workflow_api
```

Without names, `#check_workflow_purity` checks every workflow in scope. A
failure looks like this:

```
error: workflow code is not pure:
- PurityTests.readClock.unsafe_impl_2: an `unsafe` block
  via PurityTests.clock → PurityTests.readClock → PurityTests.readClock.unsafe_impl_2
```

Put both checks in the module that defines your workflows, or in one that
imports them, so that every build runs them.
