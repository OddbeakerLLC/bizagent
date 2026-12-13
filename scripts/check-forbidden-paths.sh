#!/usr/bin/env bash
# check-forbidden-paths.sh — refuse operational paths in a tree that is headed
# for the PUBLIC repo. Single source of truth for the forbidden-path list; used
# by hooks/pre-push (per outgoing commit) and by CI (HEAD tree).
#
# Usage: check-forbidden-paths.sh [tree-ish]     (default: HEAD)
# Exit 0 = clean, 1 = forbidden paths present, 2 = usage/environment error.
set -u

REV="${1:-HEAD}"
[ -n "$REV" ] || { echo "check-forbidden-paths: usage: check-forbidden-paths.sh <tree-ish>" >&2; exit 2; }
git cat-file -e "$REV^{tree}" 2>/dev/null || { echo "check-forbidden-paths: not a tree: $REV" >&2; exit 2; }

# Paths that must never appear in any commit pushed to the public repo.
# Keep this list in sync with docs/NEVER-PUBLIC.md.
# gmail-watch: private-only overlay module — lives in the live hub / private
# ops repo only, never in the public framework (see docs/NEVER-PUBLIC.md).
# sandbox/protocol-v2: private-only spike (removed from public 2026-12-13;
# preserved in the private ops repo next to its hub-side spec doc).
FORBIDDEN='^(registry\.json|registry\.json\.bak|backburner\.json|HEALTH-ALERT\.md|journal/|\.agent/journal/|company/|knowledge-stack/|\.bizagent/(conversations/|prompts/|hub-session\.md|profile\.json)|control-plane/lib/gmail-watch\.js|tests/test-gmail-watch\.sh|sandbox/protocol-v2/|tests/test-sandbox-v2\.sh)'

files=$(git ls-tree -r --name-only "$REV" 2>/dev/null) || exit 2
[ -z "$files" ] && exit 0

hits=$(
  printf '%s\n' "$files" | grep -E "$FORBIDDEN"
  printf '%s\n' "$files" | grep '^\.bizagent/' | grep -v '^\.bizagent/env\.example$'
) || true

if [ -n "$hits" ]; then
  echo "check-forbidden-paths: operational paths present in $REV:" >&2
  printf '%s\n' "$hits" >&2
  echo "Refusing. See docs/NEVER-PUBLIC.md." >&2
  exit 1
fi

exit 0
