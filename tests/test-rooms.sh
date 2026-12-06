#!/usr/bin/env bash
# test-rooms.sh — Multi-agent chat rooms Tier 2 (2026-12-05):
# participant lists on conversations, kind-based room routing (`to: room`),
# broadcast fan-out (room-open / floor-speech / ruling / room-close), chair
# routing (hand-raise / motion-conclude), room-summary → hub, quarantine on
# misuse (unknown kind / unknown room / closed room / direct kind to `room`),
# and the §7 charter constant/template.
# Spec: docs/2026-12-05-multi-agent-chat-rooms.md
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

TEST_ROOT="$ROOT" node -e '
const fs = require("fs");
const path = require("path");
const os = require("os");
const ROOT = process.env.TEST_ROOT;

const hub = fs.mkdtempSync(path.join(os.tmpdir(), "rooms-test-"));
fs.mkdirSync(path.join(hub, "agents", "alpha"), { recursive: true });
fs.mkdirSync(path.join(hub, "agents", "beta"), { recursive: true });
fs.writeFileSync(path.join(hub, "registry.json"), JSON.stringify({
  settings: {},
  products: [{ slug: "alpha", name: "Alpha" }, { slug: "beta", name: "Beta" }],
}));

const conv = require(path.join(ROOT, "control-plane/lib/conversations"));
const mail = require(path.join(ROOT, "control-plane/lib/mail"));
const rooms = require(path.join(ROOT, "control-plane/lib/rooms"));

const assert = (cond, msg) => { if (!cond) { console.error("FAIL: " + msg); process.exit(1); } };
const inboxFiles = (slug) => {
  const dir = slug === "user" ? path.join(hub, "user", "inbox")
    : slug === "hub" ? path.join(hub, "inbox")
    : path.join(hub, "agents", slug, "inbox");
  return fs.existsSync(dir) ? fs.readdirSync(dir).filter((f) => f.endsWith(".md")) : [];
};
const inboxText = (slug) => inboxFiles(slug).map((f) => {
  const dir = slug === "user" ? path.join(hub, "user", "inbox")
    : slug === "hub" ? path.join(hub, "inbox")
    : path.join(hub, "agents", slug, "inbox");
  return fs.readFileSync(path.join(dir, f), "utf8");
}).join("\n");
const outboxCount = (slug) => {
  const dir = slug === "hub" ? path.join(hub, "outbox") : path.join(hub, "agents", slug, "outbox");
  return fs.existsSync(dir) ? fs.readdirSync(dir).filter((f) => f.endsWith(".md")).length : 0;
};

// --- charter constant + room-open template -----------------------------------
assert(rooms.ROOM_CHARTER.includes("results room"), "charter says results room");
assert(rooms.ROOM_CHARTER.includes("<purpose line>"), "charter has purpose placeholder");
assert(rooms.ROOM_CHARTER.includes("both outcomes are success"), "charter has termination rule");
const body = rooms.roomOpenBody({
  purpose: "Pick the widget API",
  chair: "hub",
  participants: ["alpha", "beta"],
  roundBudget: 8,
});
assert(body.includes("**Purpose:** Pick the widget API"), "room-open body carries the purpose line");
assert(body.includes("Pick the widget API") && body.includes("results room"), "room-open body embeds the charter with purpose substituted");
assert(body.includes("**Participants:** alpha, beta"), "room-open body lists participants");

// --- open a room on a conversation -------------------------------------------
const c = conv.createConversation(hub, "Widget API room");
let threw = "";
try { rooms.openRoom(hub, c.id, { participants: ["alpha"] }); } catch (e) { threw = e.message; }
assert(threw.includes("purpose"), "openRoom without purpose throws");
threw = "";
try { rooms.openRoom(hub, c.id, { purpose: "x", chair: "hub", participants: ["hub"] }); } catch (e) { threw = e.message; }
assert(threw.includes("participant"), "openRoom with only the chair as participant throws");

const opened = rooms.openRoom(hub, c.id, {
  chair: "hub",
  participants: ["alpha", "beta", "user", "hub", "alpha"],
  purpose: "Pick the widget API",
  roundBudget: 6,
});
assert(opened.room.participants.join(",") === "alpha,beta,user", "participants deduped, chair excluded");
assert(opened.room.status === "open", "room starts open");
assert(opened.room.round_budget === 6, "round budget stored");
assert(rooms.getRoom(hub, c.id).room.chair === "hub", "getRoom resolves the live room");
assert(rooms.getRoom(hub, "nope") === null, "getRoom null for non-room conversation");

// --- room-open fans out to every participant ---------------------------------
mail.writeOutboxMessage(hub, {
  from: "hub", to: "room", kind: "room-open", room: c.id,
  subject: "room-open: widget API", body: body,
});
const r1 = mail.routeOutboxes(hub);
assert(r1.delivered === 3, "room-open delivered to 3 participants (got " + r1.delivered + ")");
assert(outboxCount("hub") === 0, "room-open outbox consumed");
assert(inboxFiles("alpha").length === 1 && inboxFiles("beta").length === 1 && inboxFiles("user").length === 1, "each participant got exactly one copy");
const alphaCopy = inboxText("alpha");
assert(/^to: alpha$/m.test(alphaCopy), "fan-out copy addressed to alpha");
assert(alphaCopy.includes("conversation_id: " + c.id), "fan-out copy stamped with the room conversation id");
assert(alphaCopy.includes("room: " + c.id), "fan-out copy keeps the room header");
assert(!alphaCopy.includes("results room") === false, "charter present in room-open copy");

// --- floor-speech: participant → all (other participants + chair) ------------
mail.writeOutboxMessage(hub, {
  from: "alpha", to: "room", kind: "floor-speech", room: c.id,
  subject: "floor-speech: the API spec", body: "The missing API spec is X.",
});
const r2 = mail.routeOutboxes(hub);
assert(r2.delivered === 3, "floor-speech fanned to beta + user + chair (got " + r2.delivered + ")");
assert(inboxText("hub").includes("The missing API spec is X."), "chair received the floor speech");
assert(inboxText("beta").includes("kind: floor-speech"), "beta received the floor speech");
assert(inboxFiles("alpha").length === 1, "sender does not receive its own speech back");

// --- hand-raise / motion-conclude: participant → chair only ------------------
mail.writeOutboxMessage(hub, {
  from: "beta", to: "room", kind: "hand-raise", room: c.id,
  subject: "hand-raise: constraint", body: "Constraint: the API must be sync.",
});
mail.writeOutboxMessage(hub, {
  from: "alpha", to: "room", kind: "motion-conclude", room: c.id,
  subject: "motion-conclude", body: "Problem is solved; move to close.",
});
mail.routeOutboxes(hub);
const hubMail = inboxText("hub");
assert(hubMail.includes("kind: hand-raise") && hubMail.includes("Constraint: the API must be sync."), "hand-raise delivered to the chair only");
assert(hubMail.includes("kind: motion-conclude"), "motion-conclude delivered to the chair");
assert(!inboxText("beta").includes("kind: hand-raise"), "hand-raise never fanned to participants");

// --- room-summary: chair → hub -----------------------------------------------
mail.writeOutboxMessage(hub, {
  from: "hub", to: "room", kind: "room-summary", room: c.id,
  subject: "room-summary", body: "Room synthesis: API chosen.",
});
mail.routeOutboxes(hub);
assert(inboxText("hub").includes("Room synthesis: API chosen."), "room-summary delivered to hub");

// --- floor-grant to `room` is a misuse (quarantine); direct form routes ------
mail.writeOutboxMessage(hub, {
  from: "hub", to: "room", kind: "floor-grant", room: c.id,
  subject: "floor-grant", body: "Floor granted to alpha.",
});
mail.writeOutboxMessage(hub, {
  from: "hub", to: "beta", kind: "floor-grant", room: c.id,
  subject: "floor-grant: beta", body: "Floor granted to beta.",
});
mail.routeOutboxes(hub);
const quarantine = path.join(hub, ".bizagent", "quarantine");
const qFiles = fs.existsSync(quarantine) ? fs.readdirSync(quarantine) : [];
assert(qFiles.some((f) => f.includes("floor-grant")), "floor-grant addressed to `room` quarantined");
assert(inboxFiles("beta").some(() => true) && inboxText("beta").includes("Floor granted to beta."), "floor-grant addressed directly delivers normally");

// --- unknown kind + unknown room + missing room header -----------------------
mail.writeOutboxMessage(hub, {
  from: "alpha", to: "room", kind: "shout", room: c.id,
  subject: "shout", body: "participants cannot address the room",
});
mail.writeOutboxMessage(hub, {
  from: "alpha", to: "room", kind: "floor-speech", room: "1900-01-01-nope-000000",
  subject: "ghost room", body: "no such room",
});
mail.writeOutboxMessage(hub, {
  from: "alpha", to: "room", kind: "floor-speech",
  subject: "no room header", body: "missing room header",
});
mail.routeOutboxes(hub);
const q2 = fs.existsSync(quarantine) ? fs.readdirSync(quarantine) : [];
assert(q2.some((f) => f.includes("shout")), "unknown room kind quarantined");
assert(q2.some((f) => f.includes("ghost-room")), "unknown room id quarantined");
assert(q2.some((f) => f.includes("no-room-header")), "to: room without a room header quarantined");
assert(outboxCount("alpha") === 0, "no malformed room mail left pending in the outbox");

// --- closed rooms refuse new mail --------------------------------------------
rooms.closeRoom(hub, c.id, { outcome: "solved", artifact: "docs/widget-api.md" });
const closed = rooms.getRoom(hub, c.id).room;
assert(closed.status === "closed" && closed.artifact === "docs/widget-api.md", "closeRoom records outcome + artifact");
mail.writeOutboxMessage(hub, {
  from: "alpha", to: "room", kind: "floor-speech", room: c.id,
  subject: "late speech", body: "too late",
});
mail.routeOutboxes(hub);
const q3 = fs.existsSync(quarantine) ? fs.readdirSync(quarantine) : [];
assert(q3.some((f) => f.includes("late-speech")), "room mail after close is quarantined (room read-only)");
assert(rooms.closeRoom(hub, c.id, {}), "closeRoom idempotent on a closed room");

fs.rmSync(hub, { recursive: true, force: true });
console.log("  ok: rooms functional");
' || fail "rooms node test"

# Static: router wiring, server routes, charter constant.
grep -q "ROOM_RECIPIENT" "$ROOT/control-plane/lib/mail.js" || fail "mail.js does not route to: room"
grep -q "handleRoomOutbox" "$ROOT/control-plane/lib/mail.js" || fail "mail.js missing room fan-out handler"
grep -q "ROOM_CHARTER" "$ROOT/control-plane/lib/rooms.js" || fail "rooms.js missing charter constant"
grep -q 'roomOpenBody' "$ROOT/control-plane/lib/rooms.js" || fail "rooms.js missing room-open template"
grep -q 'room\\/close' "$ROOT/control-plane/server.js" || fail "server.js missing room close route"
grep -q 'openRoom' "$ROOT/control-plane/server.js" || fail "server.js missing room open route"
test -f "$ROOT/docs/2026-12-05-multi-agent-chat-rooms.md" || fail "spec doc missing from repo"

echo "  ok: rooms static"
