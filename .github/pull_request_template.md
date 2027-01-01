## What and why

<!-- What this changes and why. Link the issue it closes, if there is one. -->

## How it was checked

<!-- Tests added or run: lake test, harness or replay tests, the integration
test, a proof. Say if something could not be checked (for example macOS). -->

## Checklist

- [ ] Workflow code stays pure; IO is in activities
- [ ] Tests cover new behavior (`Tests/`, or `scripts/integration-test.sh`)
- [ ] No `sorry`; proofs are about the code that runs
- [ ] User-visible changes noted under *Unreleased* in `CHANGELOG.md`
- [ ] The guide (`docs/`) or README updated where behavior changed
