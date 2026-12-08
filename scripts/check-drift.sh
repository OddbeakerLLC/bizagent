#!/usr/bin/env bash
# check-drift.sh — live hub vs public repo drift report (read-only, non-fatal).
#
# The live hub is deploy-only for framework code: control-plane/, templates/,
# scripts/, agent-runtime/ and the other framework paths change only via
# scripts/upgrade.sh from the public repo. This script makes any divergence
# between the live tree and public origin/main VISIBLE as a report — it never
# fails the nightly and never changes anything.
#
# Usage: scripts/check-drift.sh [--hub <hub-root>] [--public <public-clone>] [--strict]
#   --hub      hub root to audit (default: this script's repo root)
#   --public   local clone of the public repo to diff against (default:
#              $BIZAGENT_PUBLIC_CLONE, else autodetect ../dev/bizagent sibling
#              with a github.com/OddbeakerLLC/bizagent origin)
#   --strict   exit 1 when drift is found (default: always exit 0 — report only)
#
# Output: human summary on stdout + full report at logs/drift-report.txt.
set -u

SELF_HUB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HUB="$SELF_HUB"
PUBLIC=""
STRICT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --hub) HUB="${2:?}"; shift 2 ;;
    --public) PUBLIC="${2:?}"; shift 2 ;;
    --strict) STRICT=1; shift ;;
    *) echo "check-drift: unknown arg: $1" >&2; exit 2 ;;
  esac
done
HUB="$(cd "$HUB" && pwd)"

# Only meaningful on an operational hub (registry.json exists). On a plain
# clone of the public repo there is no "live" side — nothing to audit.
if [ ! -f "$HUB/registry.json" ]; then
  echo "check-drift: $HUB is not an operational hub (no registry.json) — nothing to audit."
  exit 0
fi

# Locate the public reference tree.
if [ -z "$PUBLIC" ] && [ -n "${BIZAGENT_PUBLIC_CLONE:-}" ]; then
  PUBLIC="$BIZAGENT_PUBLIC_CLONE"
fi
if [ -z "$PUBLIC" ]; then
  for cand in "$HUB/../dev/bizagent" "$HUB/../bizagent"; do
    if [ -d "$cand/.git" ] && git -C "$cand" remote get-url origin 2>/dev/null | grep -q 'github.com/OddbeakerLLC/bizagent'; then
      PUBLIC="$cand"; break
    fi
  done
fi
if [ -z "$PUBLIC" ] || [ ! -d "$PUBLIC/.git" ]; then
  echo "check-drift: no public clone found (set BIZAGENT_PUBLIC_CLONE or pass --public) — skipping."
  exit 0
fi
PUBLIC="$(cd "$PUBLIC" && pwd)"

# Best-effort refresh of the public clone's origin/main (never fatal).
git -C "$PUBLIC" fetch origin main --quiet 2>/dev/null || true
PUB_REV=$(git -C "$PUBLIC" rev-parse --short origin/main 2>/dev/null || git -C "$PUBLIC" rev-parse --short HEAD 2>/dev/null || echo unknown)

# Framework paths = exactly what scripts/upgrade.sh deploys (single source of
# truth: FRAMEWORK_PATHS in scripts/factory-reset.sh, kept in sync there).
paths=$(sed -n '/^FRAMEWORK_PATHS=(/,/^)/p' "$HUB/scripts/factory-reset.sh" 2>/dev/null | sed '1d;$d' | awk '{print $1}')
if [ -z "$paths" ]; then
  echo "check-drift: could not read FRAMEWORK_PATHS from $HUB/scripts/factory-reset.sh — skipping."
  exit 0
fi

report=""
diff_count=0; only_live=0; only_pub=0
for p in $paths; do
  [ -e "$HUB/$p" ] || [ -e "$PUBLIC/$p" ] || continue
  out=$(diff -rq "$HUB/$p" "$PUBLIC/$p" 2>/dev/null \
    | grep -v -e 'node_modules' -e '\.log
  [ -z "$out" ] && continue
  report="$report
## $p
$(printf '%s\n' "$out" | sed "s|$HUB|LIVE|g; s|$PUBLIC|PUB|g")"
  while IFS= read -r line; do
    case "$line" in
      "Files "*) diff_count=$((diff_count+1)) ;;
      "Only in LIVE"*) only_live=$((only_live+1)) ;;
      "Only in PUB"*) only_pub=$((only_pub+1)) ;;
    esac
  done <<< "$out"
done

mkdir -p "$HUB/logs"
{
  echo "# live-vs-public drift report — $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "# live: $HUB   public: $PUBLIC@$PUB_REV"
  echo "# differing files: $diff_count   live-only entries: $only_live   public-only entries: $only_pub"
  echo "# live-only entries under docs/ are usually operator-created docs (upgrade.sh preserves them — expected)."
  [ -n "$report" ] && echo "$report"
  [ -z "$report" ] && echo "No drift: all framework paths match public origin/main."
} > "$HUB/logs/drift-report.txt"

if [ -z "$report" ]; then
  echo "check-drift: no drift — framework paths match public origin/main ($PUB_REV). Report: logs/drift-report.txt"
  exit 0
fi

echo "check-drift: DRIFT FOUND — $diff_count differing, $only_live live-only, $only_pub public-only entries. Full report: logs/drift-report.txt"
[ "$STRICT" = "1" ] && exit 1
exit 0
 -e '\.bak
  [ -z "$out" ] && continue
  report="$report
## $p
$(printf '%s\n' "$out" | sed "s|$HUB|LIVE|g; s|$PUBLIC|PUB|g")"
  while IFS= read -r line; do
    case "$line" in
      "Files "*) diff_count=$((diff_count+1)) ;;
      "Only in LIVE"*) only_live=$((only_live+1)) ;;
      "Only in PUB"*) only_pub=$((only_pub+1)) ;;
    esac
  done <<< "$out"
done

mkdir -p "$HUB/logs"
{
  echo "# live-vs-public drift report — $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "# live: $HUB   public: $PUBLIC@$PUB_REV"
  echo "# differing files: $diff_count   live-only entries: $only_live   public-only entries: $only_pub"
  echo "# live-only entries under docs/ are usually operator-created docs (upgrade.sh preserves them — expected)."
  [ -n "$report" ] && echo "$report"
  [ -z "$report" ] && echo "No drift: all framework paths match public origin/main."
} > "$HUB/logs/drift-report.txt"

if [ -z "$report" ]; then
  echo "check-drift: no drift — framework paths match public origin/main ($PUB_REV). Report: logs/drift-report.txt"
  exit 0
fi

echo "check-drift: DRIFT FOUND — $diff_count differing, $only_live live-only, $only_pub public-only entries. Full report: logs/drift-report.txt"
[ "$STRICT" = "1" ] && exit 1
exit 0
 -e ': publish-check\.patterns
  [ -z "$out" ] && continue
  report="$report
## $p
$(printf '%s\n' "$out" | sed "s|$HUB|LIVE|g; s|$PUBLIC|PUB|g")"
  while IFS= read -r line; do
    case "$line" in
      "Files "*) diff_count=$((diff_count+1)) ;;
      "Only in LIVE"*) only_live=$((only_live+1)) ;;
      "Only in PUB"*) only_pub=$((only_pub+1)) ;;
    esac
  done <<< "$out"
done

mkdir -p "$HUB/logs"
{
  echo "# live-vs-public drift report — $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "# live: $HUB   public: $PUBLIC@$PUB_REV"
  echo "# differing files: $diff_count   live-only entries: $only_live   public-only entries: $only_pub"
  echo "# live-only entries under docs/ are usually operator-created docs (upgrade.sh preserves them — expected)."
  [ -n "$report" ] && echo "$report"
  [ -z "$report" ] && echo "No drift: all framework paths match public origin/main."
} > "$HUB/logs/drift-report.txt"

if [ -z "$report" ]; then
  echo "check-drift: no drift — framework paths match public origin/main ($PUB_REV). Report: logs/drift-report.txt"
  exit 0
fi

echo "check-drift: DRIFT FOUND — $diff_count differing, $only_live live-only, $only_pub public-only entries. Full report: logs/drift-report.txt"
[ "$STRICT" = "1" ] && exit 1
exit 0
 || true)
  [ -z "$out" ] && continue
  report="$report
## $p
$(printf '%s\n' "$out" | sed "s|$HUB|LIVE|g; s|$PUBLIC|PUB|g")"
  while IFS= read -r line; do
    case "$line" in
      "Files "*) diff_count=$((diff_count+1)) ;;
      "Only in LIVE"*) only_live=$((only_live+1)) ;;
      "Only in PUB"*) only_pub=$((only_pub+1)) ;;
    esac
  done <<< "$out"
done

mkdir -p "$HUB/logs"
{
  echo "# live-vs-public drift report — $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "# live: $HUB   public: $PUBLIC@$PUB_REV"
  echo "# differing files: $diff_count   live-only entries: $only_live   public-only entries: $only_pub"
  echo "# live-only entries under docs/ are usually operator-created docs (upgrade.sh preserves them — expected)."
  [ -n "$report" ] && echo "$report"
  [ -z "$report" ] && echo "No drift: all framework paths match public origin/main."
} > "$HUB/logs/drift-report.txt"

if [ -z "$report" ]; then
  echo "check-drift: no drift — framework paths match public origin/main ($PUB_REV). Report: logs/drift-report.txt"
  exit 0
fi

echo "check-drift: DRIFT FOUND — $diff_count differing, $only_live live-only, $only_pub public-only entries. Full report: logs/drift-report.txt"
[ "$STRICT" = "1" ] && exit 1
exit 0
