#!/usr/bin/env bash
# Smoke test against a real server, e.g. Temporal Cloud: starts the
# example worker on a fresh task queue and runs `client-test smoke` (an
# activity, signal-with-start, query, update, describe, list). Run it on your
# own machine; keys stay in your environment and are never printed.
#
# Configure with the temporal CLI's variables, e.g. for Temporal Cloud:
#   TEMPORAL_NAMESPACE=my-ns.my-account
#   TEMPORAL_ADDRESS=my-ns.my-account.tmprl.cloud:7233   (the namespace endpoint)
#   with an API key:   TEMPORAL_API_KEY=...
#   or mutual TLS:     TEMPORAL_TLS_CERT_PATH=client.pem TEMPORAL_TLS_KEY_PATH=client.key
# A namespace accepts either API keys or mutual TLS, not both (unless Temporal
# support enables both; then API keys need the regional endpoint
# <region>.<cloud>.api.temporal.io:7233). To test both, use two namespaces or
# switch one namespace's authentication method between the runs.
# Workflows it starts complete within seconds and stay in the namespace's
# history until its retention period ends.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${TEMPORAL_ADDRESS:?set TEMPORAL_ADDRESS (see the comment at the top of this script)}"
: "${TEMPORAL_NAMESPACE:?set TEMPORAL_NAMESPACE (e.g. my-ns.my-account)}"
if [[ -z "${TEMPORAL_API_KEY:-}" && -z "${TEMPORAL_TLS_CERT_PATH:-}" && "${TEMPORAL_TLS:-}" != "true" ]]; then
  echo "note: no TEMPORAL_API_KEY, client certificate or TEMPORAL_TLS=true: connecting without TLS" >&2
fi

if [[ "${SKIP_BUILD:-}" != 1 ]]; then
  lake build greeting-worker client-test  # builds the bridge too (cargo)
fi

# macOS has no `timeout` by default: use coreutils' gtimeout, else a perl shim.
if ! command -v timeout >/dev/null 2>&1; then
  if command -v gtimeout >/dev/null 2>&1; then
    timeout() { gtimeout "$@"; }
  else
    timeout() { perl -e 'alarm shift; exec @ARGV' "$@"; }
  fi
fi

export TEMPORAL_TASK_QUEUE="lean-smoke-$RANDOM$RANDOM"
WORKER_LOG=$(mktemp)
.lake/build/bin/greeting-worker >"$WORKER_LOG" 2>&1 &
WORKER_PID=$!
trap 'kill "$WORKER_PID" 2>/dev/null || true; rm -f "$WORKER_LOG"' EXIT

if timeout 300 .lake/build/bin/client-test smoke; then
  echo "PASS cloud smoke test"
else
  echo "FAIL cloud smoke test"; echo "--- worker log ---"; head -c 20000 "$WORKER_LOG"; exit 1
fi
