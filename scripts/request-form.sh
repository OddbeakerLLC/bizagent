#!/usr/bin/env bash
# request-form.sh — request operator input via a DGen form. Forms are NOT
# mail (operator decision 2026-12-08): the request never travels through the
# outbox/mail path.
#
# Usage (from hub root, or any cwd with --hub):
#   scripts/request-form.sh --title "short title" [--from SLUG] \
#     [--requesting-agent SLUG] (--body TEXT | --body-file PATH | body on stdin)
#
# The body holds prose plus a ```dgen fenced block (rows `<{...}>`; see the
# agent handbook). Under the v2 mail format the request is written to
# `.bizagent/form-requests/` and the control-plane poller turns it into a
# console card; the response arrives as a `form-response: <id>` mail.
# When registry settings.mail_v2 is NOT enabled this script delegates to
# scripts/write-message.sh --kind form-request (legacy outbox path).
#
# A --body-file older than ~15 minutes is refused (host /tmp is shared across
# agents/sessions). Override with BIZAGENT_BODY_FILE_MAX_AGE_SECS or
# --allow-stale-body-file.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_HUB="$(cd "$SCRIPT_DIR/.." && pwd)"
HUB="${BIZAGENT_HUB:-$DEFAULT_HUB}"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

if ! command -v node >/dev/null 2>&1; then
  echo "request-form.sh: Node.js is required" >&2
  exit 127
fi

FROM="${BIZAGENT_FROM:-hub}"
REQUESTING="" TITLE="" BODY="" BODY_FILE="" ALLOW_STALE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --from)                  [ $# -ge 2 ] || { echo "request-form.sh: --from needs a value" >&2; exit 2; } ; FROM="$2"; shift 2 ;;
    --requesting-agent)      [ $# -ge 2 ] || { echo "request-form.sh: --requesting-agent needs a value" >&2; exit 2; } ; REQUESTING="$2"; shift 2 ;;
    --title)                 [ $# -ge 2 ] || { echo "request-form.sh: --title needs a value" >&2; exit 2; } ; TITLE="$2"; shift 2 ;;
    --body)                  [ $# -ge 2 ] || { echo "request-form.sh: --body needs a value" >&2; exit 2; } ; BODY="$2"; shift 2 ;;
    --body-file)             [ $# -ge 2 ] || { echo "request-form.sh: --body-file needs a value" >&2; exit 2; } ; BODY_FILE="$2"; shift 2 ;;
    --allow-stale-body-file) ALLOW_STALE=1; shift ;;
    --hub)                   [ $# -ge 2 ] || { echo "request-form.sh: --hub needs a value" >&2; exit 2; } ; HUB="$(cd "$2" && pwd)"; shift 2 ;;
    -h|--help)
      sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "request-form.sh: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

[ -n "$TITLE" ] || { echo "request-form.sh: --title is required" >&2; exit 2; }
if [ -z "$BODY" ] && [ -z "$BODY_FILE" ] && [ -t 0 ]; then
  echo "request-form.sh: --body or --body-file is required (or pipe the body on stdin)" >&2
  exit 2
fi

mail_v2="$(node -e "const m=require(process.argv[1]);process.stdout.write(m.mailV2Enabled(process.argv[2])?'1':'0')" \
  "$ROOT/control-plane/lib/mail-format.js" "$HUB" 2>/dev/null || echo 0)"

if [ "$mail_v2" != "1" ]; then
  # Legacy path: form requests ride the outbox as kind: form-request mail.
  legacy=(--to user --from "$FROM" --kind form-request --subject "form-request: $TITLE")
  if [ -n "$REQUESTING" ]; then legacy+=(--requesting-agent "$REQUESTING"); fi
  if [ -n "$BODY" ]; then legacy+=(--body "$BODY"); fi
  if [ -n "$BODY_FILE" ]; then legacy+=(--body-file "$BODY_FILE"); fi
  if [ -n "$ALLOW_STALE" ]; then legacy+=(--allow-stale-body-file); fi
  exec "$SCRIPT_DIR/write-message.sh" --hub "$HUB" "${legacy[@]}"
fi

cmd=(form-request --hub "$HUB" --title "$TITLE" --from "$FROM")
if [ -n "$REQUESTING" ]; then cmd+=(--requesting-agent "$REQUESTING"); fi
if [ -n "$BODY" ]; then cmd+=(--body "$BODY"); fi
if [ -n "$BODY_FILE" ]; then cmd+=(--body-file "$BODY_FILE"); fi
if [ -n "$ALLOW_STALE" ]; then cmd+=(--allow-stale-body-file); fi

exec node "$SCRIPT_DIR/bizagent-control-plane.js" "${cmd[@]}"
