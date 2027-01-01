# Releasing

How a version of lean-temporal-sdk is released. Tags and GitHub releases are
made by the maintainer.

## Versions

- [Semantic Versioning](https://semver.org/), `v0.MINOR.PATCH` before 1.0: a
  minor version may change APIs, a patch version does not.
- New workflow steps are additive (`#check_workflow_api`); they need no
  breaking version.
- The version is in `lakefile.lean` (`version := v!"…"`) and
  `bridge/Cargo.toml`; both carry the same number.

## Checklist

1. CI is green on `main`, including `cargo deny check licenses` (licenses of
   every Rust crate linked into the bridge, `bridge/deny.toml`).
2. `scripts/macos-test.sh` passed on a Mac for this commit (CI runs on Linux
   only).
3. `CHANGELOG.md`: move the entries under *Unreleased* to a new version
   section with the date, and update the links at the end.
4. Set the version in `lakefile.lean`, `bridge/Cargo.toml` (and its entry in
   `bridge/Cargo.lock`), the default `WorkerOptions.buildId`
   (`Temporal/Worker.lean`), the README's `require` example and status
   line, and the quickstart's `rev` in `docs/quickstart/lakefile.toml` and in
   the block that shows it in `docs/Guide/Quickstart.lean`
   (`scripts/quickstart-test.sh` checks that both agree).
5. Merge these changes through a pull request (`Release vX.Y.Z`).
6. Tag the merge commit on `main` and push the tag:
   `git tag -a vX.Y.Z -m "vX.Y.Z" <sha> && git push origin vX.Y.Z`.
7. Create a GitHub release for the tag with the CHANGELOG section as its text.

## Developer guide (GitHub Pages)

The guide in `docs/` is built by the workflow `Docs`
(`.github/workflows/docs.yml`) on every pull request and push, and uploaded
as the artifact `guide-html`. On a push to `main` its job `deploy` publishes
it to GitHub Pages; it is skipped while the repository is private. A release
needs no step of its own: the guide on Pages follows `main`.

Turning Pages on (once, when the repository is public):
1. Settings → Pages → Build and deployment → Source: **GitHub Actions**.
2. Start the workflow `Docs` on `main` (Actions → Docs → Run workflow), or
   merge any pull request. Re-running a run from before the repository was
   public does not deploy: it keeps that run's event, which says private.
3. Check <https://pklewing.github.io/lean-temporal-sdk/> and the link in the
   README.

## Lean version bump

`lean-toolchain` at the root, in `docs/` and in `docs/examples/` name the
same Lean release. Bump them together, set Verso in `docs/lakefile.lean` to
the tag of that release (Verso has one per Lean release), and SubVerso in
`docs/examples/lakefile.lean` to the revision Verso's `lake-manifest.json`
pins at that tag; then run `lake update` in `docs/` and `docs/examples/`.

## Reservoir

[Reservoir](https://reservoir.lean-lang.org) lists public Lean packages on
GitHub automatically once they meet its
[inclusion criteria](https://reservoir.lean-lang.org/inclusion-criteria)
(among them at least two GitHub stars); there is nothing to submit. Its builds need only Lake:
the default target is the library, and only executables link the Rust
bridge.
