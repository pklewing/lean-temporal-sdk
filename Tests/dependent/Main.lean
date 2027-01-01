import Temporal

/-! Loads the bridge from a package that only `require`s the SDK: a client
for a port where no server listens has to fail with the bridge's connection
error, which proves the bridge is linked and its Rust runtime starts. -/

def main : IO UInt32 := do
  try
    let _ ← Temporal.Bridge.Client.new { target := "127.0.0.1:1" } "dependent-test"
    IO.eprintln "FAIL: connected to a port where no server listens"
    return 1
  catch e =>
    -- The prefix the bridge gives a failed connection (bridge/src/lib.rs).
    if (toString e).startsWith "connection failed:" then
      IO.println s!"PASS bridge loaded ({e})"
      return 0
    IO.eprintln s!"FAIL: expected the bridge's connection error, got: {e}"
    return 1
