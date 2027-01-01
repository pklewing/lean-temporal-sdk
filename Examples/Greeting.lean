import Examples.GreetingWorkflows

/-!
# Example worker

Runs the workflows and activities of `Examples.GreetingWorkflows`.

```bash
lake exe greeting-worker &
temporal workflow execute --type greeting --task-queue lean-greeting --input '"Lean"'
```

With `TEMPORAL_DEPLOYMENT_NAME` and `TEMPORAL_BUILD_ID` set, the worker runs
that version of a worker deployment (see `scripts/integration-test.sh`,
`check_versioning`). With `LEAN_PAYLOAD_CODEC=xor-example`, it encodes every
payload with the example codec `xorCodec` (`check_codec`).
-/

open Temporal

def main : IO Unit := do
  -- TEMPORAL_ADDRESS, TEMPORAL_TLS_*, TEMPORAL_API_KEY as for the temporal CLI.
  let connection ← ConnectionOptions.fromEnv
  let taskQueue := (← IO.getEnv "TEMPORAL_TASK_QUEUE").getD "lean-greeting"
  -- TEMPORAL_MAX_CACHED_WORKFLOWS=0 forces a full replay on every task (used in CI).
  let maxCachedWorkflows := ((← IO.getEnv "TEMPORAL_MAX_CACHED_WORKFLOWS") >>= String.toNat?).getD 1000
  let «namespace» := (← IO.getEnv "TEMPORAL_NAMESPACE").getD "default"
  -- TEMPORAL_DEPLOYMENT_NAME and TEMPORAL_BUILD_ID turn on worker deployment
  -- versioning; workflow types without a behavior of their own auto-upgrade.
  let deployment := match ← IO.getEnv "TEMPORAL_DEPLOYMENT_NAME", ← IO.getEnv "TEMPORAL_BUILD_ID" with
    | some deploymentName, some buildId =>
      some { deploymentName, buildId, defaultBehavior := .autoUpgrade : DeploymentOptions }
    | _, _ => none
  -- LEAN_PAYLOAD_CODEC=xor-example encodes every payload with `xorCodec`.
  let codecs := if (← IO.getEnv "LEAN_PAYLOAD_CODEC") == some "xor-example" then [xorCodec] else []
  runWorker { connection, «namespace», taskQueue, maxCachedWorkflows, deployment, codecs, verbose := true }
    exampleWorkflows exampleActivities
