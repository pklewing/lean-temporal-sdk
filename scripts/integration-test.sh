#!/usr/bin/env bash
# End-to-end test: Temporal dev server + Lean greeting worker, driven by the
# temporal CLI and by the Lean client (Tests/Client.lean).
# Needs `temporal`, `cargo` and `lake` on PATH; builds `greeting-worker`,
# `replay-test` and `client-test` first, and with them the bridge (Lake runs
# cargo when the bridge is out of date), a no-op when they are up to
# date, and stops if that fails, so it never runs stale binaries.
# Histories are recorded through the Lean client.
set -euo pipefail

cd "$(dirname "$0")/.."
WORKER=.lake/build/bin/greeting-worker
REPLAY=.lake/build/bin/replay-test
CLIENT_TEST=.lake/build/bin/client-test
QUEUE=lean-greeting
# Build first: a binary whose rebuild failed must not run the tests.
lake build greeting-worker replay-test client-test >/tmp/lean-temporal-build.log 2>&1 ||
  { tail -40 /tmp/lean-temporal-build.log; echo "FAIL build: lake build greeting-worker replay-test client-test"; exit 1; }
echo "PASS build (binaries up to date)"

# Histories of this run, replayed at the end; CI uploads them as an artifact.
HISTORIES=${HISTORIES:-/tmp/lean-temporal-histories}
SERVER_LOG=/tmp/lean-temporal-server.log
WORKER_LOG=/tmp/lean-temporal-worker.log

cleanup() {
  [[ -n "${TLS_WORKER_PID:-}" ]] && kill "$TLS_WORKER_PID" 2>/dev/null || true
  [[ -n "${TLS_PROXY_PID:-}" ]] && kill "$TLS_PROXY_PID" 2>/dev/null || true
  [[ -n "${PY_WORKER_PID:-}" ]] && kill "$PY_WORKER_PID" 2>/dev/null || true
  [[ -n "${PY_CODEC_PID:-}" ]] && kill "$PY_CODEC_PID" 2>/dev/null || true
  [[ -n "${CODEC_WORKER_PID:-}" ]] && kill "$CODEC_WORKER_PID" 2>/dev/null || true
  [[ -n "${WORKER_PID:-}" ]] && kill "$WORKER_PID" 2>/dev/null || true
  [[ -n "${SERVER_PID:-}" ]] && kill "$SERVER_PID" 2>/dev/null || true
  [[ -n "${CLI_CONFIG:-}" ]] && rm -f "$CLI_CONFIG" || true
}
trap cleanup EXIT

# macOS has no `timeout` by default: use coreutils' gtimeout, else a perl shim.
if ! command -v timeout >/dev/null 2>&1; then
  if command -v gtimeout >/dev/null 2>&1; then
    timeout() { gtimeout "$@"; }
  else
    timeout() { perl -e 'alarm shift; exec @ARGV' "$@"; }
  fi
fi

# Ignore the user's temporal CLI configuration: a profile in temporal.toml
# or TEMPORAL_* variables with an API key or TLS (e.g. for Temporal Cloud)
# make the CLI and the workers (`ConnectionOptions.fromEnv`) use TLS against
# the plaintext dev server. The CLI reads an empty config file instead.
while IFS= read -r v; do unset "$v"; done < <(compgen -e | grep '^TEMPORAL_')
CLI_CONFIG=$(mktemp)
export TEMPORAL_CONFIG_FILE="$CLI_CONFIG" TEMPORAL_ENV_FILE="$CLI_CONFIG"
# The dev server listens on one address only; `localhost` can resolve to ::1
# first (macOS), so the server, the CLI, the workers and the Python scripts
# all use 127.0.0.1.
export TEMPORAL_ADDRESS=127.0.0.1:7233

# Custom search attributes for the client test (`Tests/Client.lean`). One task queue
# partition: a routing change (worker deployment versioning) has then
# reached the whole queue once one task was routed by it.
temporal server start-dev --headless --log-level warn --ip 127.0.0.1 \
  --search-attribute LeanTestKeyword=Keyword --search-attribute LeanTestInt=Int \
  --dynamic-config-value matching.numTaskqueueReadPartitions=1 \
  --dynamic-config-value matching.numTaskqueueWritePartitions=1 >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!
# Up to 3 minutes; stop early if the server exits, and show its log.
server_up=$SECONDS
for _ in $(seq 1 180); do
  timeout 5 temporal operator cluster health >/dev/null 2>&1 && break
  kill -0 "$SERVER_PID" 2>/dev/null || break
  sleep 1
done
if ! kill -0 "$SERVER_PID" 2>/dev/null; then
  echo "--- last lines of $SERVER_LOG ---"; tail -40 "$SERVER_LOG"
  echo "FAIL dev server exited (another server on 7233?)"; exit 1
elif ! timeout 10 temporal operator cluster health; then
  echo "--- last lines of $SERVER_LOG ---"; tail -40 "$SERVER_LOG"
  echo "FAIL dev server not healthy at $TEMPORAL_ADDRESS after $((SECONDS - server_up))s"; exit 1
fi
echo "PASS dev server healthy after $((SECONDS - server_up))s"

TEMPORAL_TASK_QUEUE=$QUEUE "$WORKER" >"$WORKER_LOG" 2>&1 &
WORKER_PID=$!

# Save the history of workflow LAST_ID (set by `check`/`check_entropy`) as
# $HISTORIES/$1.binpb: its latest run, or run $2.
record() {
  "$REPLAY" record "http://$TEMPORAL_ADDRESS" "$LAST_ID" "$HISTORIES/$1.binpb" ${2:+"$2"}
}

check() {
  local name="$1" input="$2" want="$3" type="${4:-greeting}"
  local out
  LAST_ID="$name-$RANDOM"
  out="$(timeout 60 temporal workflow execute --type "$type" --task-queue "$QUEUE" \
    --workflow-id "$LAST_ID" --input "$input" -o json)"
  echo "$out" | head -c 2000; echo
  if echo "$out" | grep -q "\"$want\""; then
    echo "PASS $name"
  else
    echo "FAIL $name: expected result \"$want\""
    echo "--- worker log ---"; cat "$WORKER_LOG"
    exit 1
  fi
}

# Workflow time, randomness and UUIDs (workflow `entropy`). The workflow sends
# its start time and UUID through an activity, so they are in history; on a
# replay it draws them again and reports whether they match the recorded ones.
check_entropy() {
  local name="$1" out res started uuid roll resumed now_ms
  LAST_ID="$name"
  out="$(timeout 60 temporal workflow execute --type entropy --task-queue "$QUEUE" \
    --workflow-id "$name" --input 6 -o json)"
  res="$(echo "$out" | grep -m1 -o 'started=[^"]*' || true)"
  echo "$name: $res"
  fail() { echo "FAIL $name: $1"; echo "$out" | head -c 2000; echo; echo "--- worker log ---"; cat "$WORKER_LOG"; exit 1; }
  [[ "$res" =~ ^started=([0-9]+)\ uuid=([0-9a-f-]+)\ roll=([0-9]+)\ resumed=([0-9]+)\ replay_consistent=(true|false)$ ]] \
    || fail "unexpected result"
  started="${BASH_REMATCH[1]}" uuid="${BASH_REMATCH[2]}" roll="${BASH_REMATCH[3]}" resumed="${BASH_REMATCH[4]}"
  [[ "${BASH_REMATCH[5]}" == true ]] || fail "values drawn on replay differ from the ones in history"
  [[ "$uuid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] || fail "not a version-4 UUID: $uuid"
  (( roll < 6 )) || fail "roll $roll not in [0, 6)"
  now_ms=$(( $(date +%s) * 1000 ))
  (( started <= now_ms && now_ms - started < 300000 )) || fail "workflow time $started is not close to now ($now_ms)"
  (( resumed - started >= 1000 )) || fail "time after the 1 s timer ($resumed) is not 1 s after the start ($started)"
  echo "PASS $name"
}

# Workflow `fanout`: three one-second activities started at once. One worker
# runs them in parallel, so the workflow takes about one second, not three.
check_fanout() {
  local name="$1" out res elapsed
  LAST_ID="$name"
  out="$(timeout 60 temporal workflow execute --type fanout --task-queue "$QUEUE" \
    --workflow-id "$name" --input 3 -o json)"
  res="$(echo "$out" | grep -m1 -o 'activities=[^"]*' || true)"
  echo "$name: $res"
  [[ "$res" =~ ^activities=3\ elapsed=([0-9]+)$ ]] \
    || { echo "FAIL $name: unexpected result"; echo "$out" | head -c 2000; cat "$WORKER_LOG"; exit 1; }
  elapsed="${BASH_REMATCH[1]}"
  (( elapsed >= 1000 && elapsed < 2500 )) \
    || { echo "FAIL $name: 3 x 1 s activities took ${elapsed} ms, not ~1 s"; cat "$WORKER_LOG"; exit 1; }
  echo "PASS $name (${elapsed} ms)"
}

# Workflow `deadline`: an activity of $2 ms races a 2 s timer; $3 must win.
check_deadline() {
  local name="$1" ms="$2" want="$3" out
  LAST_ID="$name"
  out="$(timeout 60 temporal workflow execute --type deadline --task-queue "$QUEUE" \
    --workflow-id "$name" --input "$ms" -o json)"
  if echo "$out" | grep -q "\"winner=$want\""; then
    echo "PASS $name (winner=$want)"
  else
    echo "FAIL $name: expected winner=$want"; echo "$out" | head -c 2000; cat "$WORKER_LOG"; exit 1
  fi
}

# Workflow `greet-pair`: two child `greeting` workflows (activity, then a 1 s
# timer) in parallel. In sequence they would take at least 2 s.
check_children() {
  local name="$1" out res elapsed
  LAST_ID="$name"
  out="$(timeout 60 temporal workflow execute --type greet-pair --task-queue "$QUEUE" \
    --workflow-id "$name" --input '"Pair"' -o json)"
  res="$(echo "$out" | grep -m1 -o 'Hello, Pair 1! [^"]*' || true)"
  echo "$name: $res"
  [[ "$res" =~ ^Hello,\ Pair\ 1!\ Hello,\ Pair\ 2!\ elapsed=([0-9]+)$ ]] \
    || { echo "FAIL $name: unexpected result"; echo "$out" | head -c 2000; cat "$WORKER_LOG"; exit 1; }
  elapsed="${BASH_REMATCH[1]}"
  (( elapsed >= 1000 && elapsed < 2000 )) \
    || { echo "FAIL $name: two 1 s children took ${elapsed} ms, not ~1 s"; cat "$WORKER_LOG"; exit 1; }
  echo "PASS $name (${elapsed} ms)"
}

# Workflow `order`: signals add items, a query reads them, an update is first
# rejected by its validator (no items), then approves the order and returns
# the item count; the workflow then greets the items.
check_order() {
  local name="$1" out
  LAST_ID="$name"
  fail() { echo "FAIL $name: $1"; echo "$out" | head -c 2000; echo; echo "--- worker log ---"; cat "$WORKER_LOG"; exit 1; }
  timeout 30 temporal workflow start --type order --task-queue "$QUEUE" --workflow-id "$name" >/dev/null
  out="$(timeout 30 temporal workflow query --workflow-id "$name" --name items -o json 2>&1)" || fail "query failed"
  # The worker sends `[]`; the CLI's JSON pretty-printer shows an empty array
  # as null (go.temporal.io/api payload_json.go, unmarshalArray).
  echo "$out" | tr -d ' \n' | grep -q '"queryResult":\[\(null\|\[\]\)\]' || fail "items before any signal are not []"
  out="$(timeout 30 temporal workflow update execute --workflow-id "$name" --name approve 2>&1)" \
    && fail "update without items was not rejected"
  echo "$out" | grep -q "the order has no items" || fail "rejection without the validator's reason"
  timeout 30 temporal workflow signal --workflow-id "$name" --name add --input '"A"' >/dev/null
  timeout 30 temporal workflow signal --workflow-id "$name" --name add --input '"B"' >/dev/null
  out="$(timeout 30 temporal workflow query --workflow-id "$name" --name items -o json 2>&1)" || fail "query failed"
  echo "$out" | tr -d ' \n' | grep -q '"queryResult":\[\["A","B"\]\]' || fail "items after two signals are not [A, B]"
  out="$(timeout 30 temporal workflow update execute --workflow-id "$name" --name approve -o json 2>&1)" \
    || fail "update failed"
  echo "$out" | tr -d ' \n' | grep -q '"result":2' || fail "update result is not 2"
  out="$(timeout 60 temporal workflow result --workflow-id "$name" -o json 2>&1)" || fail "no result"
  echo "$out" | grep -q '"Hello, A! Hello, B!"' || fail "unexpected result"
  echo "PASS $name"
}

# Workflow `local-greeting`: a local activity, then a flaky one that
# succeeds on its third attempt after two backoffs. Each backoff is longer than
# the call's local retry threshold, so it is a timer in history; the results
# are markers, and no activity task goes through the server.
check_local() {
  local name="$1" hist markers timers tasks
  check "$name" '"Lean"' 'Hello, Lean! Hello again, Lean! (attempt 3, local)' local-greeting
  hist="$(timeout 30 temporal workflow show --workflow-id "$LAST_ID" -o json)"
  markers="$(grep -c '"EVENT_TYPE_MARKER_RECORDED"' <<<"$hist" || true)"
  timers="$(grep -c '"EVENT_TYPE_TIMER_STARTED"' <<<"$hist" || true)"
  tasks="$(grep -c '"EVENT_TYPE_ACTIVITY_TASK_SCHEDULED"' <<<"$hist" || true)"
  echo "$name: markers=$markers timers=$timers activity_tasks=$tasks"
  [[ "$timers" == 2 && "$tasks" == 0 && "$markers" -ge 2 ]] ||
    { echo "FAIL $name: expected 2 backoff timers, local activity markers and no activity tasks"; exit 1; }
  echo "PASS $name (local activities, 2 backoff timers)"
}

# Workflow `countdown`: continues as new twice, then returns how many
# runs there were; the CLI's result follows the chain to the last run.
# FIRST_RUN is the first run, which ends with continue-as-new.
check_countdown() {
  local name="$1" out
  LAST_ID="$name"
  fail() { echo "FAIL $name: $1"; echo "$out" | head -c 2000; echo; echo "--- worker log ---"; cat "$WORKER_LOG"; exit 1; }
  out="$(timeout 30 temporal workflow start --type countdown --task-queue "$QUEUE" --workflow-id "$name" \
    --input '{"left":2}' -o json 2>&1)" || fail "start failed"
  FIRST_RUN="$(echo "$out" | tr -d ' \n' | grep -o '"runId":"[^"]*"' | head -1 | cut -d'"' -f4)"
  [[ -n "$FIRST_RUN" ]] || fail "no run id"
  out="$(timeout 60 temporal workflow result --workflow-id "$name" -o json 2>&1)" || fail "no result"
  echo "$out" | tr -d ' \n' | grep -q "\"runs\":3" || fail "result is not from the third run"
  echo "$out" | tr -d ' \n' | grep -q "\"firstRunId\":\"$FIRST_RUN\"" || fail "the chain lost the first run's id"
  echo "PASS $name"
}

# Failures across SDKs, with the Python worker in Tests/python if a
# Python with temporalio is available ($PYTHON, default python3): Lean
# workflow `cross-sdk` calls failing Python activities; Python workflow
# `py-calls-lean` calls a failing Lean activity and child workflow.
PYTHON=${PYTHON:-python3}
PY_LOG=/tmp/lean-temporal-python.log
start_python_worker() {
  if ! "$PYTHON" -c "import temporalio" 2>/dev/null; then
    echo "SKIP cross-SDK failures: no temporalio for $PYTHON (pip install -r Tests/python/requirements.txt)"
    return 1
  fi
  "$PYTHON" Tests/python/failures.py "$TEMPORAL_ADDRESS" >"$PY_LOG" 2>&1 &
  PY_WORKER_PID=$!
}

check_cross_sdk() {
  local name="$1" out want
  LAST_ID="$name"
  fail() { echo "FAIL $name: $1"; echo "$out" | head -c 3000; echo; echo "--- python log ---"; cat "$PY_LOG"; echo "--- worker log ---"; cat "$WORKER_LOG"; exit 1; }
  want="value_error=ValueError|true|bad input: Lean||details=1|trace=true crash=RuntimeError|false|crashed on Lean||details=0|trace=true"
  out="$(timeout 60 temporal workflow execute --type cross-sdk --task-queue "$QUEUE" \
    --workflow-id "$name" --input '"Lean"' -o json 2>&1)" || fail "workflow failed"
  echo "$out" | grep -qF "\"$want\"" || fail "Python failures did not arrive as expected"
  echo "PASS $name (Python -> Lean)"
}

check_python_calls_lean() {
  local name="$1" out want
  fail() { echo "FAIL $name: $1"; echo "$out" | head -c 3000; echo; echo "--- python log ---"; cat "$PY_LOG"; echo "--- worker log ---"; cat "$WORKER_LOG"; exit 1; }
  want="activity:ApplicationError|OutOfStock|True|widget is out of stock|['widget', 0] child:ApplicationError|OutOfStock|True|widget is out of stock|[]"
  out="$(timeout 60 temporal workflow execute --type py-calls-lean --task-queue python-failures \
    --workflow-id "$name" --input '"widget"' -o json 2>&1)" || fail "workflow failed"
  echo "$out" | grep -qF "\"$want\"" || fail "Lean failures did not arrive in Python as expected"
  # Non-retryable: one attempt, although Python's retry policy allows three.
  [[ "$(grep -c "start lean_out_of_stock" "$WORKER_LOG")" == 1 ]] || fail "lean_out_of_stock ran more than once"
  echo "PASS $name (Lean -> Python)"
}

# Payload codecs, with the Python workers in Tests/python/codec.py: a
# Lean worker with the example codec `xorCodec` on `lean-codec` and Python
# workers with the same codec, both directions (`client-test codec`); the
# server's history holds only encoded payloads; the run's history is recorded
# and replayed with the codec (replay-test replays `codec-*` histories with
# it). `json/protobuf` from Python reaches a Lean activity and the Lean client.
check_codec() {
  local id="codec-roundtrip-$RANDOM" out
  local codec_log=/tmp/lean-temporal-codec-worker.log py_log=/tmp/lean-temporal-python-codec.log
  fail() { echo "FAIL codec: $1"; echo "${out:-}" | head -c 3000; echo; echo "--- python log ---"; cat "$py_log"
           echo "--- codec worker log ---"; cat "$codec_log"; echo "--- worker log ---"; cat "$WORKER_LOG"; exit 1; }
  LEAN_PAYLOAD_CODEC=xor-example TEMPORAL_TASK_QUEUE=lean-codec "$WORKER" >"$codec_log" 2>&1 &
  CODEC_WORKER_PID=$!
  "$PYTHON" Tests/python/codec.py "$TEMPORAL_ADDRESS" >"$py_log" 2>&1 &
  PY_CODEC_PID=$!
  timeout 120 "$CLIENT_TEST" codec "$id" || fail "client-test codec"
  # The CLI shows metadata in base64: binary/xor-example, and no json/plain.
  out="$(timeout 10 temporal workflow show --workflow-id "$id" -o json)" || fail "cannot show $id"
  grep -q 'YmluYXJ5L3hvci1leGFtcGxl' <<<"$out" || fail "no encoded payload in the history"
  ! grep -q 'anNvbi9wbGFpbg' <<<"$out" || fail "a json/plain payload in the history"
  LAST_ID="$id"; record codec-roundtrip
  kill "$CODEC_WORKER_PID" "$PY_CODEC_PID" 2>/dev/null || true
  echo "PASS codec"
}

rm -rf "$HISTORIES"; mkdir -p "$HISTORIES"

check greeting-lean '"Lean"' 'Hello, Lean!'
record greeting-cached
check greeting-temporal '"Temporal"' 'Hello, Temporal!'
# Version 2 of greeting, behind patch `farewell`: a new run takes it.
check patch-v2 '"Lean"' 'Hello, Lean! Hello, Lean again!' greeting-v2
record patch-v2-cached


# Several runs at once: exercises the workflow cache and interleaved activations.
# Started one after another (each takes ~1 s because of its timer, so they
# overlap in the worker), then awaited one by one: concurrent CLI processes
# hang while connecting on macOS runners.
IDS=()
for i in 1 2 3; do
  id="parallel-$i-$RANDOM"
  IDS+=("$id")
  timeout 30 temporal workflow start --type greeting --task-queue "$QUEUE" \
    --workflow-id "$id" --input "\"Run $i\"" >/dev/null
done
for i in 1 2 3; do
  out="$(timeout 60 temporal workflow result --workflow-id "${IDS[$((i-1))]}" -o json 2>&1)" || true
  echo "$out" >"/tmp/lean-temporal-par-$i.log"
  echo "$out" | grep -q "\"Hello, Run $i!\"" || { echo "FAIL parallel-$i"; echo "$out"; cat "$WORKER_LOG"; exit 1; }
  echo "PASS parallel-$i"
done
LAST_ID="${IDS[0]}"; record greeting-parallel

check_entropy "entropy-$RANDOM"
record entropy-cached

check_fanout "fanout-$RANDOM"
record fanout-cached
check_deadline "deadline-activity-$RANDOM" 300 activity
record deadline-activity-cached
check_deadline "deadline-timer-$RANDOM" 4000 timer
record deadline-timer-cached
check_children "greet-pair-$RANDOM"
record greet-pair-cached
check_order "order-$RANDOM"
record order-cached
check_local "local-greeting-$RANDOM"
record local-greeting-cached
check_countdown "countdown-$RANDOM"
record countdown-last-cached
record countdown-first-cached "$FIRST_RUN"
CROSS_SDK=false
if start_python_worker; then
  CROSS_SDK=true
  check_cross_sdk "cross-sdk-$RANDOM"
  record cross-sdk-cached
  check_python_calls_lean "py-calls-lean-$RANDOM"
  check_codec
fi

# Worker deployment versioning: two versions of a deployment on their
# own task queue. A pinned run started on v1 finishes on v1 after v2 became
# current; an auto-upgrade run started on v1 moves to v2; a new run starts on
# v2. Which worker ran a task shows in its log (run ids of its activations).
check_versioning() {
  local q="lean-versioned-$RANDOM" dep="lean-deploy-$RANDOM" v1 v2 pinned auto fresh out
  local v1log=/tmp/lean-temporal-worker-v1.log v2log=/tmp/lean-temporal-worker-v2.log
  fail() {
    echo "FAIL versioning: $1"
    echo "--- v1 log ---"; cat "$v1log"; echo "--- v2 log ---"; cat "$v2log" 2>/dev/null; exit 1
  }
  set_current() {
    for _ in $(seq 1 30); do
      timeout 10 temporal worker deployment set-current-version --deployment-name "$dep" \
        --build-id "$1" --yes >/dev/null 2>&1 && return 0
      sleep 1
    done
    fail "cannot make $1 the current version"
  }
  # Read the CLI's whole output before grep: a grep that stops at its first
  # match closes the pipe, and under pipefail the CLI's SIGPIPE fails the
  # pipeline (uutils' timeout on Ubuntu 26.04 then exits with 13, silently).
  run_id() {
    local out
    out="$(timeout 10 temporal workflow describe --workflow-id "$1" -o json)" || fail "cannot describe $1" >&2
    [[ "$out" =~ \"runId\":\ *\"([^\"]+)\" ]] || fail "no run id for $1" >&2
    echo "${BASH_REMATCH[1]}"
  }
  # Wait until the run's first task is done (its run id is in the log).
  started_in() { for _ in $(seq 1 30); do grep -q "run=$1 " "$2" && return 0; sleep 1; done; fail "run $1 not started in $2"; }
  TEMPORAL_TASK_QUEUE=$q TEMPORAL_DEPLOYMENT_NAME=$dep TEMPORAL_BUILD_ID=v1 "$WORKER" >"$v1log" 2>&1 &
  v1=$!
  set_current v1
  pinned="pinned-$RANDOM"; auto="auto-$RANDOM"
  timeout 30 temporal workflow start --type release-pinned --task-queue "$q" --workflow-id "$pinned" >/dev/null
  timeout 30 temporal workflow start --type release-auto --task-queue "$q" --workflow-id "$auto" >/dev/null
  local pinned_run auto_run fresh_run
  pinned_run="$(run_id "$pinned")"; auto_run="$(run_id "$auto")"
  started_in "$pinned_run" "$v1log"; started_in "$auto_run" "$v1log"
  TEMPORAL_TASK_QUEUE=$q TEMPORAL_DEPLOYMENT_NAME=$dep TEMPORAL_BUILD_ID=v2 "$WORKER" >"$v2log" 2>&1 &
  v2=$!
  set_current v2
  # set-current-version returns before the new routing has reached the task
  # queue: wait until a new run's first task went to v2, then signal.
  fresh="fresh-$RANDOM"
  timeout 30 temporal workflow start --type release-pinned --task-queue "$q" --workflow-id "$fresh" >/dev/null
  fresh_run="$(run_id "$fresh")"
  started_in "$fresh_run" "$v2log"
  for id in "$pinned" "$auto" "$fresh"; do
    timeout 30 temporal workflow signal --workflow-id "$id" --name go >/dev/null
    out="$(timeout 60 temporal workflow result --workflow-id "$id" -o json)" || fail "$id did not complete"
    grep -q '"Hello, release!"' <<<"$out" || fail "$id did not complete"
  done
  grep -q "run=$pinned_run .*signal" "$v1log" || fail "pinned run did not finish on v1"
  grep -q "run=$pinned_run " "$v2log" && fail "pinned run moved to v2"
  grep -q "run=$auto_run .*signal" "$v2log" || fail "auto-upgrade run did not move to v2"
  grep -q "run=$fresh_run " "$v2log" || fail "new run did not start on v2"
  grep -q "run=$fresh_run " "$v1log" && fail "new run started on v1"
  out="$(timeout 10 temporal workflow describe --workflow-id "$pinned" -o json)" || fail "cannot describe $pinned"
  grep -q 'VERSIONING_BEHAVIOR_PINNED\|"Pinned"' <<<"$out" || fail "pinned run not reported as pinned"
  kill "$v1" "$v2"; wait "$v1" "$v2" 2>/dev/null || true
  echo "PASS versioning (pinned stays on v1, auto-upgrade moves to v2, new runs on v2)"
}

# The Lean client: typed start and result, describe, conflicts, failures.
check_client() {
  TEMPORAL_TASK_QUEUE=$QUEUE timeout 120 "$CLIENT_TEST" ||
    { echo "FAIL client test"; echo "--- worker log ---"; cat "$WORKER_LOG"; exit 1; }
}
check_client
check_versioning

# TLS, mutual TLS and API keys. The dev server has no TLS: a proxy
# (Tests/python/tls_proxy.py) terminates TLS with throwaway certificates,
# requires a client certificate and the API key, and forwards to the dev
# server. A second worker and the client connect through it, configured by
# the temporal CLI's environment variables; `client-test tls` also checks
# that leaving out any part is refused.
TLS_PORT=7240
TLS_DIR=$(mktemp -d)
if ! command -v openssl >/dev/null 2>&1 || ! "$PYTHON" -c "import hpack" 2>/dev/null; then
  echo "SKIP TLS: needs openssl and hpack for $PYTHON (pip install -r Tests/python/requirements.txt)"
else
  scripts/tls-test-certs.sh "$TLS_DIR"
  TLS_KEY="test-key-$RANDOM"
  "$PYTHON" Tests/python/tls_proxy.py --listen "$TLS_PORT" --upstream 7233 --cert "$TLS_DIR/server.pem" \
    --key "$TLS_DIR/server-key.pem" --client-ca "$TLS_DIR/ca.pem" --api-key "$TLS_KEY" \
    >/tmp/lean-temporal-tls-proxy.log 2>&1 &
  TLS_PROXY_PID=$!
  sleep 1
  tls_env=(TEMPORAL_ADDRESS="127.0.0.1:$TLS_PORT" TEMPORAL_TLS_CA_PATH="$TLS_DIR/ca.pem"
    TEMPORAL_TLS_SERVER_NAME=lean-test.local TEMPORAL_TLS_CERT_PATH="$TLS_DIR/client.pem"
    TEMPORAL_TLS_KEY_PATH="$TLS_DIR/client-key.pem" TEMPORAL_API_KEY="$TLS_KEY" TEMPORAL_TASK_QUEUE=lean-tls)
  env "${tls_env[@]}" "$WORKER" >/tmp/lean-temporal-tls-worker.log 2>&1 &
  TLS_WORKER_PID=$!
  # timeout before env: on macOS `timeout` may be the shell function above,
  # which env cannot run.
  timeout 120 env "${tls_env[@]}" "$CLIENT_TEST" tls && timeout 120 env "${tls_env[@]}" "$CLIENT_TEST" smoke ||
    { echo "FAIL TLS"; echo "--- TLS worker log ---"; cat /tmp/lean-temporal-tls-worker.log
      echo "--- TLS proxy log ---"; cat /tmp/lean-temporal-tls-proxy.log; exit 1; }
  kill "$TLS_WORKER_PID" "$TLS_PROXY_PID" 2>/dev/null || true
  echo "PASS TLS"
fi
rm -rf "$TLS_DIR"

# The cached worker must not have needed a replay. Core marks activations
# that only carry a query as replaying; the cached state answers them. A run
# the worker evicted (in this phase only closed runs are) is replayed to answer
# a query: that is expected.
if awk '/jobs=\[remove_from_cache\]/ { split($2, r, "="); evicted[r[2]] = 1 }
        /replaying=true/ && !/jobs=\[query\([^)]*\)\]/ { split($2, r, "="); if (!(r[2] in evicted)) bad = 1 }
        END { exit !bad }' "$WORKER_LOG"; then
  echo "FAIL cache: cached worker replayed a run"; cat "$WORKER_LOG"; exit 1
fi
echo "PASS cache (no replays)"

# Second worker without a workflow cache: every task replays the run's history
# from the start, so the interpreter must reproduce the same commands.
kill "$WORKER_PID"; wait "$WORKER_PID" 2>/dev/null || true
echo "--- cached worker log ---"; cat "$WORKER_LOG"
WORKER_LOG=/tmp/lean-temporal-worker-replay.log
TEMPORAL_MAX_CACHED_WORKFLOWS=0 TEMPORAL_TASK_QUEUE=$QUEUE "$WORKER" >"$WORKER_LOG" 2>&1 &
WORKER_PID=$!
check greeting-replay '"Replay"' 'Hello, Replay!'
record greeting-uncached
check patch-v2-replay '"Lean"' 'Hello, Lean! Hello, Lean again!' greeting-v2
record patch-v2-uncached
check_entropy "entropy-replay-$RANDOM"
record entropy-uncached
check_fanout "fanout-replay-$RANDOM"
record fanout-uncached
check_deadline "deadline-replay-$RANDOM" 300 activity
record deadline-uncached
check_children "greet-pair-replay-$RANDOM"
record greet-pair-uncached
check_order "order-replay-$RANDOM"
record order-uncached
check_local "local-greeting-replay-$RANDOM"
record local-greeting-uncached
check_countdown "countdown-replay-$RANDOM"
record countdown-last-uncached
record countdown-first-uncached "$FIRST_RUN"
if $CROSS_SDK; then
  check_cross_sdk "cross-sdk-replay-$RANDOM"
  record cross-sdk-uncached
fi
check_client
grep -q "replaying=true" "$WORKER_LOG" || { echo "FAIL replay: no replay happened"; cat "$WORKER_LOG"; exit 1; }
echo "PASS replay"
echo "--- replay worker log ---"; cat "$WORKER_LOG"

# Same-build replay: every history of this run must replay cleanly, offline.
echo "--- replaying the histories of this run ---"
"$REPLAY" "$HISTORIES" || { echo "FAIL replay of recorded histories"; exit 1; }
echo "PASS replay of recorded histories"
