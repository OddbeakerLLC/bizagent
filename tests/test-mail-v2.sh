#!/usr/bin/env bash
# test-mail-v2.sh — framework rework step 1 (2026-12-08): filename-is-the-envelope
# mail format behind registry settings.mail_v2.
#
# Covers: mail-format.js filename/body round-trips + collision bump, v2
# writeOutboxMessage (single hub-wide outbox, no frontmatter, kind refused,
# cid sidecar, dedupe), v2 routeOutboxes (agent→hub completion notice, hub→agent
# pending work, user guard, quarantine, deferred poller, form-request channel,
# room fan-out), legacy mode unchanged with the flag off, and the real scripts
# (send-message.sh, request-form.sh, defer.sh) end-to-end incl. the stale
# body-file guard and defer cancel.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fail() { echo "  FAIL: $1"; exit 1; }

if ! command -v node >/dev/null 2>&1; then
  echo "  ok: mail v2 (node not installed)"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/scripts"
cp "$ROOT/scripts/bizagent-control-plane.js" "$TMP/scripts/"
cp "$ROOT/scripts/send-message.sh" "$ROOT/scripts/request-form.sh" \
   "$ROOT/scripts/write-message.sh" "$ROOT/scripts/defer.sh" "$TMP/scripts/"
mkdir -p "$TMP/scripts/lib"
cp "$ROOT/scripts/lib/defer-fire.sh" "$ROOT/scripts/lib/log-ts.sh" "$TMP/scripts/lib/"
cp -R "$ROOT/control-plane" "$TMP/control-plane"
chmod +x "$TMP/scripts/"*.sh

make_hub() { # $1 = name, $2 = mail_v2 (true/false)
  local hub="$TMP/$1"
  mkdir -p "$hub/agents/alpha/inbox/archive" "$hub/agents/beta/inbox/archive"
  cat > "$hub/registry.json" <<JSON
{"settings":{"mail_v2":$2,"mail_filename_stamp":$2},"products":[{"slug":"alpha","name":"Alpha","agent_name":"Agent A","projects":[]},{"slug":"beta","name":"Beta","agent_name":"Agent B","projects":[]}]}
JSON
  echo "$hub"
}

# --- Part 1: in-process unit + routing tests (v2 hub) -------------------------
HUB="$(make_hub v2hub true)" TEST_ROOT="$ROOT" node -e '
const fs = require("fs");
const path = require("path");
const ROOT = process.env.TEST_ROOT;
const hub = process.env.HUB;
const mf = require(path.join(ROOT, "control-plane/lib/mail-format"));
const mail = require(path.join(ROOT, "control-plane/lib/mail"));
const conv = require(path.join(ROOT, "control-plane/lib/conversations"));
const assert = (cond, msg) => { if (!cond) { console.error("FAIL: " + msg); process.exit(1); } };

// 1. filename round-trip (plain + room), legacy refusal, body round-trip.
const name = mf.buildMailFilename({ timestampMs: 1700000000000, from: "alpha", to: "hub", stamp: true });
assert(name === "2023-11-14T221320Z--alpha--hub.md", "plain v2 filename (UTC stamp): " + name);
const parsed = mf.parseMailFilename(name);
assert(parsed && parsed.timestampMs === 1700000000000 && parsed.from === "alpha" && parsed.to === "hub", "plain parse");
// UTC stamp invariants: fixed width, lexicographic sort is chronological
// (incl. the month/year rollover), strict parse rejects non-calendar values.
assert(mf.formatStamp(1700000000000) === "2023-11-14T221320Z", "formatStamp value");
assert(mf.parseStamp("2023-11-14T221320Z") === 1700000000000, "parseStamp round-trip");
assert(mf.parseStamp("2023-11-14T221320.5Z") === null && mf.parseStamp("2023-11-14T22132Z") === null, "parseStamp rejects wrong shapes");
assert(mf.parseStamp("2023-13-40T996199Z") === null, "parseStamp rejects non-calendar values");
const rollover = [Date.parse("2023-12-31T23:59:59Z"), Date.parse("2024-01-01T00:00:00Z")].map((ms) => mf.buildMailFilename({ timestampMs: ms, from: "a", to: "b", stamp: true }));
assert(rollover[0] < rollover[1], "stamp sort crosses the year boundary: " + rollover.join(" < "));
const seq = [1700000000000, 1700000001000, 1700000002000].map((ms) => mf.buildMailFilename({ timestampMs: ms, from: "a", to: "b", stamp: true }));
assert(seq[0] < seq[1] && seq[1] < seq[2], "lexicographic stamp sort is chronological");
// Legacy epoch-ms v2 filenames (pre-2026-12-11) still parse; boot migrates them.
const legacyParsed = mf.parseMailFilename("1797025622028--alpha--hub.md");
assert(legacyParsed && legacyParsed.timestampMs === 1797025622028 && legacyParsed.from === "alpha" && legacyParsed.to === "hub", "legacy epoch-ms v2 filename still parses");
assert(mf.parseMailFilename("2026-13-40T996199Z--alpha--hub.md") === null, "invalid stamp filename parses as null");
const roomName = mf.buildMailFilename({ timestampMs: 1, from: "alpha", to: "room", roomId: "2026-12-08-room-x-abc123", roomKind: "floor-speech", stamp: true });
const roomParsed = mf.parseMailFilename(roomName);
assert(roomParsed && roomParsed.to === "room" && roomParsed.roomId === "2026-12-08-room-x-abc123" && roomParsed.roomKind === "floor-speech", "room filename round-trip");
assert(mf.parseMailFilename("2026-12-08-alpha-subject.md") === null, "legacy filename parses as null under v2");
assert(mf.parseMailFilename("junk.md") === null, "junk parses as null");
const body = mf.buildMailBody("Short subject", "Line one\n\nLine two");
assert(body === "Short subject\n\nLine one\n\nLine two\n", "body shape");
const back = mf.parseMailBody(body);
assert(back.subject === "Short subject" && back.body === "Line one\n\nLine two", "body parse round-trip");
assert(mf.mailSubjectFrom("subject: legacy subj\n\nbody", "2026-12-08-a-b.md") === "legacy subj", "legacy subject via mailSubjectFrom");
assert(mf.mailSubjectFrom(body, name) === "Short subject", "v2 subject via mailSubjectFrom");

// 2. writeMailFile collision bump keeps the filename parseable (scratch dir).
const scratch = path.join(hub, ".bizagent", "scratch-collision");
const w1 = mf.writeMailFile(scratch, { timestampMs: 1700000000001, from: "alpha", to: "beta", subject: "s", body: "b", stamp: true });
const w2 = mf.writeMailFile(scratch, { timestampMs: 1700000000001, from: "alpha", to: "beta", subject: "s", body: "b2", stamp: true });
assert(w1.basename !== w2.basename, "collision bump produces a unique name");
assert(mf.parseMailFilename(w2.basename).timestampMs === 1700000001000, "bump is +1 s (second-precision stamp), still parseable");

// 3. writeOutboxMessage v2: single hub-wide outbox, no frontmatter, guards.
const c1 = conv.createConversation(hub, "Alpha chat", { products: ["alpha"] });
const written = mail.writeOutboxMessage(hub, { from: "alpha", to: "hub", subject: "status", body: "all green", conversationId: c1.id });
assert(written.outbox === path.join(hub, "outbox"), "v2 outbox is the single hub-wide outbox");
assert(mf.parseMailFilename(written.basename) !== null, "v2 filename");
const outText = fs.readFileSync(written.file, "utf8");
assert(!outText.startsWith("---"), "no frontmatter under v2");
assert(outText.startsWith("status\n\nall green"), "subject line + blank line + body");
assert(mf.lookupMailConversationId(hub, written.basename) === c1.id, "conversation id recorded in the sidecar");
let threw = false;
try { mail.writeOutboxMessage(hub, { from: "alpha", to: "hub", subject: "x", body: "y", kind: "form-request" }); } catch (_e) { threw = true; }
assert(threw, "kind is refused under v2 (forms are not mail)");
threw = false;
try { mail.writeOutboxMessage(hub, { from: "alpha", to: "hub", subject: "x", body: "y", requestingAgent: "beta" }); } catch (_e) { threw = true; }
assert(threw, "requesting_agent is refused under v2");
const dup = mail.writeOutboxMessage(hub, { from: "alpha", to: "hub", subject: "status", body: "all green" });
assert(dup.file === written.file, "identical body dedupes to the existing file");

// 4. routeOutboxes v2: agent→hub completion notice; hub→agent pending work.
const routed1 = mail.routeOutboxes(hub);
assert(routed1.delivered >= 1, "agent→hub mail delivered");
const hubInbox = fs.readdirSync(path.join(hub, "inbox")).filter((f) => f.endsWith(".md"));
assert(hubInbox.length === 1 && mf.parseMailFilename(hubInbox[0]).from === "alpha", "delivered into hub inbox with v2 filename");
assert(fs.readdirSync(path.join(hub, "outbox")).filter((f) => f.endsWith(".md")).length === 0, "outbox consumed");
const c1data = conv.getConversation(hub, c1.id);
assert((c1data.messages || []).some((m) => m.kind === "agent-completion"), "agent completion notice stamped on the bound chat");

mail.writeOutboxMessage(hub, { from: "hub", to: "alpha", subject: "task", body: "do the thing", conversationId: c1.id });
mail.routeOutboxes(hub);
const alphaInbox = fs.readdirSync(path.join(hub, "agents/alpha/inbox")).filter((f) => f.endsWith(".md"));
assert(alphaInbox.length === 1, "hub→agent delivered to the agent inbox");
assert(conv.getPendingAgentWorkConversationId(hub, "alpha") === c1.id, "pending agent work bound via sidecar cid");

// 5. guards: user mail only from hub (held, like legacy); junk + unknown recipient quarantined.
mf.writeMailFile(path.join(hub, "outbox"), { from: "alpha", to: "user", subject: "sneak", body: "no", stamp: true });
mf.writeMailFile(path.join(hub, "outbox"), { from: "alpha", to: "nosuch", subject: "lost", body: "no", stamp: true });
fs.writeFileSync(path.join(hub, "outbox", "garbage.md"), "not a v2 mail\n");
const routed2 = mail.routeOutboxes(hub);
assert(routed2.warnings >= 2 && routed2.quarantined >= 1, "user-guard + unknown-recipient warnings, quarantine count");
const qdir = path.join(hub, ".bizagent", "quarantine");
assert(fs.existsSync(qdir) && fs.readdirSync(qdir).some((f) => f === "garbage.md"), "unparseable mail quarantined");
const leftInOutbox = fs.readdirSync(path.join(hub, "outbox")).filter((f) => f.endsWith(".md")).sort();
assert(leftInOutbox.length === 2 && leftInOutbox.some((f) => /--alpha--nosuch\.md$/.test(f)) && leftInOutbox.some((f) => /--alpha--user\.md$/.test(f)), "non-hub user mail held + unknown recipient left with WARN (legacy parity), never delivered");

// 5b. unknown-recipient grace: after N consecutive unknown_recipient warns the
// file is quarantined (like missing-to) instead of warning every tick forever.
process.env.BIZAGENT_MAIL_UNKNOWN_RECIPIENT_TICKS = "3";
const stuck = mf.writeMailFile(path.join(hub, "outbox"), { from: "alpha", to: "nosuch", subject: "stuck", body: "no", stamp: true });
let stuckQuarantined = false;
for (let i = 0; i < 5 && !stuckQuarantined; i++) {
  mail.routeOutboxes(hub);
  stuckQuarantined = fs.existsSync(path.join(qdir, stuck.basename)) || fs.readdirSync(qdir).some((f) => f.endsWith("-" + stuck.basename));
}
assert(stuckQuarantined, "unknown-recipient file quarantined after the grace threshold");
assert(!fs.existsSync(stuck.file), "quarantined unknown-recipient file left the outbox");
const graceState = JSON.parse(fs.readFileSync(path.join(hub, ".bizagent", "mail-unknown-recipient.json"), "utf8"));
assert(Object.keys(graceState).length === 0, "grace state pruned after quarantine: " + JSON.stringify(graceState));
delete process.env.BIZAGENT_MAIL_UNKNOWN_RECIPIENT_TICKS;

// 6. deferred poller: due file delivered, future file stays.
const defDir = mf.deferredDir(hub);
fs.mkdirSync(defDir, { recursive: true });
mf.writeMailFile(defDir, { timestampMs: Date.now() - 60000, from: "hub", to: "beta", subject: "wake: due now", body: "due body" });
mf.writeMailFile(defDir, { timestampMs: Date.now() + 600000, from: "hub", to: "beta", subject: "wake: later", body: "later body" });
mail.routeOutboxes(hub);
const betaInbox = fs.readdirSync(path.join(hub, "agents/beta/inbox")).filter((f) => f.endsWith(".md"));
assert(betaInbox.length === 1 && /--hub--beta\.md$/.test(betaInbox[0]), "due deferred mail delivered");
assert(fs.readdirSync(defDir).filter((f) => f.endsWith(".md")).length === 1, "future deferred mail stays");

// 7. form requests: own channel, card appended, file consumed; bad → rejected.
const forms = require(path.join(ROOT, "control-plane/lib/forms"));
const dgen = "```dgen\n<{API key request}>\n<{Key [P:key,64]}>\n<{[B:cancel,Cancel][B:submit,Submit]}>\n```";
forms.writeFormRequestFile(hub, { from: "alpha", body: "Need a key please.\n\n" + dgen });
fs.writeFileSync(path.join(forms.formRequestsDir(hub), "123-bad.md"), "no dgen block here\n");
const fr = mail.routeOutboxes(hub);
assert(fr.delivered >= 1, "form request turned into a card");
const c1after = conv.getConversation(hub, c1.id);
const card = (c1after.messages || []).find((m) => m.kind === "form-request");
assert(card && card.agent === "alpha" && card.form && card.form.fields.length === 1 && card.form.buttons.length === 2, "form card parsed (title row + field row + buttons row)");
assert(card.form.title === "API key request", "first dgen text row is the title");
assert(fs.readdirSync(forms.formRequestsDir(hub)).filter((f) => f.endsWith(".md")).length === 0, "form-request file consumed");
assert(fs.readdirSync(path.join(forms.formRequestsDir(hub), "rejected")).some((f) => f === "123-bad.md"), "malformed request moved to rejected/");

// 8. room mail fan-out under v2.
const roomConv = conv.createConversation(hub, "Room conv");
const rooms = require(path.join(ROOT, "control-plane/lib/rooms"));
rooms.openRoom(hub, roomConv.id, { chair: "hub", participants: ["alpha", "beta"], purpose: "coordinate the rework" });
mf.writeMailFile(path.join(hub, "outbox"), { from: "alpha", to: "room", roomId: roomConv.id, roomKind: "floor-speech", subject: "floor", body: "speaking" });
mail.routeOutboxes(hub);
const hubGot = fs.readdirSync(path.join(hub, "inbox")).some((f) => mf.parseMailFilename(f) && mf.parseMailFilename(f).from === "alpha");
const betaGot = fs.readdirSync(path.join(hub, "agents/beta/inbox")).some((f) => mf.parseMailFilename(f) && mf.parseMailFilename(f).from === "alpha");
assert(hubGot && betaGot, "room broadcast delivered to chair + participants (sender excluded)");

// 9. migrateEpochMailFilenames: legacy epoch-ms v2 names -> UTC stamps,
// timestamp preserved, junk untouched, idempotent.
const migDir = path.join(hub, ".bizagent", "scratch-migrate");
fs.mkdirSync(migDir, { recursive: true });
fs.writeFileSync(path.join(migDir, "1797025622028--alpha--hub.md"), "Subject A\n\nbody A\n");
fs.writeFileSync(path.join(migDir, "1797025622029--hub--beta.md"), "Subject B\n\nbody B\n");
fs.writeFileSync(path.join(migDir, "2026-12-11T214653Z--alpha--hub.md"), "already stamped\n");
fs.writeFileSync(path.join(migDir, "garbage.md"), "not v2\n");
const renamed = mf.migrateEpochMailFilenames([migDir]);
assert(renamed === 2, "migration renames exactly the legacy epoch files, got " + renamed);
assert(fs.existsSync(path.join(migDir, "2026-12-11T214653Z--alpha--hub.md")), "already-stamped file untouched");
assert(fs.existsSync(path.join(migDir, "garbage.md")), "junk file untouched");
const migNames = fs.readdirSync(migDir).filter((f) => /--alpha--hub\.md$/.test(f));
assert(migNames.length === 2 && migNames.every((f) => mf.parseMailFilename(f) !== null), "migrated names parse");
const migParsed = mf.parseMailFilename(migNames.find((f) => f !== "2026-12-11T214653Z--alpha--hub.md"));
assert(migParsed && migParsed.timestampMs === 1797025622000, "migration preserves the original timestamp to stamp (second) precision");
assert(mf.migrateEpochMailFilenames([migDir]) === 0, "migration is idempotent");
' 2>&1 || fail "v2 in-process block"

# --- Part 2: legacy mode unchanged with the flag off --------------------------
HUB="$(make_hub legacyhub false)" TEST_ROOT="$ROOT" node -e '
const fs = require("fs");
const path = require("path");
const ROOT = process.env.TEST_ROOT;
const hub = process.env.HUB;
const mail = require(path.join(ROOT, "control-plane/lib/mail"));
const mf = require(path.join(ROOT, "control-plane/lib/mail-format"));
const assert = (cond, msg) => { if (!cond) { console.error("FAIL: " + msg); process.exit(1); } };
const written = mail.writeOutboxMessage(hub, { from: "alpha", to: "beta", subject: "legacy", body: "old world" });
assert(written.outbox === path.join(hub, "agents/alpha/outbox"), "legacy per-agent outbox with the flag off");
const text = fs.readFileSync(written.file, "utf8");
assert(text.startsWith("---\nfrom: alpha"), "legacy frontmatter intact");
assert(/^\d{4}-\d{2}-\d{2}-/.test(path.basename(written.file)), "legacy date filename (date-prefixed, not hardcoded to a fixed day)");
assert(mf.mailV2Enabled(hub) === false, "flag reads false");
mail.routeOutboxes(hub);
const delivered = fs.readdirSync(path.join(hub, "agents/beta/inbox")).filter((f) => f.endsWith(".md"));
assert(delivered.length === 1 && delivered[0] === path.basename(written.file), "legacy routing delivers the legacy file");
' 2>&1 || fail "legacy-mode block"

# --- Part 2b: v2 with the stamp flag OFF still emits epoch-ms filenames -------
# (rollout compat: between the code sync and the operator's CP restart the
# running control plane parses epoch-ms only, so emission stays epoch until
# settings.mail_filename_stamp flips together with the restart.)
HUB="$(make_hub v2epochhub true)" TEST_ROOT="$ROOT" node -e '
const fs = require("fs");
const path = require("path");
const ROOT = process.env.TEST_ROOT;
const hub = process.env.HUB;
const mail = require(path.join(ROOT, "control-plane/lib/mail"));
const mf = require(path.join(ROOT, "control-plane/lib/mail-format"));
const assert = (cond, msg) => { if (!cond) { console.error("FAIL: " + msg); process.exit(1); } };
// The make_hub template tied the stamp flag to mail_v2; flip it off here.
const regPath = path.join(hub, "registry.json");
const reg = JSON.parse(fs.readFileSync(regPath, "utf8"));
reg.settings.mail_filename_stamp = false;
fs.writeFileSync(regPath, JSON.stringify(reg));
assert(mf.mailV2Enabled(hub) === true && mf.stampFilenamesEnabled(hub) === false, "v2 on, stamp emission off");
const written = mail.writeOutboxMessage(hub, { from: "alpha", to: "hub", subject: "epoch compat", body: "pre-restart write" });
assert(/^[0-9]+--alpha--hub\.md$/.test(written.basename), "stamp-off v2 write is epoch-ms: " + written.basename);
assert(mf.parseMailFilename(written.basename) !== null, "epoch name parses under the new parser too");
// Deferred poller delivery also stays epoch while the flag is off.
const defDir = mf.deferredDir(hub);
mf.writeMailFile(defDir, { timestampMs: Date.now() - 60000, from: "hub", to: "beta", subject: "wake: due", body: "b" });
mail.routeOutboxes(hub);
const betaInbox = fs.readdirSync(path.join(hub, "agents/beta/inbox")).filter((f) => f.endsWith(".md"));
assert(betaInbox.length === 1 && /^[0-9]+--hub--beta\.md$/.test(betaInbox[0]), "stamp-off deferred delivery keeps epoch names");
' 2>&1 || fail "stamp-off compat block"

# --- Part 3: real-script e2e (send-message.sh, request-form.sh, defer.sh) -----
HUB="$(make_hub e2ehub true)"
TEST_ROOT="$ROOT" HUB="$HUB" node -e '
const path = require("path");
const conv = require(path.join(process.env.TEST_ROOT, "control-plane/lib/conversations"));
conv.createConversation(process.env.HUB, "Alpha chat", { products: ["alpha"] });
'

# send-message.sh writes the v2 envelope into the single outbox.
"$TMP/scripts/send-message.sh" --hub "$HUB" --to hub --from alpha --subject "smoke send" --body "e2e body" >/dev/null 2>&1 \
  || fail "send-message.sh exited nonzero"
SENDFILE="$(ls "$HUB/outbox" | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z--alpha--hub\.md$' | head -1)"
[ -n "$SENDFILE" ] || fail "send-message.sh wrote no v2 outbox file"
[ "$(head -1 "$HUB/outbox/$SENDFILE")" = "smoke send" ] || fail "subject is not the first body line"
[ -z "$(sed -n '2p' "$HUB/outbox/$SENDFILE")" ] || fail "no blank line after subject"

# stale body-file guard.
printf 'stale\n' > "$TMP/stale-body.md"
touch -d "20 minutes ago" "$TMP/stale-body.md"
if "$TMP/scripts/send-message.sh" --hub "$HUB" --to hub --from alpha --subject "stale" --body-file "$TMP/stale-body.md" >/dev/null 2>&1; then
  fail "stale body file was not refused"
fi
"$TMP/scripts/send-message.sh" --hub "$HUB" --to hub --from alpha --subject "stale ok" \
  --body-file "$TMP/stale-body.md" --allow-stale-body-file >/dev/null 2>&1 \
  || fail "--allow-stale-body-file did not override the guard"

# route-once delivers the agent mail.
node "$TMP/scripts/bizagent-control-plane.js" route-once --hub "$HUB" >/dev/null 2>&1 || fail "route-once failed"
ls "$HUB/inbox" | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z--alpha--hub\.md$' || fail "routed mail not in hub inbox"

# request-form.sh: dgen tokens inside <{...}>; buttons row is also a <{...}> row.
cat > "$TMP/form-body.md" <<'EOF'
Please provide the deploy token.

```dgen
<{Deploy token request}>
<{Token [P:token,128]}>
<{[B:cancel,Cancel][B:submit,Submit]}>
```
EOF
"$TMP/scripts/request-form.sh" --hub "$HUB" --title "Deploy token" --from alpha --body-file "$TMP/form-body.md" >/dev/null 2>&1 \
  || fail "request-form.sh exited nonzero"
ls "$HUB/.bizagent/form-requests" 2>/dev/null | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z-alpha\.md$' || fail "form-request file not in .bizagent/form-requests/"
count_cards() {
  TEST_ROOT="$ROOT" HUB="$HUB" node -e '
const path = require("path");
const conv = require(path.join(process.env.TEST_ROOT, "control-plane/lib/conversations"));
const hub = process.env.HUB;
const convs = conv.listConversations(hub).filter((c) => (c.products || []).includes("alpha"));
let n = 0;
for (const c of convs) n += (conv.getConversation(hub, c.id).messages || []).filter((m) => m.kind === "form-request").length;
console.log(n);
'
}
BEFORE_CARDS="$(count_cards)"
node "$TMP/scripts/bizagent-control-plane.js" route-once --hub "$HUB" >/dev/null 2>&1 || fail "route-once (form) failed"
[ -z "$(ls "$HUB/.bizagent/form-requests" 2>/dev/null)" ] || fail "form-request file not consumed by the poller"
AFTER_CARDS="$(count_cards)"
[ "$AFTER_CARDS" -gt "$BEFORE_CARDS" ] || fail "no form-request card appended to the alpha chat"

# defer.sh v2: deferred directory + poller backend, no defer-wake mail.
"$TMP/scripts/defer.sh" --hub "$HUB" --to alpha --from hub --in 10m --once-key "t:v2defer" \
  --subject "wake: later test" --body "later body" >/dev/null 2>&1 || fail "defer.sh v2 exited nonzero"
DEFFILE="$(ls "$HUB/.bizagent/deferred" 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z--hub--alpha\.md$' | head -1)"
[ -n "$DEFFILE" ] || fail "defer.sh v2 wrote no .bizagent/deferred file"
DUE_S="$(python3 -c "import datetime,sys; print(int(datetime.datetime.strptime(sys.argv[1],'%Y-%m-%dT%H%M%SZ').replace(tzinfo=datetime.timezone.utc).timestamp()))" "${DEFFILE%%--*}")"
NOW_S="$(date +%s)"
[ "$DUE_S" -gt "$NOW_S" ] || fail "deferred filename timestamp is not in the future"
grep -q '"timer_backend": "poller"' "$HUB/.bizagent/defer/pending/"*.json || fail "pending meta does not use the poller backend"
# Not yet due → stays; force due by renaming to a past timestamp → delivered.
node "$TMP/scripts/bizagent-control-plane.js" route-once --hub "$HUB" >/dev/null 2>&1
[ -f "$HUB/.bizagent/deferred/$DEFFILE" ] || fail "future deferred mail delivered early"
PAST="$(( (NOW_S - 60) * 1000 ))--hub--alpha.md"
mv "$HUB/.bizagent/deferred/$DEFFILE" "$HUB/.bizagent/deferred/$PAST"
node "$TMP/scripts/bizagent-control-plane.js" route-once --hub "$HUB" >/dev/null 2>&1
ls "$HUB/agents/alpha/inbox" | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z--hub--alpha\.md$' || fail "due deferred mail not delivered to alpha inbox (legacy epoch deferred name migrates to a stamp on delivery)"

# defer.sh --cancel removes the pending deferred file.
"$TMP/scripts/defer.sh" --hub "$HUB" --to alpha --from hub --in 10m --once-key "t:v2cancel" \
  --subject "wake: cancel me" --body "cancel body" >/dev/null 2>&1 || fail "defer.sh (cancel target) failed"
CFILE="$(ls "$HUB/.bizagent/deferred" | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z--hub--alpha\.md$' | head -1)"
[ -n "$CFILE" ] || fail "cancel-target deferred file missing"
CJSON="$(grep -l "$CFILE" "$HUB/.bizagent/defer/pending/"*.json | head -1)"
[ -n "$CJSON" ] || fail "pending meta for the cancel target not found"
"$TMP/scripts/defer.sh" --hub "$HUB" --cancel "$(basename "$CJSON" .json)" >/dev/null 2>&1 || fail "defer.sh --cancel failed"
[ ! -f "$HUB/.bizagent/deferred/$CFILE" ] || fail "cancel left the deferred file in place"

# legacy sandbox: send-message.sh delegates to write-message.sh (frontmatter).
HUB="$(make_hub e2elegacy false)"
mkdir -p "$HUB/agents/alpha/outbox"
"$TMP/scripts/send-message.sh" --hub "$HUB" --to beta --from alpha --subject "legacy send" --body "old body" >/dev/null 2>&1 \
  || fail "send-message.sh legacy delegation failed"
LEGACY="$(ls "$HUB/agents/alpha/outbox" 2>/dev/null | head -1)"
[ -n "$LEGACY" ] || fail "legacy delegation wrote no outbox file"
head -3 "$HUB/agents/alpha/outbox/$LEGACY" | grep -q "^---$" || fail "legacy delegation did not produce frontmatter mail"

# --- Part 4: send-destination surfaces conform to the active mail layout ------
# (scripts audit 2026-12-08): bx.sh path, the directory_path tool, and the
# dispatch template renderer must point agents at the outbox the router actually
# scans — the single hub-wide outbox under v2, the per-agent outbox under legacy.
# bx.sh resolves the hub from its own script location (no --hub), so give each
# sandbox hub its own copy under <hub>/scripts/.
for h in e2ehub e2elegacy; do
  mkdir -p "$TMP/$h/scripts"
  cp "$ROOT/scripts/bx.sh" "$TMP/$h/scripts/"
  chmod +x "$TMP/$h/scripts/bx.sh"
  # bx.sh resolves control-plane/lib as a sibling of scripts/ (real hub layout).
  ln -s "$TMP/control-plane" "$TMP/$h/control-plane"
done
for h in e2ehub e2elegacy; do
  mkdir -p "$TMP/$h/templates"
  cp "$ROOT/templates/dispatch.md.template" "$ROOT/templates/dispatch.small-model.md.template" "$TMP/$h/templates/"
done
node - "$TMP" "$ROOT" <<'NODE' || fail "send-destination v2 block failed"
const path = require('path');
const fs = require('fs');
const { execFileSync } = require('child_process');
const tmp = process.argv[2];
const root = process.argv[3];
const { directoryPath } = require(path.join(root, 'agent-runtime', 'src', 'directory-path.js'));
const { ensureDispatchPrompt } = require(path.join(tmp, 'control-plane', 'lib', 'dispatcher.js'));
const V2 = path.join(tmp, 'e2ehub');
const LEG = path.join(tmp, 'e2elegacy');
const check = (hub, expectOutbox, label) => {
  const bx = execFileSync(path.join(hub, 'scripts', 'bx.sh'), ['path', 'alpha', 'outbox'],
    { env: { ...process.env } }).toString().trim();
  if (bx !== expectOutbox) throw new Error(label + ': bx.sh path outbox = ' + bx);
  const dp = directoryPath({ hubRoot: hub, kind: 'outbox', slug: 'alpha', agentSlug: 'alpha' }).path;
  if (dp !== expectOutbox) throw new Error(label + ': directory_path outbox = ' + dp);
  fs.mkdirSync(path.join(hub, 'agents', 'alpha'), { recursive: true });
  ensureDispatchPrompt(hub, 'alpha', JSON.parse(fs.readFileSync(path.join(hub, 'registry.json'), 'utf8')));
  const disp = fs.readFileSync(path.join(hub, 'agents', 'alpha', '.dispatch.md'), 'utf8');
  const m = disp.match(/write replies to (\S+) \(prefer/);
  const tplOutbox = m ? m[1] : '(missing)';
  if (tplOutbox !== path.relative(hub, expectOutbox)) throw new Error(label + ': dispatch template outbox = ' + tplOutbox);
};
check(V2, path.join(V2, 'outbox'), 'v2');
check(LEG, path.join(LEG, 'agents', 'alpha', 'outbox'), 'legacy');
console.log('  send-destination surfaces: v2 -> hub outbox, legacy -> per-agent outbox');
NODE

# --- Part 5: messaging tool contract (inbox_read / mail_get / send_message) ----
# docs/2026-12-11-messaging-tool-contract.md — the tools are a layer ABOVE v2:
# real writeMailFile -> inbox_read -> mail_get -> send_message round-trip with
# the v2 filename parseable at every hop, one-message-per-call inbox walking,
# room skip, truncation + mail_get, contract error strings, and Option A
# archive semantics (handled trigger: read alone archives nothing).
MT_HUB="$TMP/mt-hub"
mkdir -p "$MT_HUB/agents/alpha/inbox/archive" "$MT_HUB/agents/beta/inbox" "$MT_HUB/outbox" \
         "$MT_HUB/company" "$MT_HUB/.bizagent/uploads" "$MT_HUB/scripts"
ln -s "$TMP/scripts/send-message.sh" "$MT_HUB/scripts/send-message.sh"
ln -s "$TMP/scripts/bizagent-control-plane.js" "$MT_HUB/scripts/bizagent-control-plane.js"
cat > "$MT_HUB/registry.json" <<'JSON'
{"settings":{"mail_v2":true,"mail_filename_stamp":true},"products":[{"slug":"alpha","name":"Alpha","projects":[]},{"slug":"beta","name":"Beta","projects":[]}]}
JSON
# Opt-out sandbox: hub-wide mail_tools: false (the default-ON opt-out path).
MT_OFF_HUB="$TMP/mt-optout"
mkdir -p "$MT_OFF_HUB/agents/alpha/inbox" "$MT_OFF_HUB/agents/beta/inbox"
cat > "$MT_OFF_HUB/registry.json" <<'JSON'
{"settings":{"mail_v2":true,"mail_filename_stamp":true,"mail_tools":false},"products":[{"slug":"alpha","name":"Alpha","projects":[]},{"slug":"beta","name":"Beta","projects":[]}]}
JSON
node - "$TMP" "$ROOT" "$MT_HUB" <<'NODE' || fail "messaging tool contract block failed"
const path = require('path');
const fs = require('fs');
const tmp = process.argv[2];
const root = process.argv[3];
const hub = process.argv[4];
const mf = require(path.join(root, 'control-plane/lib/mail-format'));
const mt = require(path.join(root, 'agent-runtime/src/mail-tools'));
const assert = (cond, msg) => { if (!cond) { console.error('FAIL: ' + msg); process.exit(1); } };

process.env.BIZAGENT_AGENT_SLUG = 'alpha';
delete process.env.BIZAGENT_CONVERSATION_ID;
mt.resetTurnState();

// Gate: default ON (settings.mail_tools unset — operator decision 2026-12-27);
// hub-wide opt-out (mail_tools: false) disables.
assert(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: 'alpha' }) === true, 'mail_tools gate on by default (unset)');
assert(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: 'hub' }) === true, 'default on covers the hub agent too');
assert(mt.mailToolsEnabled({ hubRoot: tmp + '/mt-optout', agentSlug: 'alpha' }) === false, 'hub-wide mail_tools: false opts out');
assert(mt.mailToolsEnabled({ hubRoot: tmp + '/mt-optout', agentSlug: 'hub' }) === false, 'hub-wide opt-out covers the hub agent');

// Seed: two pending mails (oldest last-written on purpose) + one room mail.
const inbox = path.join(hub, 'agents/alpha/inbox');
mf.writeMailFile(inbox, { timestampMs: Date.parse('2026-12-12T10:00:00Z'), from: 'hub', to: 'alpha', stamp: true, subject: 'Newer task', body: 'second' });
mf.writeMailFile(inbox, { timestampMs: Date.parse('2026-12-12T09:00:00Z'), from: 'hub', to: 'alpha', stamp: true, subject: 'Older task', body: 'first' });
mf.writeMailFile(inbox, { timestampMs: Date.parse('2026-12-12T08:00:00Z'), from: 'hub', to: 'room', roomId: '2026-12-08-room-x-abc123', roomKind: 'floor-speech', stamp: true, subject: 'Room speech', body: 'room' });

// inbox_read: OLDEST first, ONE per call; read is non-destructive.
const r1 = mt.inboxRead({ hubRoot: hub, agentSlug: 'alpha' });
assert(r1.count === 1 && r1.messages[0].subject === 'Older task', 'oldest message first, one per call');
assert(mf.parseMailFilename(r1.messages[0].id + '.md'), 'inbox id is a parseable v2 basename');
assert(fs.readdirSync(inbox).some((f) => f === r1.messages[0].id + '.md'), 'read alone archives nothing (Option A)');
const r2 = mt.inboxRead({ hubRoot: hub, agentSlug: 'alpha' });
assert(r2.messages[0].subject === 'Newer task' && r2.more === 0, 'second call walks to the next message');
const r3 = mt.inboxRead({ hubRoot: hub, agentSlug: 'alpha' });
assert(r3.count === 0 && r3.note === 'no pending mail', 'empty inbox: count 0 + no pending mail note');
assert(fs.readdirSync(inbox).some((f) => f.includes('--room--')), 'room mail left for the room protocol, never returned');

// mail_get: full body only for ids inbox_read returned this turn.
const long = 'z'.repeat(9000);
mf.writeMailFile(inbox, { timestampMs: Date.parse('2026-12-12T11:00:00Z'), from: 'hub', to: 'alpha', stamp: true, subject: 'Long', body: long });
const r4 = mt.inboxRead({ hubRoot: hub, agentSlug: 'alpha' });
assert(r4.messages[0].body.endsWith('…[truncated, use mail_get]'), 'truncation marker');
const g = mt.mailGet({ id: r4.messages[0].id, hubRoot: hub, agentSlug: 'alpha' });
assert(g.body === long && g.subject === 'Long', 'mail_get returns the full body');
let threw = '';
try { mt.mailGet({ id: '1797025622028--hub--alpha', hubRoot: hub, agentSlug: 'alpha' }); } catch (e) { threw = e.message; }
assert(threw === "'1797025622028--hub--alpha' was not returned by inbox_read this turn", 'mail_get scope error: ' + threw);

// send_message: real v2 send path; filename round-trips; contract errors.
const sent = mt.sendMessage({ to: 'hub', subject: 'Tool reply', body: 'Done.', hubRoot: hub, agentSlug: 'alpha' });
assert(sent.ok === true && mf.parseMailFilename(sent.id + '.md'), 'send_message id round-trips through parseMailFilename');
const outboxNames = fs.readdirSync(path.join(hub, 'outbox')).filter((f) => f === sent.id + '.md');
assert(outboxNames.length === 1, 'mail written into the single hub-wide outbox');
const written = mf.readMailFile(path.join(hub, 'outbox', sent.id + '.md'));
assert(written.subject === 'Tool reply' && written.body === 'Done.', 'subject + body round-trip');
fs.writeFileSync(path.join(hub, 'company', 'spec.png'), 'png');
const sent2 = mt.sendMessage({ to: 'hub', subject: 'Img', body: 'See.', attach: ['company/spec.png'], hubRoot: hub, agentSlug: 'alpha' });
const written2 = mf.readMailFile(path.join(hub, 'outbox', sent2.id + '.md'));
assert(/Attachments:\n- `company\/spec\.png` \(spec\.png\)/.test(written2.body), 'Attachments block rendered by the tool');
const errors = [];
const trySend = (opts) => { try { mt.sendMessage({ hubRoot: hub, agentSlug: 'alpha', ...opts }); } catch (e) { errors.push(e.message); } };
trySend({ to: 'prodcut', body: 'x' });
trySend({ to: 'hub' });
trySend({ to: 'hub', body: '   ' });
trySend({ to: 'hub', body: 'x', attach: ['../etc/passwd.png'] });
trySend({ to: 'hub', body: 'x', attach: ['company/missing.png'] });
trySend({ to: 'hub', body: 'x', attach: Array.from({ length: 9 }, (_, i) => 'company/f' + i + '.png') });
assert(errors[0] === "unknown recipient 'prodcut' — valid: hub, alpha, beta", 'unknown recipient error');
assert(errors[1] === "send_message requires 'body'", 'missing body error');
assert(errors[2] === "'body' is empty — nothing to send", 'empty body error');
assert(errors[3] === "attachment '../etc/passwd.png' is outside .bizagent/uploads/ and company/", 'traversal attach error');
assert(errors[4] === "attachment 'company/missing.png' does not exist", 'missing attach error');
assert(errors[5] === 'too many attachments (9) — max 8', 'attach cap error');

// Archive Option A ("handled" trigger): clean exit archives what was read.
const moved = mt.archiveHandledInboxMail({ hubRoot: hub, agentSlug: 'alpha' });
assert(moved === 3, 'all ids read this turn archived on clean exit: ' + moved);
assert(fs.readdirSync(inbox).filter((f) => f.endsWith('.md') && !f.includes('--room--')).length === 0, 'inbox empty after archive (room mail excluded by design)');
assert(fs.readdirSync(path.join(inbox, 'archive')).length === 3, 'archived mail in inbox/archive');
assert(mt.archiveHandledInboxMail({ hubRoot: hub, agentSlug: 'alpha' }) === 0, 'archive is idempotent');

// Crash semantics: ids recorded but no clean exit -> mail stays pending.
mt.resetTurnState();
mf.writeMailFile(inbox, { timestampMs: Date.parse('2026-12-12T12:00:00Z'), from: 'hub', to: 'alpha', stamp: true, subject: 'Survives', body: 'crash' });
mt.inboxRead({ hubRoot: hub, agentSlug: 'alpha' });
mt.resetTurnState(); // simulate death before the clean-exit hook
assert(fs.readdirSync(inbox).some((f) => f.endsWith('--hub--alpha.md')), 'crash leaves mail pending');

// Tool-layer gating through executeToolCall (hub-wide opt-out -> refused, not thrown).
process.env.BIZAGENT_HUB = tmp + '/mt-optout';
const { executeToolCall } = require(path.join(root, 'agent-runtime/src/tools'));
executeToolCall({ function: { name: 'inbox_read', arguments: '{}' } }).then((refused) => {
  assert(refused.success === false && /mail tools are disabled/.test(refused.error), 'executeToolCall refuses when opted out');
  console.log('  messaging tool contract: inbox_read/mail_get/send_message + Option A archive green');
});
NODE

echo "  ok: mail v2"
