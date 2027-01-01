#!/usr/bin/env bash
# Runs the guide's first quickstart: copies the package in
# docs/quickstart to an empty directory, builds it with `lake build` as a
# reader would, starts `temporal server start-dev`, the worker and the
# starter, and checks the result; then starts the workflow with the
# `temporal` CLI as the guide shows. Also checks that the files the guide
# shows outside Verso's compiled examples (`lakefile.toml`,
# `lean-toolchain`) are the files of docs/quickstart.
#
# Two changes to the reader's package: the SDK is required by path (this
# checkout, not the git revision in lakefile.toml), and the package shares
# this checkout's packages directory, so the SDK's dependencies and generated
# protos are not built again. Needs `lake`, `cargo` and `temporal` on PATH;
# port 7233 must be free.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
src="$root/docs/quickstart"
guide="$root/docs/Guide/Quickstart.lean"
LOG_DIR=${LOG_DIR:-/tmp}
SERVER_LOG="$LOG_DIR/lean-temporal-quickstart-server.log"
WORKER_LOG="$LOG_DIR/lean-temporal-quickstart-worker.log"
BUILD_LOG="$LOG_DIR/lean-temporal-quickstart-build.log"

# macOS has no `timeout` by default: use coreutils' gtimeout, else a perl shim.
if ! command -v timeout >/dev/null 2>&1; then
  if command -v gtimeout >/dev/null 2>&1; then
    timeout() { gtimeout "$@"; }
  else
    timeout() { perl -e 'alarm shift; exec @ARGV' "$@"; }
  fi
fi

# The guide's code blocks that show a file of the package must be that file.
# A plain code block in the chapter is the lines between two lines "```".
guide_block() {
  awk -v first="$1" '
    /^```$/ { if (inside) { if (found) exit; inside = 0; next } inside = 1; n = 0; next }
    inside { n++; if (n == 1 && $0 == first) found = 1; if (found) print }
  ' "$guide"
}
for f in lakefile.toml lean-toolchain; do
  if ! diff -u <(guide_block "$(head -1 "$src/$f")") "$src/$f"; then
    echo "FAIL guide: the block for $f in docs/Guide/Quickstart.lean differs from docs/quickstart/$f"
    exit 1
  fi
done
if [[ "$(cat "$src/lean-toolchain")" != "$(cat "$root/lean-toolchain")" ]]; then
  echo "FAIL quickstart: docs/quickstart/lean-toolchain differs from the SDK's lean-toolchain"
  exit 1
fi
echo "PASS guide shows docs/quickstart's lakefile.toml and lean-toolchain"

work="$(mktemp -d)"
cleanup() {
  [[ -n "${WORKER_PID:-}" ]] && kill "$WORKER_PID" 2>/dev/null || true
  [[ -n "${SERVER_PID:-}" ]] && kill "$SERVER_PID" 2>/dev/null || true
  [[ -n "${CLI_CONFIG:-}" ]] && rm -f "$CLI_CONFIG" || true
  rm -rf "$work"
}
trap cleanup EXIT

# The reader's directory: the package's files, nothing else.
pkg="$work/hello-temporal"
mkdir -p "$pkg"
cp "$src"/lakefile.toml "$src"/lean-toolchain "$src"/*.lean "$pkg/"
python3 - "$pkg/lakefile.toml" "$root" <<'EOF'
import re, sys
path, root = sys.argv[1], sys.argv[2]
text = open(path).read()
new = re.sub(r'git = "[^"]*"\nrev = "[^"]*"\n', f'path = "{root}"\n', text)
assert new != text, "lakefile.toml: no git requirement of the SDK found"
# Top-level keys come before the first table.
new = new.replace("\n\n[[require]]", f'\npackagesDir = "{root}/.lake/packages"\n\n[[require]]', 1)
open(path, "w").write(new)
EOF

cd "$pkg"
if ! lake build >"$BUILD_LOG" 2>&1; then
  tail -40 "$BUILD_LOG"; echo "FAIL build: lake build in the quickstart package"; exit 1
fi
echo "PASS build quickstart package (lake build)"

# As in scripts/integration-test.sh: ignore the user's temporal CLI
# configuration, and use 127.0.0.1 (the dev server listens on one address).
while IFS= read -r v; do unset "$v"; done < <(compgen -e | grep '^TEMPORAL_')
CLI_CONFIG=$(mktemp)
export TEMPORAL_CONFIG_FILE="$CLI_CONFIG" TEMPORAL_ENV_FILE="$CLI_CONFIG"
export TEMPORAL_ADDRESS=127.0.0.1:7233

temporal server start-dev --headless --log-level warn --ip 127.0.0.1 >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 180); do
  timeout 5 temporal operator cluster health >/dev/null 2>&1 && break
  kill -0 "$SERVER_PID" 2>/dev/null || break
  sleep 1
done
if ! timeout 10 temporal operator cluster health >/dev/null 2>&1; then
  tail -40 "$SERVER_LOG"; echo "FAIL dev server not healthy (another server on 7233?)"; exit 1
fi
echo "PASS dev server healthy"

lake exe worker >"$WORKER_LOG" 2>&1 &
WORKER_PID=$!

fail() { echo "FAIL $1"; echo "--- worker log ---"; cat "$WORKER_LOG"; exit 1; }

out="$(timeout 120 lake exe starter Lean 2>&1)" || fail "lake exe starter Lean: $out"
echo "$out"
grep -qx "Started workflow hello-Lean" <<<"$out" || fail "starter: no line 'Started workflow hello-Lean'"
grep -qx "Result: Hello, Lean!" <<<"$out" || fail "starter: no line 'Result: Hello, Lean!'"
echo "PASS lake exe starter Lean"

out="$(timeout 60 temporal workflow execute --type greeting --task-queue hello-temporal \
  --input '"Temporal"' -o json)" || fail "temporal workflow execute: $out"
grep -q '"Hello, Temporal!"' <<<"$out" || fail "temporal workflow execute: no result \"Hello, Temporal!\" in $out"
echo "PASS temporal workflow execute --type greeting"
