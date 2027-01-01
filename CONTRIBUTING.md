# Contributing

This project is an early prototype. Issues and pull requests are welcome:
open an issue with one of the templates (bug or feature), and a pull request
with the template's checklist. Report security problems privately, as
described in [SECURITY.md](SECURITY.md).

Start with the [developer guide](https://pklewing.github.io/lean-temporal-sdk/)
(source in [`docs/`](docs/)) to use the SDK. The guide is a Verso manual in
`docs/`; its Lean examples are in `docs/examples/` and are compiled against
the SDK when the guide is built (`scripts/docs.sh`, also in CI).

## How to contribute

1. **Open an issue first** for anything larger than a small fix, so that the
   approach can be agreed before you write the code. Bugs and feature
   requests have their own issue templates.
2. **Work on a branch** of your fork, named after the change
   (`fix-timer-cancel`, `client-list-filter`).
3. **Open a pull request** against `main` and fill in the template: what
   changes and why, and how you checked it. Keep one change per pull
   request.
4. **CI must be green.** The workflow `CI` builds the library and the bridge
   and runs the unit, harness, purity, replay, dependent-package,
   integration and quickstart tests on Linux; `Docs` builds the guide. CI
   runs on Linux only: for changes to linking, the Lake build or the bridge,
   say in the pull request whether you could run `scripts/macos-test.sh` on
   a Mac.
5. Pull requests are **squash-merged** by a maintainer once CI is green and
   the review is done.

## Code rules

- Keep workflow code pure: anything that touches the outside world belongs in
  an activity.
- New interpreter behavior needs a case in `Tests/Main.lean` (no server
  needed); new end-to-end behavior a case in `scripts/integration-test.sh`.
- Do not edit `Temporal/Proto/Generated.lean` by hand; change
  `scripts/gen-protos.sh` and regenerate.
- The Rust bridge stays a thin, blocking C ABI. Logic goes into Lean. CI
  checks it with `cargo fmt --check` and
  `cargo clippy --release --locked -- -D warnings` (run both in `bridge/`).
- Note user-visible changes under *Unreleased* in `CHANGELOG.md`.
- Proofs have no `sorry` and are about the code that runs.
- Lean version: `lean-toolchain` at the root, in `docs/` and in
  `docs/examples/` name the same release; bump them together with Verso and
  SubVerso, as described in [RELEASING.md](RELEASING.md#lean-version-bump).
- By contributing you agree that your contribution is licensed under the MIT
  License of this repository.

## Building and testing

Requirements: Lean via `elan` (the version in `lean-toolchain`), a Rust
toolchain, a C compiler (on macOS: the Xcode command line tools).

```bash
lake build                             # first build: ~10 min (generated protos)
lake test                              # unit tests of the interpreter, no server
lake build Tests.Purity                # workflow code reaches no escape hatch
scripts/harness-test.sh                # the test harness's tests alone; checks they link no bridge
lake build greeting-worker replay-test client-test   # also builds the Rust bridge (Lake runs cargo)
lake exe replay-test                   # replays Tests/histories/*.binpb, no server
scripts/integration-test.sh            # builds its binaries first; needs the `temporal` CLI; with a Python that
                                       # has temporalio, also tests failures across SDKs
scripts/dependent-test.sh              # a package that only `require`s this one builds and loads the bridge
scripts/quickstart-test.sh             # the guide's first quickstart (docs/quickstart) from an empty directory,
                                       # against a dev server
scripts/docs.sh                        # the developer guide (docs/), with its examples
```

Executables link the Rust bridge (`bridge/`), which Lake builds with
`cargo build --release` (`lake build bridge`) whenever its sources or the
Lean toolchain change; the library alone needs no Rust.

CI (`.github/workflows/ci.yml`) runs all of this on Linux, including the
integration test and the first quickstart against `temporal server start-dev`;
the workflow `Docs` builds the guide. On a Mac,
`scripts/macos-test.sh` runs the same steps, with timings and a log per step
(`--setup-python` once for the cross-SDK part, `--no-integration` without the
server).

### Regenerating the protobuf types

```bash
scripts/gen-protos.sh <sdk-rust checkout> <protoc-gen-lean4>
```

Needs `protoc` ≥ 24 (`PROTOC=...` to override) and Python with `protobuf`.
The script works around two issues of `protoc-gen-lean4` v0.4.0 (unqualified
`deprecated` attributes on enum values; instance names that clash across
modules). From the WorkflowService and history files, which are far larger
than what the SDK uses, `scripts/subset-protos.py` keeps only the listed
messages (start, history, describe; the events that close a run) and what
they reference, unchanged on the wire. Details in the scripts.

## Releasing

The steps of a release (version places, changelog, tag) are in
[RELEASING.md](RELEASING.md).
