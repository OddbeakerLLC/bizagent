#!/bin/bash
# Commits and pushes. Use this instead of raw git commands.
#
# Hardened: no blind `git add -A`. This script commits ONLY what you have
# explicitly staged — stage intentional, reviewed changes first
# (git add <paths>), then run this script. Untracked/unstaged files are
# never swept into a commit here.
set -euo pipefail
cd "$(dirname "$0")"

if [ -z "$1" ]; then
    echo "Usage: $(basename "$0") \"Commit message\""
    exit 1
fi

MSG="$1"; shift

if git diff --cached --quiet; then
    echo "Nothing staged — refusing to commit. Stage the intentional changes first:" >&2
    echo "  git add <paths>   # then re-run: $(basename "$0") \"Commit message\"" >&2
    exit 1
fi

git commit -m "$MSG" "$@"
git push

echo ""
echo "✅ Deployed $(basename "$(pwd)")"
