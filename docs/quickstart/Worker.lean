import HelloTemporal

open Temporal HelloTemporal

-- ANCHOR: worker
/-- Polls the task queue `hello-temporal` and runs the workflow and the
activity, until stopped with Ctrl-C. -/
def main : IO Unit := do
  -- localhost:7233 unless TEMPORAL_ADDRESS (and TLS or an API key) are set,
  -- as for the `temporal` CLI.
  let connection ← ConnectionOptions.fromEnv
  IO.println "Worker started on task queue hello-temporal; Ctrl-C to stop."
  runWorker { connection, taskQueue := "hello-temporal" } #[greeting] #[composeGreeting]
-- ANCHOR_END: worker
