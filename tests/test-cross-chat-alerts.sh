#!/usr/bin/env bash
# test-cross-chat-alerts.sh — agent errors route to the originating conversation
# (pending-agent-work), other conversations only get a lightweight waiting
# indicator; indicator clears when the operator opens the originating chat.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

TEST_ROOT="$ROOT" node -e '
const fs = require("fs");
const path = require("path");
const os = require("os");
const ROOT = process.env.TEST_ROOT;

const hub = fs.mkdtempSync(path.join(os.tmpdir(), "cross-chat-test-"));
fs.mkdirSync(path.join(hub, "agents", "bizagent"), { recursive: true });

const conv = require(path.join(ROOT, "control-plane/lib/conversations"));
const dispatcher = require(path.join(ROOT, "control-plane/lib/dispatcher"));

const assert = (cond, msg) => { if (!cond) { console.error("FAIL: " + msg); process.exit(1); } };
const resetDedup = () => fs.rmSync(path.join(hub, ".bizagent", "last-agent-error.json"), { force: true });

// Two conversations: A = originating (owns the agent run), B = operator active chat
const a = conv.createConversation(hub, "Origin");
const b = conv.createConversation(hub, "Other");
conv.recordPendingAgentWork(hub, "bizagent", a.id);
conv.setActiveConversation(hub, b.id);

// Agent run errors with no explicit conversation id → lands in A, not B.
dispatcher.recordAgentError(hub, "bizagent", 1, "provider refused: credits exhausted", null);
const convA = conv.getConversation(hub, a.id);
const convB = conv.getConversation(hub, b.id);
assert((convA.messages || []).some((m) => m.role === "status"), "error posted to originating conversation A");
assert(!(convB.messages || []).some((m) => m.role === "status"), "no error dump in operator chat B");

// Cross-chat waiting indicator recorded for A (operator was in B)
let alerts = conv.listCrossChatAlerts(hub);
assert(alerts.length === 1 && alerts[0].conversationId === a.id && alerts[0].slug === "bizagent",
  "cross-chat alert recorded for A");

// Operator opens A → indicator clears
conv.clearCrossChatAlerts(hub, a.id);
assert(conv.listCrossChatAlerts(hub).length === 0, "alert cleared after operator opens A");

// Explicit conversation id still wins over pending-agent-work
resetDedup();
const c = conv.createConversation(hub, "Explicit");
dispatcher.recordAgentError(hub, "bizagent", 1, "boom", c.id);
assert((conv.getConversation(hub, c.id).messages || []).some((m) => m.role === "status"),
  "explicit conversation id still honored");

// Deleted originating conversation falls back to active chat
resetDedup();
conv.recordPendingAgentWork(hub, "bizagent", a.id);
conv.deleteConversation(hub, a.id);
dispatcher.recordAgentError(hub, "bizagent", 1, "boom again", null);
assert((conv.getConversation(hub, b.id).messages || []).some((m) => m.role === "status"),
  "falls back to active chat when origin gone");

// Chat-product binding (2026-11-08): status pointers share the alert shape but stay
// a distinct kind, carry the chat the report landed in, and clear when the operator
// opens the chat they were viewing.
const boundChat = conv.createConversation(hub, "Bound chat");
conv.updateConversationProducts(hub, boundChat.id, "bizagent");
conv.recordCrossChatAlert(hub, b.id, "bizagent", "nightly report", {
  kind: "pointer",
  destination_conversation_id: boundChat.id,
});
alerts = conv.listCrossChatAlerts(hub);
const pointer = alerts.find((x) => x.kind === "pointer");
assert(pointer && pointer.destination_conversation_id === boundChat.id, "pointer stored with its destination chat");
assert(alerts.some((x) => (x.kind || "error") === "error"), "error alert kept alongside the pointer (kinds stay distinct)");
conv.clearCrossChatAlerts(hub, b.id);
assert(!conv.listCrossChatAlerts(hub).some((x) => x.kind === "pointer"), "pointer clears when the viewing chat is opened");

// Unread-reply attention (2026-11-19): a real hub/agent reply (role 'hub')
// landing in a conversation the operator is NOT viewing records a kind 'reply'
// alert; landing in the active chat records nothing.
conv.clearCrossChatAlerts(hub, c.id);
const d = conv.createConversation(hub, "Reply target");
conv.setActiveConversation(hub, b.id);
conv.appendMessage(hub, d.id, "hub", "Finished the nightly report\nsecond line");
alerts = conv.listCrossChatAlerts(hub);
const reply = alerts.find((x) => x.kind === "reply");
assert(reply && reply.conversationId === d.id, "reply alert recorded for non-active chat");
assert(String(reply.title).includes("Finished the nightly report"), "reply alert carries a content hint");
conv.clearCrossChatAlerts(hub, d.id);
conv.setActiveConversation(hub, d.id);
conv.appendMessage(hub, d.id, "hub", "Another reply");
assert(!conv.listCrossChatAlerts(hub).some((x) => x.kind === "reply" && x.conversationId === d.id),
  "no reply alert when the reply lands in the active chat");

fs.rmSync(hub, { recursive: true, force: true });
console.log("  ok: cross-chat-alerts");
' || fail "cross-chat-alerts node test"

# Client: the top banner surfaces reply attention as ONE line with one hyperlink
# per agent (2026-12-24 operator request); the badge keeps error/pointer.
APP="$ROOT/control-plane/public/app.js"
grep -q "bannerAttentionItems" "$APP" || fail "app.js missing bannerAttentionItems"
grep -q "if (alert.kind === 'reply') return false;" "$APP" || fail "badge no longer excludes reply kind"
grep -q "Agents need your attention" "$APP" || fail "app.js missing single-line attention status"
if grep -q "Response needs your attention" "$APP"; then
  fail "old per-card 'Response needs your attention' text must stay removed"
fi
grep -q "attentionAgentItems" "$APP" || fail "app.js missing attention dedupe helper"
grep -q "cross-chat-alert-link health-banner-attention-link" "$APP" \
  || fail "attention links do not reuse the cross-chat jump/clear handler"
grep -q "attentionLineHtml" "$APP" || fail "banner does not render the attention line"
# 2026-12-24 two-line amendment: red errors/warnings line + yellow attention
# line and nothing else — the container itself carries no color class.
grep -q 'health-banner-line health-banner-red' "$APP" || fail "errors/warnings line missing (red)"
grep -q 'health-banner-line health-banner-yellow' "$APP" || fail "attention line missing (yellow)"
grep -q "el.className = 'health-banner';" "$APP" || fail "banner container must not carry a color class (lines do)"
grep -q "20261224-attention-line" "$ROOT/control-plane/public/index.html" || fail "index.html cache-bust missing"

# Unit: attentionAgentItems (pure, extracted from app.js) dedupes to one entry
# per conversation and keeps a fallback label for unnamed chats.
TEST_ROOT="$ROOT" node -e '
const fs = require("fs");
const assert = (cond, msg) => { if (!cond) { console.error("FAIL: " + msg); process.exit(1); } };
const src = fs.readFileSync(process.env.TEST_ROOT + "/control-plane/public/app.js", "utf8");
const start = src.indexOf("function attentionAgentItems(");
assert(start !== -1, "attentionAgentItems not found");
const end = src.indexOf("\n}", start);
assert(end !== -1, "attentionAgentItems end not found");
const fn = new Function("return (" + src.slice(start, end + 2) + ")")();
const items = fn([
  { kind: "reply", conversationId: "c1", conversation_name: "Home Control" },
  { kind: "reply", conversationId: "c1", conversation_name: "Home Control" },
  { kind: "reply", conversationId: "c2" },
  null,
  { kind: "reply", conversation_name: "no id" },
]);
assert(items.length === 2, "dedupe: one item per conversation, junk dropped");
assert(items[0].id === "c1" && items[0].name === "Home Control", "first item keeps id + name");
assert(items[1].id === "c2" && items[1].name === "another conversation", "unnamed chat falls back to a generic label");
assert(fn([]).length === 0 && fn().length === 0, "empty/missing input yields no items");
console.log("  ok: attentionAgentItems unit");
' || fail "attentionAgentItems unit test"

echo "  ok: cross-chat-alerts static"
