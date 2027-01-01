import Lake
open Lake DSL

/-! The developer guide, a Verso manual. Its own package, so that
users of the SDK pull in no Verso: the SDK's `require`s stay as they are.

The guide's Lean examples live in the package `examples/`, which requires the
SDK; Verso compiles them there and shows them by anchor
(`verso.exampleProject`). Build with `scripts/docs.sh`. -/

package «lean-temporal-guide» where
  leanOptions := #[⟨`autoImplicit, false⟩]

-- Verso has a tag per Lean release; keep it at the version in
-- `lean-toolchain` (see CONTRIBUTING.md, "Lean version").
require verso from git "https://github.com/leanprover/verso" @ "v4.32.0"

lean_lib Guide where
  roots := #[`Guide]

/-- Writes the HTML site: `lake exe guide --output _out`. -/
@[default_target]
lean_exe guide where
  root := `GuideMain
  supportInterpreter := true
