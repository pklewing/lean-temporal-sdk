#!/usr/bin/env bash
# Checks that the public files stand on their own: no file outside the
# maintainers' notes names a planning ID (story, sprint or epic), links a note
# with a wikilink, or points into the notes folder. Comments say the reason in
# place instead. Run by CI; no build needed.
set -euo pipefail
cd "$(dirname "$0")/.."

self='scripts/check-public-tree.sh'
pattern='\b(SP|S|E)-[0-9]+\b|\[\[(SP|S|E)-|\bproject/'

# Tracked files only, binary files skipped (-I). grep exits 1 for a batch
# without a match, so the check looks at the output, not the exit code.
found=$(git ls-files -z -- . ":!:project/" ":!:${self}" \
  | xargs -0 grep -nIE "$pattern" -- || true)
if [ -n "$found" ]; then
  echo "$found"
  echo "error: the files above name planning IDs or the notes folder;" >&2
  echo "       say the reason in place instead" >&2
  exit 1
fi
echo "ok: no planning IDs or references to the notes folder"
