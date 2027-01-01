import Lake
open Lake DSL

/-! A minimal package that adds the SDK with `require` alone, as a user's
would: no link arguments, no cargo step. Built and run by
`scripts/dependent-test.sh`. -/

package «dependent-test» where
  -- Share the SDK's checkout of its own dependencies instead of cloning
  -- and building them again; a user's package leaves this out.
  packagesDir := "../../.lake/packages"

require «lean-temporal-sdk» from "../.."

lean_exe «dependent-test» where
  root := `Main
