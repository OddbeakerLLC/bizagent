#!/usr/bin/env bash
# send-message.sh — the one send script (framework rework step 1).
#
# Usage (from hub root, or any cwd with --hub):
#   scripts/send-message.sh --to <slug> --from <slug> --subject "short subject" \
#     (--body TEXT | --body-file PATH | body on stdin) [--conversation-id ID]
#     [--allow-stale-body-file]
#
# The filename is the envelope: `<utc-stamp>--<from>--<to>.md` where the stamp
# is human-readable UTC (`2026-12-11T214653Z`); the body is the
# subject line, a blank line, and the message. The script only writes the mail
# file into the hub's single outbox — the control-plane router does delivery.
#
# When registry settings.mail_v2 is NOT enabled this script delegates to
# scripts/write-message.sh (legacy frontmatter format) so both formats never
# mix in one mailbox.
#
# A --body-file older than ~15 minutes is refused (host /tmp is shared across
# agents/sessions; a stale file can carry another conversation's content).
# Override the window with BIZAGENT_BODY_FILE_MAX_AGE_SECS, or pass
# --allow-stale-body-file to send an old file deliberately.
#
# Not accepted here: --kind / --requesting-agent — under the v2 format forms
# and deferred wakes have their own channels (scripts/request-form.sh,
# scripts/defer.sh); they are not mail metadata.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_HUB="$(cd "$SCRIPT_DIR/.." && pwd)"
HUB="${BIZAGENT_HUB:-$DEFAULT_HUB}"

if ! command -v node >/dev/null 2>&1; then
  echo "send-message.sh: Node.js is required" >&2
  exit 127
fi

TO="" FROM="" SUBJECT="" BODY="" BODY_FILE="" CID="" ALLOW_STALE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --to)                     [ $# -ge 2 ] || { echo "send-message.sh: --to needs a value" >&2; exit 2; } ; TO="$2"; shift 2 ;;
    --from)                   [ $# -ge 2 ] || { echo "send-message.sh: --from needs a value" >&2; exit 2; } ; FROM="$2"; shift 2 ;;
    --subject)                [ $# -ge 2 ] || { echo "send-message.sh: --subject needs a value" >&2; exit 2; } ; SUBJECT="$2"; shift 2 ;;
    --body)                   [ $# -ge 2 ] || { echo "send-message.sh: --body needs a value" >&2; exit 2; } ; BODY="$2"; shift 2 ;;
    --body-file)              [ $# -ge 2 ] || { echo "send-message.sh: --body-file needs a value" >&2; exit 2; } ; BODY_FILE="$2"; shift 2 ;;
    --conversation-id|--conversation) [ $# -ge 2 ] || { echo "send-message.sh: --conversation-id needs a value" >&2; exit 2; } ; CID="$2"; shift 2 ;;
    --allow-stale-body-file)  ALLOW_STALE=1; shift ;;
    --hub)                    [ $# -ge 2 ] || { echo "send-message.sh: --hub needs a value" >&2; exit 2; } ; HUB="$(cd "$2" && pwd)"; shift 2 ;;
    -h|--help)
      sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "send-message.sh: unknown argument: $1 (forms are not mail: use scripts/request-form.sh)" >&2
      exit 2
      ;;
  esac
done

[ -n "$TO" ] || { echo "send-message.sh: --to is required" >&2; exit 2; }
[ -n "$SUBJECT" ] || { echo "send-message.sh: --subject is required" >&2; exit 2; }
if [ -z "$BODY" ] && [ -z "$BODY_FILE" ]; then
  # body may arrive on stdin — the CLI reads it when no --body/--body-file
  if [ -t 0 ]; then
    echo "send-message.sh: --body or --body-file is required (or pipe the body on stdin)" >&2
    exit 2
  fi
fi
if [ -n "$BODY" ] && [ -n "$BODY_FILE" ]; then
  echo "send-message.sh: pass --body or --body-file, not both" >&2
  exit 2
fi

passthrough=(write-message --hub "$HUB" --to "$TO" --subject "$SUBJECT")
if [ -n "$FROM" ]; then passthrough+=(--from "$FROM"); fi
if [ -n "$BODY" ]; then passthrough+=(--body "$BODY"); fi
if [ -n "$BODY_FILE" ]; then passthrough+=(--body-file "$BODY_FILE"); fi
if [ -n "$CID" ]; then passthrough+=(--conversation-id "$CID"); fi
if [ -n "$ALLOW_STALE" ]; then passthrough+=(--allow-stale-body-file); fi

exec node "$SCRIPT_DIR/bizagent-control-plane.js" "${passthrough[@]}"
