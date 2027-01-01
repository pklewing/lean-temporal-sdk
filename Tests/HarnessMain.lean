import Tests.Harness

/-!
`harness-test`: the harness tests on their own, in an executable that
imports no bridge. CI checks that it links no bridge symbol.
-/

def main : IO UInt32 := do
  return if ← HarnessTests.harnessTests then 0 else 1
