#!/usr/bin/env bash
# test-bx.sh — scripts/bx.sh front-door helper: every subcommand + error paths
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

[ -f "$ROOT/scripts/bx.sh" ] || fail "scripts/bx.sh missing"
bash -n "$ROOT/scripts/bx.sh" || fail "scripts/bx.sh syntax error"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/scripts" "$TMP/agents/alpha/inbox/archive" "$TMP/agents/alpha/outbox" \
  "$TMP/agents/alpha/.agent/journal" "$TMP/inbox/archive" "$TMP/outbox" \
  "$TMP/journal" "$TMP/docs" "$TMP/.bizagent/sessions" "$TMP/.bizagent/pending-replies"
cp "$ROOT/scripts/bx.sh" "$TMP/scripts/"
printf '{"products":[{"slug":"alpha"},{"slug":"beta"}]}' > "$TMP/registry.json"
printf -- '---\nfrom: hub\nto: alpha\ndate: 2026-12-06\nsubject: test mail\n---\n\nBody here.\n' > "$TMP/agents/alpha/inbox/2026-12-06-hub-test.md"
printf -- '---\nfrom: hub\nto: hub\ndate: 2026-12-06\nsubject: hub mail\n---\n\nHub body.\n' > "$TMP/inbox/2026-12-06-hub-hubmail.md"
printf 'session line\n' > "$TMP/.bizagent/sessions/conv-1.md"

bx() { bash "$TMP/scripts/bx.sh" "$@"; }

# usage: prints the comment header, never leaks code lines (set -eu etc.)
out="$(bx 2>&1 || true)"
case "$out" in *'set -eu'*|*'SCRIPT_DIR'*) fail "usage leaks code lines" ;; esac
grep -q 'Usage:' <<<"$out" || fail "usage missing Usage block"

# inbox
[ "$(bx inbox alpha)" = "2026-12-06-hub-test.md" ] || fail "inbox alpha listing wrong"
[ "$(bx inbox hub)" = "2026-12-06-hub-hubmail.md" ] || fail "inbox hub listing wrong"
mkdir -p "$TMP/agents/beta/inbox"
[ "$(bx inbox beta)" = "(no pending mail)" ] || fail "empty inbox should print placeholder"
bx inbox nosuch 2>/dev/null && fail "unknown slug should fail" || [ $? -eq 2 ] || fail "unknown slug exit code"

# read
grep -q 'subject: test mail' <(bx read alpha 2026-12-06-hub-test.md) || fail "read alpha failed"
grep -q 'subject: hub mail' <(bx read hub 2026-12-06-hub-hubmail.md) || fail "read hub failed"
bx read alpha nope.md 2>/dev/null && fail "read missing should fail" || [ $? -eq 3 ] || fail "read missing exit code"
bx read alpha ../escape.md 2>/dev/null && fail "read traversal should fail" || :

# archive
bx archive alpha 2026-12-06-hub-test.md >/dev/null || fail "archive alpha failed"
[ -f "$TMP/agents/alpha/inbox/archive/2026-12-06-hub-test.md" ] || fail "archived file missing"
bx archive alpha nope.md 2>/dev/null && fail "archive missing should fail" || [ $? -eq 3 ] || fail "archive missing exit code"

# tolerant mail-file matching: exact wins; unique substring accepted; ambiguous refused
printf -- '---\nfrom: hub\nto: alpha\ndate: 2026-12-07\nsubject: second mail\n---\n\nSecond body.\n' > "$TMP/agents/alpha/inbox/2026-12-07-hub-second-message.md"
printf -- '---\nfrom: hub\nto: alpha\ndate: 2026-12-07\nsubject: third mail\n---\n\nThird body.\n' > "$TMP/agents/alpha/inbox/2026-12-07-hub-third-note.md"
grep -q 'subject: second mail' <(bx read alpha 2026-12-07-hub-second-message.md) || fail "read exact failed"
grep -q 'subject: second mail' <(bx read alpha second-message) || fail "read unique-substring match failed"
bx read alpha hub 2>/dev/null && fail "ambiguous match should fail" || [ $? -eq 3 ] || fail "ambiguous match exit code"
out="$(bx read alpha hub 2>&1 || true)"
case "$out" in *'candidates:'*) : ;; *) fail "ambiguous match should list candidates" ;; esac
out="$(bx read alpha zzz-nothing 2>&1 || true)"
case "$out" in *'bx.sh inbox'*) : ;; *) fail "no-match error should point at bx.sh inbox" ;; esac
bx archive alpha second-message >/dev/null || fail "archive unique-substring match failed"
[ -f "$TMP/agents/alpha/inbox/archive/2026-12-07-hub-second-message.md" ] || fail "tolerant archive file missing"
bx archive alpha third-note >/dev/null || fail "archive third-note match failed"
out="$(bx archive alpha 2026-12-07-hub-second-message.md)"
[ "$out" = "already archived: 2026-12-07-hub-second-message.md" ] || fail "re-archive should be an idempotent no-op"

# no-filename forms: single pending mail resolves; zero pending succeeds on archive
printf -- '---\nfrom: hub\nto: alpha\ndate: 2026-12-07\nsubject: only mail\n---\n\nOnly body.\n' > "$TMP/agents/alpha/inbox/2026-12-07-hub-only-mail.md"
grep -q 'subject: only mail' <(bx read alpha) || fail "read with no filename should print the single pending mail"
bx archive alpha >/dev/null || fail "archive with no filename should archive the single pending mail"
[ -f "$TMP/agents/alpha/inbox/archive/2026-12-07-hub-only-mail.md" ] || fail "no-filename archive file missing"
out="$(bx archive alpha)"
[ "$out" = "no pending mail — nothing to archive" ] || fail "archive with empty inbox should be a no-op success"
bx read alpha 2>/dev/null && fail "read with empty inbox should fail" || [ $? -eq 3 ] || fail "read empty inbox exit code"
printf -- '---\nfrom: hub\nto: alpha\ndate: 2026-12-07\nsubject: mail a\n---\n\nA.\n' > "$TMP/agents/alpha/inbox/2026-12-07-hub-mail-a.md"
printf -- '---\nfrom: hub\nto: alpha\ndate: 2026-12-07\nsubject: mail b\n---\n\nB.\n' > "$TMP/agents/alpha/inbox/2026-12-07-hub-mail-b.md"
out="$(bx archive alpha 2>&1 || true)"
case "$out" in *'multiple mails pending'*) : ;; *) fail "archive with several pending should refuse without a filename" ;; esac
bx archive alpha 2026-12-07-hub-mail-a.md >/dev/null || fail "archive exact among several failed"
bx archive alpha >/dev/null || fail "archive no-filename after one remains failed"
[ -f "$TMP/agents/alpha/inbox/archive/2026-12-07-hub-mail-b.md" ] || fail "no-filename archive picked the remaining mail"

# reply: body, overwrite guard, --force, body-file, id sanitization
bx reply conv-1 --body "hello" >/dev/null || fail "reply --body failed"
[ "$(cat "$TMP/.bizagent/pending-replies/conv-1.body.md")" = "hello" ] || fail "reply body content wrong"
bx reply conv-1 --body "second" 2>/dev/null && fail "reply overwrite should be refused" || :
[ "$(cat "$TMP/.bizagent/pending-replies/conv-1.body.md")" = "hello" ] || fail "reply overwrite guard failed"
bx reply conv-1 --body "second" --force >/dev/null || fail "reply --force failed"
[ "$(cat "$TMP/.bizagent/pending-replies/conv-1.body.md")" = "second" ] || fail "reply --force content wrong"
printf 'from file\n' > "$TMP/body.md"
bx reply conv-2 --body-file "$TMP/body.md" >/dev/null || fail "reply --body-file failed"
[ "$(cat "$TMP/.bizagent/pending-replies/conv-2.body.md")" = "from file" ] || fail "reply body-file content wrong"
bx reply 'weird/id with spaces' --body x >/dev/null || fail "reply id sanitize failed"
[ -f "$TMP/.bizagent/pending-replies/weird_id_with_spaces.body.md" ] || fail "reply id not sanitized like CP safeConversationFileStem"
bx reply conv-1 --body a --body-file "$TMP/body.md" >/dev/null 2>&1 && fail "reply with both body sources should fail" || :
bx reply conv-1 --body-file "$TMP/nope.md" 2>/dev/null && fail "reply missing body file should fail" || [ $? -eq 3 ] || fail "reply missing body file exit code"

# session
[ "$(bx session conv-1)" = "$TMP/.bizagent/sessions/conv-1.md" ] || fail "session path wrong"
bx session conv-9 2>/dev/null && fail "session missing should fail" || [ $? -eq 3 ] || fail "session missing exit code"

# path
[ "$(bx path alpha inbox)" = "$TMP/agents/alpha/inbox" ] || fail "path inbox wrong"
[ "$(bx path alpha outbox)" = "$TMP/agents/alpha/outbox" ] || fail "path outbox wrong"
[ "$(bx path alpha archive)" = "$TMP/agents/alpha/inbox/archive" ] || fail "path archive wrong"
[ "$(bx path alpha journal)" = "$TMP/agents/alpha/.agent/journal" ] || fail "path journal wrong (must be .agent/journal)"
[ "$(bx path hub journal)" = "$TMP/journal" ] || fail "path hub journal wrong"
[ "$(bx path hub inbox)" = "$TMP/inbox" ] || fail "path hub inbox wrong"
[ "$(bx path alpha docs)" = "$TMP/docs" ] || fail "path docs wrong"
[ "$(bx path alpha root)" = "$TMP" ] || fail "path root wrong"
bx path alpha nope 2>/dev/null && fail "path bad kind should fail" || [ $? -eq 1 ] || fail "path bad kind exit code"
bx path nosuch inbox 2>/dev/null && fail "path unknown slug should fail" || [ $? -eq 2 ] || fail "path unknown slug exit code"

# bad subcommand
bx frobnicate >/dev/null 2>&1 && fail "bad subcommand should fail" || [ $? -eq 1 ] || fail "bad subcommand exit code"

# slug validation without node: agents/<slug> dir existence is the fallback
FAKEBIN="$TMP/fakebin"
mkdir -p "$FAKEBIN"
for t in dirname awk sed ls grep cut cat mkdir mv pwd printf bash env; do
  p="$(command -v "$t" 2>/dev/null)" && ln -sf "$p" "$FAKEBIN/$t"
done
out="$(env PATH="$FAKEBIN" bash "$TMP/scripts/bx.sh" inbox alpha 2>/dev/null || true)"
[ "$out" = "(no pending mail)" ] || fail "no-node fallback should accept existing agent dir"
env PATH="$FAKEBIN" bash "$TMP/scripts/bx.sh" inbox nosuch 2>/dev/null && fail "no-node fallback should reject unknown slug" || [ $? -eq 2 ] || fail "no-node unknown slug exit code"

# prompt wiring: templates + AGENT.md + hub runtime prompt use the NATIVE mail
# tools (2026-12-30: bx.sh / write-message.sh retired from the agent surface —
# the scripts remain as infrastructure, but no prompt may instruct agents to
# call them). Hard rule kept: NEVER hand-build paths / ALWAYS use the tool.
grep -q 'scripts/bx.sh' "$ROOT/templates/agent.md.template" && fail "agent.md.template still instructs bx.sh"
grep -q 'scripts/bx.sh' "$ROOT/templates/dispatch.md.template" && fail "dispatch.md.template still instructs bx.sh"
grep -q 'scripts/bx.sh' "$ROOT/templates/dispatch.small-model.md.template" && fail "dispatch.small-model.md.template still instructs bx.sh"
grep -q 'scripts/bx.sh' "$ROOT/AGENT.md" && fail "AGENT.md still instructs bx.sh"
grep -q 'scripts/bx.sh' "$ROOT/control-plane/lib/hub-memory.js" && fail "deriveHubRuntimePrompt still instructs bx.sh"
for f in "$ROOT/templates/dispatch.md.template" "$ROOT/templates/dispatch.small-model.md.template"; do
  grep -q 'write-message.sh' "$f" && fail "$f still instructs write-message.sh"
  grep -q 'send_message' "$f" || fail "$f missing send_message rule"
done
grep -q 'inbox_read' "$ROOT/templates/agent.md.template" || fail "agent.md.template missing inbox_read rule"
grep -q 'send_message' "$ROOT/templates/agent.md.template" || fail "agent.md.template missing send_message rule"
grep -q 'directory_path' "$ROOT/AGENT.md" || fail "AGENT.md missing directory_path rule"
grep -q 'send_message' "$ROOT/control-plane/lib/hub-memory.js" || fail "deriveHubRuntimePrompt missing send_message rule"
grep -q 'directory_path' "$ROOT/control-plane/lib/hub-memory.js" || fail "deriveHubRuntimePrompt missing directory_path rule"
for f in "$ROOT/templates/agent.md.template" "$ROOT/templates/dispatch.md.template" "$ROOT/AGENT.md" "$ROOT/control-plane/lib/hub-memory.js"; do
  grep -q 'NEVER hand-build' "$f" || fail "$f missing hard NEVER-hand-build path rule"
  grep -q 'ALWAYS' "$f" || fail "$f missing hard ALWAYS-use-the-tool rule"
done

echo "ok: bx"
