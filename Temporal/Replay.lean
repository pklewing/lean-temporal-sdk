import Temporal.Bridge
import Temporal.Machine
import Temporal.Client
import Temporal.Worker

/-!
# Replaying recorded histories

A recorded history is the server's record of a finished run (encoded
`temporal.api.history.v1.History`). Replaying it feeds the run's activations
to the current workflow code through Core's replay worker, with no server.
Core compares the commands the code issues with the ones in the history and
reports a mismatch as an eviction with reason `NONDETERMINISM`.

Replaying histories from earlier builds is the check that a change to
workflow code or to the interpreter does not break runs already in flight.
-/

namespace Temporal

open coresdk.workflow_activation (WorkflowActivation RemoveFromCache)

/-- What went wrong in one activation of a replay, if anything. -/
private def replayProblems (act : WorkflowActivation)
    (completion : coresdk.workflow_completion.WorkflowActivationCompletion) : Array String :=
  let evictions := act.jobs.filterMap fun j => match j.variant with
    | some (.remove_from_cache r) =>
      if r.reason == RemoveFromCache.EvictionReason.NONDETERMINISM then
        some s!"nondeterminism: {r.«message»}"
      else none
    | _ => none
  let failed := match completion.status with
    | some (.failed f) =>
      #[s!"activation failed: {(f.failure.map (·.«message»)).getD ""}"]
    | _ => #[]
  evictions ++ failed

/-- Outcome of replaying one history. -/
structure ReplayResult where
  /-- Activations Core served; 0 means nothing was replayed. -/
  activations : Nat
  /-- Nondeterminism and failed activations; empty for a clean replay. -/
  problems : Array String

/-- Replayed at least one activation, without problems. -/
def ReplayResult.ok (r : ReplayResult) : Bool := r.activations > 0 && r.problems.isEmpty

private partial def replayLoop (w : Bridge.Worker) (codecs : List PayloadCodec) (env : Machine.Env)
    (cache : Std.HashMap String Machine.RunState) (r : ReplayResult) : IO ReplayResult := do
  match ← w.pollWorkflowActivation with
  | none => return r
  | some bytes =>
    let (act, err) ← decodeActivation codecs bytes
    let (st, completion) := match err with
      | none => Machine.activate env cache[act.run_id]? act
      | some e => (none, failedCompletion act e)
    let (completion, out, encoded) ← encodeCompletion codecs act completion
    let st := if encoded then st else none
    w.completeWorkflowActivation out
    let cache := match st with
      | some s => cache.insert act.run_id s
      | none => cache.erase act.run_id
    replayLoop w codecs env cache
      { activations := r.activations + 1, problems := r.problems ++ replayProblems act completion }

/-- Replay one recorded run against `workflows` and report what happened
(`ReplayResult.ok` for a clean replay). `taskQueue` should be the queue the
run was recorded on; `workflowId` is only a label. A run recorded by a
worker with payload codecs replays with the same `codecs`. -/
def replayHistory (workflows : Array Workflow) (history : ByteArray)
    (taskQueue : String) (workflowId : String := "replay") (codecs : List PayloadCodec := []) :
    IO ReplayResult := do
  let w ← Bridge.Worker.newReplay taskQueue workflowId history
  replayLoop w codecs { workflows, taskQueue } ∅ { activations := 0, problems := #[] }

/-- Fetch the history of the latest run of `workflowId` from the server at
`target` and write it to `file` (encoded `temporal.api.history.v1.History`). -/
def recordHistory (target «namespace» workflowId : String) (file : System.FilePath)
    (runId : String := "") : IO Unit := do
  let client ← Client.connect target «namespace» "lean-temporal-sdk-history"
  let h : WorkflowHandle Payload := { client, workflowId, runId, output := .payload }
  IO.FS.writeBinFile file (← h.fetchHistory)

end Temporal
