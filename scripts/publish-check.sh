#!/usr/bin/env bash
# publish-check.sh — Guard the PUBLIC bizagent framework repo against leaking
# any private/operational content. Runs in two modes:
#
#   Manual / CI:   bash scripts/publish-check.sh
#                  Scans the tracked working tree.
#
#   Pre-push:      bash scripts/publish-check.sh --pre-push [remote-name]
#                  (ref lines on stdin; remote-name defaults to origin)
#                  Scans every outgoing commit's full tree, so private content
#                  committed earlier (but not yet pushed) is still caught.
#                  hooks/pre-push pipes the ref lines through automatically.
#
# Exits non-zero and lists offenders if anything matches.
#
# The author-in-this-repo model should already keep operational data out; this is
# the backstop that turns "nobody noticed" into a stop. It exists because the
# operational hub was once pushed to a public repo and no check caught it.
#
# Patterns come in two layers:
#   1. Generic markers below — key/credential material only. Deliberately NOT
#      private LAN IP ranges: RFC1918 addresses appear in docs/tests as generic
#      examples (192.168.1.x, 10.0.0.x), so they would false-positive forever.
#      Your REAL infrastructure IPs/hostnames belong in layer 2.
#   2. Your own operator-specific markers — hostnames, domains, usernames, public
#      IPs, project codenames. These MUST NOT live in this tracked file (that would
#      leak the very strings we're guarding). Put them in a local, gitignored file:
#        scripts/publish-check.patterns   (one extended-regex per line; # = comment)
#      See scripts/publish-check.patterns.example for the format.
#
# Unresolved-merge guard (added 2026-12-30): a merge conflict was once left
# unresolved in a shared checkout for over a day (stale unmerged index entries
# with raw conflict markers, no MERGE_HEAD) and nothing caught it — only operator
# observation did. One `git add -A` + commit from that state would have shipped
# conflict markers. publish-check now fails on:
#   - unmerged index state (git ls-files -u non-empty), in BOTH modes; and
#   - conflict-marker lines (<<<<<<< / >>>>>>> at line start) in the scanned
#     tree (manual mode) or in every outgoing commit (pre-push mode).
# Only the two unambiguous anchors are scanned: a real conflict block always
# contains both, while a lone ======= line is legitimate markdown (setext
# heading). Files quoting marker text mid-line (e.g. tests grepping for
# '<<<<<<<') are not affected — the anchors match at line start only.
set -u
cd "$(git rev-parse --show-toplevel)" 2>/dev/null || exit 2

# Generic credential / key material — high signal, no known false positives.
PATTERNS='BEGIN [A-Z ]*PRIVATE KEY|ssh-(rsa|ed25519) AAAA[ A-Za-z0-9+/]{20,}|sk-[A-Za-z0-9_-]{20,}|venice_[A-Za-z0-9_-]{8,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|id_rsa'

# Unresolved merge-conflict markers — line-start anchors only (see header note).
CONFLICT_PATTERN='^(<<<<<<<|>>>>>>>)'

# Layer in operator-specific markers from the local, gitignored patterns file.
LOCAL_PATTERNS="scripts/publish-check.patterns"
if [ -f "$LOCAL_PATTERNS" ]; then
  while IFS= read -r line; do
    # Skip blank lines and comments.
    case "$line" in ''|'#'*) continue ;; esac
    PATTERNS="$PATTERNS|$line"
  done < "$LOCAL_PATTERNS"
fi

# Files that legitimately hold pattern text — never flag them.
EXCLUDES=(-- ':(exclude)scripts/publish-check.sh' ':(exclude)scripts/publish-check.patterns.example' ':(exclude)tests/test-publish-guardrails.sh')

fail() {
  echo "✗ publish-check FAILED — private/operational content headed for the public repo:" >&2
  printf '%s\n' "$1" >&2
  echo "" >&2
  echo "Refusing to publish. Remove the above before pushing to the public repo." >&2
  echo "(Operator-specific markers live in gitignored scripts/publish-check.patterns.)" >&2
  exit 1
}

fail_conflict() {
  echo "✗ publish-check FAILED — unresolved merge conflict state:" >&2
  printf '%s\n' "$1" >&2
  echo "" >&2
  echo "Refusing to publish. Resolve the merge first (git status; git ls-files -u;" >&2
  echo "remove conflict markers, then git add the resolved paths). A commit made" >&2
  echo "from an unresolved-merge checkout ships conflict markers to the public repo." >&2
  exit 1
}

# Unmerged index entries = a merge/stash-apply was left unresolved in this
# checkout. Checked in both modes: the tree scan reads this index anyway, and a
# pre-push run from this state is exactly how markers silently ship.
unmerged=$(git ls-files -u 2>/dev/null | head -n 5)
if [ -n "$unmerged" ]; then
  fail_conflict "unmerged index entries (git ls-files -u non-empty):
$unmerged"
fi

mode=${1:-}
remote_name=${2:-origin}
hits_total=""
conflict_total=""

if [ "$mode" = "--pre-push" ] && ! [ -t 0 ]; then
  ZERO=0000000000000000000000000000000000000000
  while read -r _local_ref local_sha _remote_ref remote_sha; do
    [ "$local_sha" = "$ZERO" ] && continue          # branch deletion
    if [ "$remote_sha" = "$ZERO" ]; then
      range=$(git rev-list "$local_sha" --not --remotes="$remote_name" 2>/dev/null)
    else
      range=$(git rev-list "$remote_sha..$local_sha" 2>/dev/null)
    fi
    for commit in $range; do
      c_hits=$(git grep -nIE "$PATTERNS" "$commit" "${EXCLUDES[@]}" 2>/dev/null)
      [ -n "$c_hits" ] && hits_total="$hits_total
commit $commit:
$c_hits"
      c_conf=$(git grep -nIE "$CONFLICT_PATTERN" "$commit" "${EXCLUDES[@]}" 2>/dev/null)
      [ -n "$c_conf" ] && conflict_total="$conflict_total
commit $commit:
$c_conf"
    done
  done
else
  hits_total=$(git grep -nIE "$PATTERNS" "${EXCLUDES[@]}" 2>/dev/null)
  conflict_total=$(git grep -nIE "$CONFLICT_PATTERN" "${EXCLUDES[@]}" 2>/dev/null)
fi

if [ -n "$conflict_total" ]; then
  fail_conflict "conflict-marker lines in scanned content:
$conflict_total"
fi

if [ -n "$hits_total" ]; then
  fail "$hits_total"
fi

echo "✓ publish-check passed — no private/operational markers in the scanned content."
exit 0
