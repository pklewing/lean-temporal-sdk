import HelloTemporal

/-!
The examples of the guide's chapter "Replay tests": record the history of a
run of the first workflow, and replay recorded histories against the
current code. Compiled with the guide; the SDK's own replay tests
(`Tests/Replay.lean`) and integration test run the same calls.
-/

open Temporal
open HelloTemporal

namespace GuideExamples.Replay

-- ANCHOR: record
/-- Save the history of the latest run of `workflowId`, for example
`hello-Lean` from the Quickstart. -/
def record (workflowId : String) (file : System.FilePath) : IO Unit := do
  let client ← Client.connect (← ConnectionOptions.fromEnv)
  let h := client.handle greetingDef workflowId
  IO.FS.writeBinFile file (← h.fetchHistory)
-- ANCHOR_END: record

-- ANCHOR: replay
/-- Replay every history in `dir` against the workflows the worker runs now;
the exit code is 1 if one of them no longer replays. -/
def replayAll (dir : System.FilePath) : IO UInt32 := do
  let mut failed := 0
  for entry in ← dir.readDir do
    if entry.path.extension != some "binpb" then continue
    let history ← IO.FS.readBinFile entry.path
    let r ← replayHistory #[greeting] history (taskQueue := "hello-temporal")
    if r.ok then
      IO.println s!"PASS {entry.fileName}"
    else
      IO.eprintln s!"FAIL {entry.fileName}: {r.problems}"
      failed := failed + 1
  return if failed == 0 then 0 else 1
-- ANCHOR_END: replay

end GuideExamples.Replay
