# CLAUDE.md – lean-temporal-sdk

Prototype Temporal SDK for Lean 4 on the Rust Core SDK. How to contribute is
in [CONTRIBUTING.md](CONTRIBUTING.md), how to release in
[RELEASING.md](RELEASING.md).

## Build and test
```bash
lake build && lake test
lake build Tests.Purity                # workflow code reaches no escape hatch
scripts/harness-test.sh                # test harness tests, in an executable without the bridge
lake build greeting-worker replay-test client-test   # Lake builds the bridge (cargo)
scripts/dependent-test.sh              # a package that only requires this one
scripts/quickstart-test.sh             # the guide's first quickstart (docs/quickstart) vs. a dev server
scripts/docs.sh                        # the developer guide (docs/), with its examples
(cd bridge && cargo fmt --check && cargo clippy --release --locked -- -D warnings)   # bridge lints, as in CI
lake exe replay-test                   # replays Tests/histories, no server
scripts/integration-test.sh            # builds its binaries first; needs the temporal CLI; cross-SDK part needs
                                       # PYTHON with Tests/python/requirements.txt
scripts/macos-test.sh                  # all of the above, on a Mac (CI is Linux only)
scripts/cloud-smoke-test.sh            # against Temporal Cloud; TEMPORAL_* variables, see the script
```
- Cold `lake build` takes ~10 min (generated protos); CI caches `.lake`.

## Code rules
- Keep workflow code pure; IO belongs in activities.
- Keep the Rust bridge a thin blocking C ABI; logic goes into Lean.
- Do not edit `Temporal/Proto/Generated.lean`; change `scripts/gen-protos.sh`
  and regenerate (needs protoc ≥ 24 and the `protoc-gen-lean4` plugin).
- Proofs without `sorry`, about the code that runs.
- Code comments say the reason in place; they name no issues, tickets or
  planning IDs (CI checks this, `scripts/check-public-tree.sh`).
- English everywhere; note user-visible changes under *Unreleased* in
  `CHANGELOG.md`.
