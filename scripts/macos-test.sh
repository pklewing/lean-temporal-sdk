#!/usr/bin/env bash
# Run the CI steps on a Mac (CI runs on Linux only).
#
#   scripts/macos-test.sh                    all steps
#   scripts/macos-test.sh --no-integration   without the server test
#   scripts/macos-test.sh --setup-python     first create the Python venv for
#                                            the cross-SDK part, then all steps
#
# Each step's output goes to $LOG_DIR (default: a new folder under /tmp); the
# script stops at the first failing step and prints a summary with timings.
# Needs: elan (lake, lean), cargo, the temporal CLI, Xcode command line tools.
# The cross-SDK part of the integration test uses $PYTHON, or the venv made by
# --setup-python (temporalio needs Python >= 3.11; macOS's own python3 is
# older: `uv python install 3.13` or the python.org installer, or name one
# with PYTHON_FOR_VENV); without temporalio it is skipped.
# Written for the bash 3.2 that macOS ships.
set -euo pipefail

cd "$(dirname "$0")/.."

INTEGRATION=1
SETUP_PYTHON=0
for arg in "$@"; do
  case "$arg" in
    --no-integration) INTEGRATION=0 ;;
    --setup-python) SETUP_PYTHON=1 ;;
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $arg (see --help)" >&2; exit 2 ;;
  esac
done

LOG_DIR=${LOG_DIR:-/tmp/lean-temporal-macos-$(date +%Y%m%d-%H%M%S)}
VENV=${VENV:-${XDG_CACHE_HOME:-$HOME/.cache}/lean-temporal-sdk/pyenv}
mkdir -p "$LOG_DIR"

[[ "$(uname -s)" == Darwin ]] || echo "note: this script is meant for macOS; running anyway"

# --- prerequisites -----------------------------------------------------------
missing=0
need() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "missing: $1 ($2)"; missing=1
  fi
}
need lake "install elan: https://github.com/leanprover/elan"
need cargo "install Rust: https://rustup.rs"
[[ $INTEGRATION == 1 ]] && need temporal "curl -sSf https://temporal.download/cli.sh | sh"
if [[ "$(uname -s)" == Darwin ]] && ! xcrun --show-sdk-path >/dev/null 2>&1; then
  echo "missing: Xcode command line tools (xcode-select --install)"; missing=1
fi
[[ $missing == 0 ]] || exit 1

# A Python new enough for temporalio (>= 3.11): $PYTHON_FOR_VENV, else the
# newest python3.x on PATH (python.org installs them there), else one that uv
# installed, else Homebrew's.
find_python() {
  local p
  local uvpy=""
  if command -v uv >/dev/null 2>&1; then uvpy=$(uv python find '>=3.11' 2>/dev/null || true); fi
  for p in ${PYTHON_FOR_VENV:-} python3.14 python3.13 python3.12 python3.11 $uvpy \
           /opt/homebrew/bin/python3 /usr/local/bin/python3 python3; do
    if command -v "$p" >/dev/null 2>&1 &&
       "$p" -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>/dev/null; then
      command -v "$p"; return 0
    fi
  done
  return 1
}

if [[ $SETUP_PYTHON == 1 ]]; then
  if ! py=$(find_python); then
    echo "no Python >= 3.11 found (temporalio needs it; macOS's python3 is $(python3 -V 2>&1 | cut -d' ' -f2))."
    echo "Install one: the macOS installer from python.org, or uv"
    echo "  (curl -LsSf https://astral.sh/uv/install.sh | sh; uv python install 3.13),"
    echo "or name one: PYTHON_FOR_VENV=/path/to/python3 $0 --setup-python"
    exit 1
  fi
  echo "setting up Python venv in $VENV with $py ($("$py" -V 2>&1))"
  rm -rf "$VENV"
  "$py" -m venv "$VENV"
  "$VENV/bin/python" -m pip install --quiet --upgrade pip
  "$VENV/bin/python" -m pip install --quiet -r Tests/python/requirements.txt
fi
if [[ -z "${PYTHON:-}" && -x "$VENV/bin/python" ]]; then PYTHON="$VENV/bin/python"; fi
export PYTHON=${PYTHON:-python3}

echo "host:   $(uname -m), $(sw_vers -productVersion 2>/dev/null || uname -r)"
echo "commit: $(git rev-parse --short HEAD) ($(git rev-parse --abbrev-ref HEAD))$(git diff --quiet || echo ', uncommitted changes')"
echo "lean:   $(lake env lean --version 2>/dev/null | head -1 || echo '?')"
echo "logs:   $LOG_DIR"
echo

# --- steps -------------------------------------------------------------------
step() {
  local name="$1"; shift
  local log
  log="$LOG_DIR/$(echo "$name" | tr ' /' '--').log"
  local start=$SECONDS
  printf '%-34s ' "$name"
  if "$@" >"$log" 2>&1; then
    printf 'ok    %4ds\n' $((SECONDS - start))
  else
    printf 'FAIL  %4ds\n\n' $((SECONDS - start))
    echo "--- last lines of $log ---"
    tail -n 40 "$log"
    echo
    echo "FAILED: $name (full log: $log)"
    exit 1
  fi
}

step "bridge (lake build bridge, runs cargo)" lake build bridge
step "lake build" lake build
step "unit tests" lake test
step "test harness without the bridge" scripts/harness-test.sh
step "purity check" lake build Tests.Purity
step "worker, replay and client tests" lake build greeting-worker replay-test client-test
step "replay recorded histories" .lake/build/bin/replay-test Tests/histories
step "dependent package (require alone)" scripts/dependent-test.sh
if [[ $INTEGRATION == 1 ]]; then
  step "integration test" env HISTORIES="$LOG_DIR/histories" scripts/integration-test.sh
  step "first quickstart of the guide" env LOG_DIR="$LOG_DIR" scripts/quickstart-test.sh
fi

echo
echo "all steps passed in $((SECONDS / 60)) min $((SECONDS % 60)) s; results:"
# Unit tests, client checks (once per worker phase), replays, skipped parts.
grep -h -E '^[0-9]+/[0-9]+ passed|client: [0-9]+/[0-9]+ passed|histories, [0-9]+ failures|^SKIP' \
  "$LOG_DIR"/*.log 2>/dev/null | sed 's/^/  /' || true
