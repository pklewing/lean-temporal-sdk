import Examples.GreetingWorkflows

/-!
# Replay test

Replays recorded histories (encoded `temporal.api.history.v1.History`, files
`*.binpb`) against the current example workflows, through Core's replay
worker and without a server. Any nondeterminism or failed activation fails
the test: a change that would break runs already in flight is caught here.

As a check that the test can fail at all, every `greeting*` history is also
replayed against a greeting with its timer and activity swapped, which Core
must report as nondeterministic.

```bash
lake exe replay-test                      # replays Tests/histories/*.binpb
lake exe replay-test DIR                  # replays DIR/*.binpb
lake exe replay-test record TARGET WORKFLOW_ID FILE [RUN_ID]   # fetch a history
                                          # from a server (latest run by default)
```

Histories are replayed on task queue `lean-greeting` (`TEMPORAL_TASK_QUEUE`
overrides it), the queue they were recorded on. `codec-*` histories come from
a worker with the example codec `xorCodec` on `lean-codec`: they are replayed
there with the codec, and must not replay without it.
-/

open Temporal

/-- `greeting` with its timer and activity swapped: same name and types,
different commands. -/
def greetingReordered : Workflow := greetingDef.impl fun name => do
  Wf.sleepMs 1000
  Wf.executeActivity composeGreetingDef name

/-- Version 2 of `greeting` without the patch: the new code taken
unconditionally, which breaks version-1 histories. -/
def greetingV2Unpatched : Workflow := greetingDef.impl fun name => do
  let greeting ← Wf.executeActivity composeGreetingDef name
  Wf.sleepMs 1000
  let again ← Wf.executeActivity composeGreetingDef s!"{name} again"
  return s!"{greeting} {again}"

/-- Version 3: the old path is gone, the patch deprecated (step 2 of a
rollout). -/
def greetingV3Body (name : String) : Wf String := do
  let greeting ← Wf.executeActivity composeGreetingDef name
  Wf.sleepMs 1000
  Wf.deprecatePatch "farewell"
  let again ← Wf.executeActivity composeGreetingDef s!"{name} again"
  return s!"{greeting} {again}"

/-- `local-greeting` with an ordinary activity where it calls the local one:
the history holds a marker, the code schedules an activity task. -/
def localGreetingRemote : Workflow := localGreetingDef.impl fun name => do
  let hello ← Wf.executeActivity composeGreetingDef name
  let again ← Wf.executeLocalActivity flakyGreetingDef name flakyOptions
  return s!"{hello} {again}"

/-- Replay `history` with `wfs`; `ok` says whether it must replay cleanly
(otherwise it must be reported as nondeterministic). Returns 1 on a failure. -/
def expectReplay (name what : String) (wfs : Array Workflow) (history : ByteArray)
    (taskQueue : String) (ok : Bool) : IO Nat := do
  let r ← replayHistory wfs history taskQueue name
  if ok then
    if r.ok then IO.println s!"ok   {name} replays {what}"; return 0
    IO.println s!"FAIL {name} does not replay {what}: {r.problems}"; return 1
  match r.problems.find? (·.startsWith "nondeterminism") with
  | some p =>
    IO.println s!"ok   {name} {what} is reported as nondeterministic"
    IO.println s!"       {p}"
    return 0
  | none =>
    IO.println s!"FAIL {name} {what} was not reported as nondeterministic {r.problems}"
    return 1

def histories (dir : System.FilePath) : IO (Array System.FilePath) := do
  let entries ← dir.readDir
  let files := entries.filterMap fun e =>
    if e.path.extension == some "binpb" then some e.path else none
  return files.qsort (·.toString < ·.toString)

def replayAll (dir : System.FilePath) (taskQueue : String) : IO UInt32 := do
  let files ← histories dir
  if files.isEmpty then
    IO.println s!"FAIL no histories (*.binpb) in {dir}"
    return 1
  let mut failed := 0
  for f in files do
    let name := (f.fileStem.getD f.toString)
    let history ← IO.FS.readBinFile f
    -- Runs of a worker with the example codec, on its own task queue.
    let isCodec := name.startsWith "codec-"
    let (q, codecs) := if isCodec then ("lean-codec", [xorCodec]) else (taskQueue, [])
    let r ← try replayHistory exampleWorkflows history q name codecs
      catch e => pure { activations := 0, problems := #[s!"cannot replay: {e}"] }
    if r.ok then
      IO.println s!"ok   {name} replays ({r.activations} activations)"
    else
      failed := failed + 1
      IO.println s!"FAIL {name} ({r.activations} activations):"
      for p in r.problems do IO.println s!"       {p}"
    if r.ok && name.startsWith "greeting" then
      failed := failed + (← expectReplay name "with timer and activity swapped"
        #[greetingReordered] history taskQueue false)
      -- Patching: version 2 replays version-1 histories only behind
      -- its patch; version 3 (patch deprecated) no longer does.
      failed := failed + (← expectReplay name "with version 2 (patched)"
        #[greetingDef.impl greetingV2Body] history taskQueue true)
      failed := failed + (← expectReplay name "with version 2 without the patch"
        #[greetingV2Unpatched] history taskQueue false)
      failed := failed + (← expectReplay name "with version 3 (patch deprecated)"
        #[greetingDef.impl greetingV3Body] history taskQueue false)
    if r.ok && name.startsWith "local-greeting" then
      failed := failed + (← expectReplay name "with an ordinary activity for the local one"
        #[localGreetingRemote] history taskQueue false)
    if r.ok && isCodec then
      let plain ← try replayHistory exampleWorkflows history q name
        catch e => pure { activations := 0, problems := #[s!"cannot replay: {e}"] }
      if plain.ok then
        failed := failed + 1
        IO.println s!"FAIL {name} replays without the codec"
      else IO.println s!"ok   {name} does not replay without the codec"
    if r.ok && name.startsWith "patch-v2" then
      failed := failed + (← expectReplay name "with version 3 (patch deprecated)"
        #[greetingV2Def.impl greetingV3Body] history taskQueue true)
  IO.println s!"{files.size} histories, {failed} failures"
  return if failed == 0 then 0 else 1

def main (args : List String) : IO UInt32 := do
  let taskQueue := (← IO.getEnv "TEMPORAL_TASK_QUEUE").getD "lean-greeting"
  match args with
  | ["record", target, workflowId, file] =>
    recordHistory target "default" workflowId file
    IO.println s!"recorded {workflowId} -> {file}"
    return 0
  | ["record", target, workflowId, file, runId] =>
    recordHistory target "default" workflowId file runId
    IO.println s!"recorded {workflowId} run {runId} -> {file}"
    return 0
  | [] => replayAll "Tests/histories" taskQueue
  | [dir] => replayAll dir taskQueue
  | _ =>
    IO.eprintln "usage: replay-test [DIR] | replay-test record TARGET WORKFLOW_ID FILE [RUN_ID]"
    return 2
