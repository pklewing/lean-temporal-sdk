import Lake
open Lake DSL

/-! The guide's Lean examples: code that the guide shows, compiled
against the SDK in this repository. Verso builds the modules here with
SubVerso's extractor and shows parts of them marked by `-- ANCHOR: name` and
`-- ANCHOR_END: name` comments. An example that stops compiling fails the
guide's build. -/

package «lean-temporal-guide-examples» where
  leanOptions := #[⟨`autoImplicit, false⟩]
  -- Share the SDK's checkout and build of its dependencies, so the generated
  -- protos are not built a second time.
  packagesDir := "../../.lake/packages"

require «lean-temporal-sdk» from "../.."

-- The revision Verso's own manifest pins at the tag in `../lakefile.lean`;
-- update both together.
require subverso from git "https://github.com/leanprover/subverso" @ "0076a9e8a3670d83c54c93414b2b26d3a8aba08d"

@[default_target]
lean_lib GuideExamples where
  globs := #[.andSubmodules `GuideExamples]

/-- The package of the first quickstart, in `../quickstart`: the files a
reader writes, compiled here so the guide can show them, and built and run
as a package of its own by `scripts/quickstart-test.sh`. -/
@[default_target]
lean_lib Quickstart where
  srcDir := "../quickstart"
  roots := #[`HelloTemporal, `Worker, `Starter]
