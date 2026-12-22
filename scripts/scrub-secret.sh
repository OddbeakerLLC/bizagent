#!/usr/bin/env bash
# scrub-secret.sh — purge leaked secret values from hub log files.
#
# Background (2026-12-20): DGen form values claimed via scripts/form-answer.sh
# used to reach logs/dispatch-<slug>.log through the agent's echoed reasoning.
# The runtime now redacts them at print time (agent-runtime/src/secret-scrub.js),
# but logs written before that fix need a one-time purge. This script rewrites
# every occurrence of a secret with [REDACTED].
#
# Usage:
#   scripts/scrub-secret.sh SECRET [SECRET...]
#   printf '%s\n' SECRET | scripts/scrub-secret.sh --stdin
#
# Prefer --stdin: values passed as argv are visible in ps(1) and in the
# dispatch log's "→ shell" progress line. Log dir defaults to <hub>/logs;
# override with BIZAGENT_LOG_DIR. Handles plain files (*.log, *.stderr, and
# any regular file in the dir) plus gzip-rotated (*.gz) variants, skipping
# fifos/symlinks. Secrets shorter than 8 chars are refused (too collision-prone
# to blind-replace).
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HUB="$(cd "$SCRIPT_DIR/.." && pwd)"
LOG_DIR="${BIZAGENT_LOG_DIR:-$HUB/logs}"
MODE_ARGS=()

if [ "${1:-}" = "--stdin" ]; then
  MODE_ARGS=("--stdin")
  shift
fi
if [ "${1:-}" ]; then
  LOG_DIR="$1"
fi

if [ ! -d "$LOG_DIR" ]; then
  echo "scrub-secret: log dir not found: $LOG_DIR" >&2
  exit 2
fi

# Collect secrets (one per line) without ever putting them in argv.
tmp="$(mktemp "${TMPDIR:-/tmp}/scrub-secret.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
chmod 600 "$tmp"
if [ "${MODE_ARGS[0]:-}" = "--stdin" ]; then
  cat >"$tmp"
else
  for s in "$@"; do printf '%s\n' "$s" >>"$tmp"; done
fi

count=0
while IFS= read -r secret; do
  [ -z "$secret" ] && continue
  if [ "${#secret}" -lt 8 ]; then
    echo "scrub-secret: skipping too-short value (len ${#secret})" >&2
    continue
  fi
  count=$((count + 1))
  export SCRUB_SECRET="$secret"
  # Plain files: same-inode rewrite (open/truncate/write, NOT tmp+rename) so
  # scrubbing an actively-appended dispatch log never orphans the writer's
  # open fd. Literal replace (no regex).
  find "$LOG_DIR" -maxdepth 1 -type f ! -name '*.gz' -print0 |
    while IFS= read -r -d '' f; do
      SCRUB_SECRET="$secret" python3 - "$f" <<'PY'
import os, sys
p = sys.argv[1]
s = os.environ["SCRUB_SECRET"]
try:
    fh = open(p, "r+", errors="surrogateescape")
except OSError as e:
    print(f"scrub-secret: WARN: cannot open {p}: {e}", file=sys.stderr)
    raise SystemExit(0)
with fh:
    data = fh.read()
    n = data.count(s)
    if n:
        fh.seek(0)
        fh.truncate()
        fh.write(data.replace(s, "[REDACTED]"))
        print(f"scrub-secret: {p}: {n} occurrence(s) redacted")
PY
    done
  # Gzip-rotated files: decompress, redact, recompress atomically.
  find "$LOG_DIR" -maxdepth 1 -type f -name '*.gz' -print0 |
    while IFS= read -r -d '' f; do
      if gzip -cd -- "$f" 2>/dev/null | grep -qF -- "$secret"; then
        tmpgz="$(mktemp "$f.XXXXXX")"
        if gzip -cd -- "$f" | perl -pe 's/\Q$ENV{SCRUB_SECRET}\E/[REDACTED]/g' | gzip -c >"$tmpgz"; then
          mv "$tmpgz" "$f"
          echo "scrub-secret: $f: redacted (recompressed)"
        else
          rm -f "$tmpgz"
          echo "scrub-secret: WARN: failed to rewrite $f" >&2
        fi
      fi
    done
done <"$tmp"

if [ "$count" -eq 0 ]; then
  echo "scrub-secret: no secrets supplied (use args or --stdin)" >&2
  exit 2
fi
echo "scrub-secret: done ($count secret(s) scrubbed in $LOG_DIR)"
