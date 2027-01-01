import HelloTemporal

open Temporal HelloTemporal

-- ANCHOR: starter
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
-- ANCHOR_END: starter
