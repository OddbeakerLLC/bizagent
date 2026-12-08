#!/usr/bin/env bash
# bx.sh — BizAgent front-door helper: agents pass short identifiers only,
# never absolute paths. Resolves every path from the hub root (parent of
# scripts/), so it works from any cwd and removes the long-path typo surface
# (".binagent", "/home-bizagent", "inbox-archive") that triggers repetition
# loops in small/ternary models.
#
# Usage:
#   bx.sh inbox <slug>                 list pending mail (slug "hub" = hub inbox)
#   bx.sh read <slug> [mail-file]      print one message (no filename = the
#                                      single pending mail)
#   bx.sh archive <slug> [mail-file]   move handled mail to inbox/archive/
#                                      (no filename = the single pending mail;
#                                      nothing pending = success, nothing to
#                                      do; a filename may be an exact name or
#                                      a unique substring — ambiguity is
#                                      refused with the candidate list)
#                                      (read/archive accept a unique substring
#                                      match of the filename — small models
#                                      truncate or garble long names; exact
#                                      match always wins, ambiguity is refused
#                                      with the candidate list)
#   bx.sh reply <conversation-id> (--body "TEXT" | --body-file PATH [--force])
#                                      write the reserved operator-reply body
#                                      (--force overwrites a non-empty body)
#   bx.sh session <conversation-id>    print this chat's session-memory path
#   bx.sh path <slug> <what>           print a path: inbox|outbox|archive|journal|docs|root
#                                      (slug "hub" allowed for hub-level paths)
#
# Exit codes: 0 ok, 1 usage error, 2 unknown slug/id, 3 missing file.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HUB="$(cd "$SCRIPT_DIR/.." && pwd)"
REGISTRY="$HUB/registry.json"

usage() {
  # Print the leading comment block (every line after the shebang up to the
  # first non-comment line) — robust against header edits, no hardcoded range.
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
  exit 1
}

fail() { local msg="$1" code="${2:-1}"; echo "bx: $msg" >&2; exit "$code"; }

# Validate a slug: must exist in registry.json products, or be "hub".
# Without node, fall back to "the agent directory exists" as the check.
valid_slug() {
  local slug="$1"
  [ "$slug" = "hub" ] && return 0
  if ! command -v node >/dev/null 2>&1; then
    [ -d "$HUB/agents/$slug" ]
    return $?
  fi
  node -e '
    const r = require(process.argv[1]);
    const slugs = (r.products || []).map(p => p.slug);
    process.exit(slugs.includes(process.argv[2]) ? 0 : 1);
  ' "$REGISTRY" "$slug" 2>/dev/null
}

# v2 mail layout flag (filename-is-the-envelope): one hub-wide outbox, no
# per-agent outboxes. 0/absent node = legacy layout. Used by `path <slug> outbox`.
mail_v2_flag() {
  command -v node >/dev/null 2>&1 || { echo 0; return; }
  node -e '
    const m = require(process.argv[1]);
    process.stdout.write(m.mailV2Enabled(process.argv[2]) ? "1" : "0");
  ' "$SCRIPT_DIR/../control-plane/lib/mail-format.js" "$HUB" 2>/dev/null || echo 0
}

agent_dir() {
  local slug="$1"
  valid_slug "$slug" || fail "unknown slug '$slug' (check registry.json)" 2
  local d="$HUB/agents/$slug"
  [ -d "$d" ] || fail "no agent directory for '$slug'" 2
  echo "$d"
}

# Base dir whose "inbox" subdirectory holds mail for a slug.
mail_base() {
  if [ "$1" = "hub" ]; then echo "$HUB"; else agent_dir "$1"; fi
}

# List pending mail filenames for a base dir (top-level inbox entries only).
pending_names() {
  ls -1 "$1/inbox" 2>/dev/null | grep -v -e '^archive$' -e '^quarantine$' || true
}

# Resolve a mail-file argument against <base>/inbox. Exact filename wins;
# otherwise a UNIQUE substring match is accepted — small models frequently
# truncate or garble long mail filenames, and an identical failing retry is
# worse than a tolerant match (same normalization the protocol-v2 verbs use).
# Prints the resolved filename; exits 3 with an actionable message when the
# match is missing or ambiguous, so the next call is a different action.
resolve_mail() {
  local d="$1" name="$2" hits n
  case "$name" in */*) fail "invalid mail file name: $name" 1 ;; esac
  [ -n "$name" ] || fail "no such mail: $name" 3
  if [ -f "$d/inbox/$name" ]; then printf '%s\n' "$name"; return 0; fi
  hits="$(cd "$d/inbox" 2>/dev/null && ls -1 2>/dev/null | grep -v -e '^archive$' -e '^quarantine$' | grep -F -- "$name")" || hits=""
  n="$(printf '%s\n' "$hits" | grep -c . || true)"
  if [ "$n" -eq 1 ]; then printf '%s\n' "$hits"; return 0; fi
  if [ "$n" -gt 1 ]; then
    fail "ambiguous mail match for '$name' — candidates: $(printf '%s' "$hits" | tr '\n' ' ')" 3
  fi
  fail "no such mail: $name (run: scripts/bx.sh inbox <slug> to list exact filenames)" 3
}

cmd="${1:-}"; shift || true
case "$cmd" in
  inbox)
    [ $# -eq 1 ] || usage
    d="$(mail_base "$1")"
    ls -1 "$d/inbox" 2>/dev/null | grep -v -e '^archive$' -e '^quarantine$' || echo "(no pending mail)"
    ;;
  read)
    [ $# -ge 1 ] && [ $# -le 2 ] || usage
    d="$(mail_base "$1")"
    name="${2:-}"
    if [ -z "$name" ]; then
      names="$(pending_names "$d")"
      n="$(printf '%s\n' "$names" | grep -c . || true)"
      if [ "$n" -eq 0 ]; then fail "no pending mail to read" 3; fi
      if [ "$n" -gt 1 ]; then
        fail "multiple mails pending — pass an exact filename; pending: $(printf '%s' "$names" | tr '\n' ' ')" 3
      fi
      name="$names"
    fi
    f="$d/inbox/$(resolve_mail "$d" "$name")"
    cat "$f"
    ;;
  archive)
    [ $# -ge 1 ] && [ $# -le 2 ] || usage
    d="$(mail_base "$1")"
    if [ $# -eq 1 ]; then
      # No filename: archive THE single pending mail. Zero pending is success
      # (the desired end state — never an error to re-check); several pending
      # needs an exact name so the wrong mail is never archived.
      names="$(pending_names "$d")"
      n="$(printf '%s\n' "$names" | grep -c . || true)"
      if [ "$n" -eq 0 ]; then echo "no pending mail — nothing to archive"; exit 0; fi
      if [ "$n" -gt 1 ]; then
        fail "multiple mails pending — pass an exact filename; pending: $(printf '%s' "$names" | tr '\n' ' ')" 3
      fi
      name="$names"
    else
      # Idempotence guard: archiving an already-archived mail (exact name) is
      # a no-op success, not an error — otherwise a re-archive retry derives.
      if [ -f "$d/inbox/archive/$2" ]; then echo "already archived: $2"; exit 0; fi
      name="$(resolve_mail "$d" "$2")"
    fi
    mkdir -p "$d/inbox/archive"
    mv "$d/inbox/$name" "$d/inbox/archive/$name"
    echo "archived: $name"
    ;;
  reply)
    [ $# -ge 2 ] || usage
    cid="$1"; shift
    [ -n "$cid" ] || usage
    body=""; bodyfile=""; force=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --body)      [ $# -ge 2 ] || usage; body="$2"; shift 2 ;;
        --body-file) [ $# -ge 2 ] || usage; bodyfile="$2"; shift 2 ;;
        --force)     force=1; shift ;;
        *)           usage ;;
      esac
    done
    # Sanitize the conversation id exactly like the control plane's
    # safeConversationFileStem (hub-turn-safety.js) so the file we write is
    # the file the CP reads back.
    cid_safe="$(printf '%s' "$cid" | sed 's/[^a-zA-Z0-9._-]/_/g' | cut -c1-120)"
    [ -n "$cid_safe" ] || cid_safe="unknown"
    dest="$HUB/.bizagent/pending-replies/$cid_safe.body.md"
    mkdir -p "$HUB/.bizagent/pending-replies"
    if [ -n "$body" ] && [ -z "$bodyfile" ]; then
      content="$body"
    elif [ -n "$bodyfile" ] && [ -z "$body" ]; then
      [ -f "$bodyfile" ] || fail "no such body file: $bodyfile" 3
      content="$(cat "$bodyfile")"
    else
      usage
    fi
    # Never clobber a pending body that already has content (e.g. a reply
    # written earlier this turn or left by an interrupted turn) — the CP
    # truncates the file at turn start, so non-empty means real content.
    if [ -s "$dest" ] && [ -z "$force" ]; then
      fail "reply body already has content for '$cid' — use --force to overwrite" 1
    fi
    printf '%s\n' "$content" > "$dest"
    echo "reply written: $dest"
    ;;
  session)
    [ $# -eq 1 ] || usage
    f="$HUB/.bizagent/sessions/$1.md"
    [ -f "$f" ] || fail "no session file for '$1'" 3
    echo "$f"
    ;;
  path)
    [ $# -eq 2 ] || usage
    slug="$1"; what="$2"
    valid_slug "$slug" || fail "unknown slug '$slug'" 2
    case "$what" in
      inbox)   [ "$slug" = "hub" ] && echo "$HUB/inbox" || echo "$HUB/agents/$slug/inbox" ;;
      outbox)  if [ "$slug" = "hub" ]; then echo "$HUB/outbox"
               elif [ "$(mail_v2_flag)" = "1" ]; then echo "$HUB/outbox"
               else echo "$HUB/agents/$slug/outbox"; fi ;;
      archive) [ "$slug" = "hub" ] && echo "$HUB/inbox/archive" || echo "$HUB/agents/$slug/inbox/archive" ;;
      journal) [ "$slug" = "hub" ] && echo "$HUB/journal" || echo "$HUB/agents/$slug/.agent/journal" ;;
      docs)    echo "$HUB/docs" ;;
      root)    echo "$HUB" ;;
      *)       fail "unknown path kind '$what' (inbox|outbox|archive|journal|docs|root)" 1 ;;
    esac
    ;;
  *)
    usage
    ;;
esac
