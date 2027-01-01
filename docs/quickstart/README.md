# hello-temporal

The package of the developer guide's Quickstart: a workflow and an activity (`HelloTemporal.lean`), a worker
(`Worker.lean`) and a starter (`Starter.lean`). Copy this directory to start
a project of your own, then follow the quickstart from "Build".

In this repository, `docs/examples` compiles these modules so the guide can
show them, and `scripts/quickstart-test.sh` builds a copy from an empty
directory and runs it against `temporal server start-dev` (CI). Keep
`lakefile.toml` and `lean-toolchain` identical to the blocks that show them
in `docs/Guide/Quickstart.lean`; the script checks it.
