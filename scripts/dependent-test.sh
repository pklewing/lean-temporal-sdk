#!/usr/bin/env bash
# Builds Tests/dependent, a minimal package that adds the SDK with `require`
# alone (no link arguments, no cargo step), and runs its executable, which
# calls into the bridge. Needs `lake` and `cargo` on PATH; Lake builds
# the bridge if it is not up to date. The package resolves its dependencies
# afresh on every run, so a change to the SDK's lakefile is picked up.
set -euo pipefail

cd "$(dirname "$0")/../Tests/dependent"
rm -f lake-manifest.json
lake build dependent-test >/tmp/lean-temporal-dependent-build.log 2>&1 ||
  { tail -40 /tmp/lean-temporal-dependent-build.log; echo "FAIL build: dependent package (Tests/dependent)"; exit 1; }
echo "PASS build dependent package (require alone)"
.lake/build/bin/dependent-test
