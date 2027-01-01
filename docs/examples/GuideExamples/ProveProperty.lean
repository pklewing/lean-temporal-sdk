import HelloTemporal
import Temporal.Purity

/-!
The examples of the guide's chapter "Quickstart: prove a property": a
theorem about the first workflow's steps, a round-trip law of an input
codec, and the purity and API checks. Proofs are checked, and the checks
run, when this module is compiled.
-/

open Temporal
open HelloTemporal

namespace GuideExamples.ProveProperty

-- ANCHOR: steps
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
-- ANCHOR_END: steps

-- ANCHOR: request
/-- A richer input: callers may leave out `greeting`. -/
structure GreetingRequest where
  name : String
  greeting : String := "Hello"
  deriving Lean.ToJson, Lean.FromJson, JsonRoundTrip, JsonDefaults

def greetRequestDef : Workflow.Definition GreetingRequest String :=
  { name := "greet_request", input := .jsonDefaults GreetingRequest, output := .json String }
-- ANCHOR_END: request

-- ANCHOR: defaults
-- A caller that leaves out `greeting` gets the structure's default.
#guard (greetRequestDef.input.decode (Payload.ofJson (json% {"name": "Ada"}))).toOption.map
  (·.greeting) == some "Hello"
-- A field without a default is still required.
#guard (greetRequestDef.input.decode (Payload.ofJson (json% {"greeting": "Hi"}))).toOption.isNone
-- ANCHOR_END: defaults

-- ANCHOR: law
/-- The input codec decodes every request it encodes. The JSON text layer
(`text`: parsing what was printed gives the same JSON) is trusted, as for
every `Codec.json`; the rest is proved by the derived instances. -/
theorem greetRequest_input_lawful
    (text : ∀ r : GreetingRequest,
      Payload.toJson (Payload.ofJson (Lean.toJson r)) = .ok (Lean.toJson r)) :
    greetRequestDef.input.Lawful :=
  Codec.jsonDefaults_lawful text
-- ANCHOR_END: law

end GuideExamples.ProveProperty

-- ANCHOR: checks
-- The workflow reaches no `unsafe` code, `implemented_by`, `extern`,
-- `sorry` or other escape hatch, down to Lean's own library.
#check_workflow_purity HelloTemporal.greeting

-- Nothing here takes a workflow program apart (the theorem above names
-- single steps, which is allowed).
#check_workflow_api
-- ANCHOR_END: checks
