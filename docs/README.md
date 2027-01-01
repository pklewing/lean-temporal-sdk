# Developer guide

The user guide of the Lean Temporal SDK, a [Verso](https://github.com/leanprover/verso)
manual. It will be published on GitHub Pages at
<https://pklewing.github.io/lean-temporal-sdk/> once the repository is public.

- `Guide.lean`, `Guide/`: the text, one module per chapter.
- `quickstart/`: the package the first quickstart builds, file for file.
  `examples/` compiles its modules, and `scripts/quickstart-test.sh` builds
  it from an empty directory and runs it against a dev server (CI).
- `examples/`: the Lean code the guide shows, a package that requires the SDK.
  Parts are marked with `-- ANCHOR: name` / `-- ANCHOR_END: name` and shown
  with an `anchor name` code block; the block must match the file, so the
  guide cannot drift from code that compiles.

Build from the repository root (needs `elan`):

```bash
scripts/docs.sh           # writes docs/_out/html-multi
scripts/docs.sh --serve   # and serves it on http://localhost:8000
```

CI builds the guide on every pull request (workflow `Docs`) and uploads it as
the artifact `guide-html`.
