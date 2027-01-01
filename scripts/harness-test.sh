#!/usr/bin/env bash
# Builds and runs harness-test: the tests of the workflow test harness
# `Temporal.Testing`, in an executable that imports no bridge. Fails if the
# executable links the bridge anyway (a symbol `ltb_*`), so the harness stays
# usable without Rust.
set -euo pipefail
cd "$(dirname "$0")/.."

lake build harness-test
exe=.lake/build/bin/harness-test
if nm "$exe" | grep -q 'ltb_'; then
  echo "harness-test links the bridge (symbols ltb_*); Temporal.Testing must not import it" >&2
  exit 1
fi
"$exe"
