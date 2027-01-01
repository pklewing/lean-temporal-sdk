import VersoManual

open Verso.Genre Manual
open Verso.Code.External

set_option verso.exampleProject "examples"
set_option verso.exampleModule "GuideExamples.Replay"

#doc (Manual) "Replay tests" =>
%%%
tag := "replay-tests"
file := "replay-tests"
htmlSplit := .never
%%%

A workflow run can last for days or years, and the code it runs can change
in the meantime. When a worker picks up such a run, it replays the run's
history with the code it has now, and the new code must issue the same steps
the old one did, or the run fails with a nondeterminism error. A _replay
test_ catches such a change before it is deployed: it replays recorded
histories against the current code, without a server. This is the same check
as the replayers of the other SDKs, such as `Replayer` in
[Python](https://docs.temporal.io/develop/python/testing-suite) and
`Worker.runReplayHistory` in
[TypeScript](https://docs.temporal.io/develop/typescript/testing-suite).

The examples below use the workflow of the Quickstart; they are in a
module that imports `HelloTemporal`.

# Record a history

A client fetches the history of a run as Temporal stores it. Save one for
each path through the workflow that matters, for example after
`lake exe starter Lean` from the Quickstart:

```anchor record
/-- Save the history of the latest run of `workflowId`, for example
`hello-Lean` from the Quickstart. -/
def record (workflowId : String) (file : System.FilePath) : IO Unit := do
  let client ← Client.connect (← ConnectionOptions.fromEnv)
  let h := client.handle greetingDef workflowId
  IO.FS.writeBinFile file (← h.fetchHistory)
```

The file holds the history in Temporal's binary format
(`temporal.api.history.v1.History`); keep it with your tests.

# Replay it

`replayHistory` runs a history through Temporal's Core in replay mode, with
the workflows you pass, and reports every activation that issued different
commands or failed. It needs no server, so it can run in CI on every change:

```anchor replay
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
```

If `greetingBody` started the timer before the activity, a history recorded
with the code above would no longer replay: the history has the activity
first. To change a workflow while old runs are open, branch on `Wf.patched`
and keep the old path, or pin runs to the worker version they started on;
the README's feature tour shows both. A replay test of an old history then
shows that the old path still replays.

Histories recorded by a worker with payload codecs (encryption, compression)
replay with the same codecs: `replayHistory (codecs := …)`.

# What each kind of test checks

Each level of testing leaves something out, and the next one covers it:

* _Proofs_ (the previous chapter) cover every input, but only what the
  theorem states, about the SDK's interpreter. They say nothing about Temporal
  Core, the server, or your activities' `IO` code.
* _Tests without a server_ (`Temporal.Testing`) run the real interpreter with
  stubbed activities and a simulated clock. They do not run Core: Core's
  handling of cancellation, child workflows and local activity retries is
  simplified, and nothing is recorded or replayed.
* _Replay tests_ run Core's replay of real histories against your code, so
  they catch nondeterministic changes. They do not run activities, talk to a
  server, or check new paths that no recorded history takes.
* _Runs against a server_, such as the Quickstart against
  `temporal server start-dev`, exercise everything together: the worker,
  Core, the server, your activities and the client.

The SDK itself is tested at every level in CI: unit tests of the interpreter,
replay tests of recorded histories (`Tests/histories`), an integration test
against the dev server that also checks failures and payload codecs against
Temporal's Python SDK, and the Quickstart, built from an empty
directory and run against the dev server.
