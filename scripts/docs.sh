#!/usr/bin/env bash
# Builds the developer guide: first the guide's Lean examples in
# docs/examples (against the SDK in this repository), then the Verso site in
# docs/, written to docs/_out/html-multi. Needs `elan` and `lake` on PATH;
# Verso runs `elan run … lake build` in docs/examples itself as well.
#
#   scripts/docs.sh            build the site
#   scripts/docs.sh --serve    build it, then serve it on http://localhost:8000
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"

echo "== Guide examples (docs/examples)"
(cd "$root/docs/examples" && lake build)

echo "== Guide site (docs)"
cd "$root/docs"
lake build
rm -rf _out
lake exe guide --output _out
echo "Site written to docs/_out/html-multi"

if [[ "${1:-}" == "--serve" ]]; then
  exec python3 -m http.server --directory _out/html-multi 8000
fi
