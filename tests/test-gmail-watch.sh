#!/usr/bin/env bash
# test-gmail-watch.sh — optional Gmail mailbox monitor (control-plane/lib/gmail-watch.js).
#
# Covers: triage rules (ordering, from/from_domain/subject matching, default
# notify, archive, route:<slug>, malformed file, unknown action), poll-interval
# resolution (default 60 min, env > settings > rules-file precedence, clamping),
# UIDVALIDITY-aware seen-state, notify-mail rendering (subject format,
# sanitization, preview cap, attachment note), and the pollOnce pipeline driven
# by a fake IMAP client (notify/archive/route actions, \Seen store as the only
# mailbox write, watermark contiguity on failure, already-seen skip, uidvalidity
# reset). The module lazy-requires imapflow, so everything here runs without the
# dependency installed; a static block asserts the read-only guardrail (no
# send/move/expunge path, EXAMINE-mode scan, single \Seen store) and the
# server.js boot wiring behind settings.gmail_watch.enabled.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fail() { echo "  FAIL: $1"; exit 1; }

if ! command -v node >/dev/null 2>&1; then
  echo "  ok: gmail-watch (node not installed)"
  exit 0
fi

# --- static guardrail + wiring block ---------------------------------------
grep -q "messageFlagsAdd" "$ROOT/control-plane/lib/gmail-watch.js" \
  || fail "gmail-watch.js missing the \\Seen flag store"
if grep -inE "smtp|nodemailer|sendMail|mailSend|messageMove|messageCopy|messageDelete|expunge" "$ROOT/control-plane/lib/gmail-watch.js" | grep -v "no message move\|no expunge\|no SMTP\|moved, copied, or expunged\|send/delete/move"; then
  fail "gmail-watch.js contains a forbidden mailbox-mutation or send path"
fi
grep -q "readOnly: true" "$ROOT/control-plane/lib/gmail-watch.js" \
  || fail "gmail-watch.js scan is not EXAMINE (read-only) mode"
grep -q "DEFAULT_POLL_MINUTES = 60" "$ROOT/control-plane/lib/gmail-watch.js" \
  || fail "gmail-watch.js default poll interval is not 60 minutes"
grep -q "gmail-triage.json" "$ROOT/control-plane/lib/gmail-watch.js" \
  || fail "gmail-watch.js does not read the triage rules file"
grep -q "startGmailWatch" "$ROOT/control-plane/server.js" \
  || fail "server.js does not wire startGmailWatch"
grep -q "settings.gmail_watch.enabled" "$ROOT/control-plane/lib/gmail-watch.js" \
  || fail "gmail-watch.js is not gated on settings.gmail_watch.enabled"
grep -q "SENDER_SLUG = 'office-manager'" "$ROOT/control-plane/lib/gmail-watch.js" \
  || fail "gmail-watch.js notify sender is not office-manager (gmail slug retired 2026-12-13)"
if grep -q "SENDER_SLUG = 'gmail'" "$ROOT/control-plane/lib/gmail-watch.js"; then
  fail "gmail-watch.js still sends as the retired gmail slug"
fi
grep -q "require('imapflow')" "$ROOT/control-plane/lib/gmail-watch.js" \
  || fail "imapflow is not lazy-required (module must load without the dependency)"

# --- unit + fake-client pipeline block --------------------------------------
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
node - "$TMP" "$ROOT" <<'NODE' || fail "gmail-watch unit/pipeline block failed"
const path = require('path');
const fs = require('fs');
const assert = require('assert');
const TMP = process.argv[2];
const ROOT = process.argv[3];
const gw = require(path.join(ROOT, 'control-plane', 'lib', 'gmail-watch.js'));

(async () => {
// The live environment may already carry GMAIL_* credentials (loaded from
// .bizagent/env) — tests must start from a clean slate and only set their own.
for (const k of ['GMAIL_ADDRESS', 'GMAIL_APP_PASSWORD', 'GMAIL_WATCH_ADDRESS', 'GMAIL_WATCH_APP_PASSWORD', 'GMAIL_WATCH_POLL_MINUTES']) delete process.env[k];

function makeHub(name, settings = {}) {
  const hub = path.join(TMP, name);
  fs.mkdirSync(path.join(hub, 'company'), { recursive: true });
  fs.mkdirSync(path.join(hub, '.bizagent'), { recursive: true });
  fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({ settings, products: [] }));
  return hub;
}
function msg(over = {}) {
  return {
    uid: over.uid || 1,
    flags: over.flags || new Set(),
    size: over.size != null ? over.size : 1200,
    envelope: {
      from: [{ address: over.from || 'someone@example.com', name: over.name || 'Someone' }],
      to: [{ address: 'me@gmail.com' }],
      subject: over.subject != null ? over.subject : 'Hello',
      date: over.date || '2026-12-12T10:00:00Z',
    },
    source: over.source != null ? over.source : Buffer.from('From: x\r\n\r\nHello there, this is the body.'),
    bodyStructure: over.bodyStructure || { type: 'text/plain', disposition: '' },
  };
}
const events = [];
const log = (hub, e) => events.push(e);
const sent = [];
const fakeWrite = (hub, opts) => { sent.push(opts); return { file: 'fake' }; };

// --- triage rules ---
let hub = makeHub('triage');
fs.writeFileSync(path.join(hub, 'company', 'gmail-triage.json'), JSON.stringify({
  rules: [
    { from: 'newsletter@big.example', action: 'archive' },
    { from_domain: 'customer.example', action: 'route:marketing' },
    { subject: '^\\[digest\\]', action: 'archive' },
    { action: 'notify' },
  ],
}));
const rules = gw.loadTriageRules(hub).rules;
assert.strictEqual(rules.length, 4);
assert.deepStrictEqual(gw.triageMessage(rules, msg({ from: 'newsLETTER@big.example' })), { action: 'archive', rule: rules[0] });
assert.deepStrictEqual(gw.triageMessage(rules, msg({ from: 'alice@customer.example' })), { action: 'route:marketing', rule: rules[1] });
assert.deepStrictEqual(gw.triageMessage(rules, msg({ from: 'x@other.example', subject: '[digest] weekly' })), { action: 'archive', rule: rules[2] });
assert.deepStrictEqual(gw.triageMessage(rules, msg({ from: 'stranger@nowhere.example', subject: 'help please' })), { action: 'notify', rule: rules[3] }, 'catch-all notify rule');
assert.deepStrictEqual(gw.triageMessage([], msg({})).action, 'notify', 'unmatched mail always notifies');

// malformed rules file → no rules, everything notifies
fs.writeFileSync(path.join(hub, 'company', 'gmail-triage.json'), '{not json');
assert.deepStrictEqual(gw.triageMessage(gw.loadTriageRules(hub).rules, msg({})).action, 'notify');
// unknown action → notify semantics
assert.strictEqual(gw.triageMessage([{ action: 'explode' }], msg({})).action, 'explode');
// invalid subject regex in a rule → rule skipped, not a crash
assert.strictEqual(gw.triageMessage([{ subject: '([', action: 'archive' }], msg({ subject: 'x' })).action, 'notify');

// --- poll interval resolution ---
delete process.env.GMAIL_WATCH_POLL_MINUTES;
hub = makeHub('interval');
assert.strictEqual(gw.resolvePollMs(hub), 60 * 60 * 1000, 'default is 1 hour');
fs.writeFileSync(path.join(hub, 'company', 'gmail-triage.json'), JSON.stringify({ poll_minutes: 30 }));
assert.strictEqual(gw.resolvePollMs(hub), 30 * 60 * 1000, 'rules-file override');
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({ settings: { gmail_watch: { enabled: true, poll_minutes: 15 } }, products: [] }));
assert.strictEqual(gw.resolvePollMs(hub), 15 * 60 * 1000, 'settings override rules file');
process.env.GMAIL_WATCH_POLL_MINUTES = '120';
assert.strictEqual(gw.resolvePollMs(hub), 120 * 60 * 1000, 'env wins');
process.env.GMAIL_WATCH_POLL_MINUTES = '0';
assert.strictEqual(gw.resolvePollMs(hub), 1 * 60 * 1000, 'clamped to min 1 minute');
process.env.GMAIL_WATCH_POLL_MINUTES = '99999';
assert.strictEqual(gw.resolvePollMs(hub), 1440 * 60 * 1000, 'clamped to max 24h');
process.env.GMAIL_WATCH_POLL_MINUTES = 'garbage';
assert.strictEqual(gw.resolvePollMs(hub), 15 * 60 * 1000, 'garbage env falls through to settings');
delete process.env.GMAIL_WATCH_POLL_MINUTES;

// --- seen-state (UIDVALIDITY-aware) ---
hub = makeHub('state');
gw.saveState(hub, { uidValidity: '99', lastUid: 42 });
assert.deepStrictEqual(gw.loadState(hub), { uidValidity: '99', lastUid: 42 });
assert.deepStrictEqual(gw.loadState(makeHub('state-empty')), { uidValidity: '', lastUid: 0 });

// --- notify rendering ---
const rendered = gw.renderNotifyMail(msg({
  from: 'alice@customer.example', name: 'Alice', subject: 'Question\r\nwith newline\u0007',
  source: Buffer.from('Content-Type: text/plain\r\n\r\n<p>Can you help?</p>\r\n'),
  bodyStructure: { type: 'multipart/mixed', childNodes: [{ type: 'text/plain' }, { type: 'application/pdf', disposition: 'attachment', filename: 'a.pdf' }] },
}));
assert.ok(rendered.subject.startsWith('[gmail] alice@customer.example: Question with newline'), rendered.subject);
assert.ok(rendered.body.includes('From: Alice <alice@customer.example>'));
assert.ok(rendered.body.includes('Attachments: 1 (not downloaded in v1)'));
assert.ok(rendered.body.includes('Can you help?'), 'HTML stripped from preview');
assert.ok(!rendered.body.includes('<p>'), 'no raw HTML tags');
// preview cap
const big = gw.renderNotifyMail(msg({ source: Buffer.from(`Content-Type: text/plain\r\n\r\n${'x'.repeat(9000)}`) }));
assert.ok(big.body.length < 9000 && big.body.includes('…[truncated]'), 'preview capped');
// base64 + multipart degrade honestly
assert.ok(gw.extractTextPreview(Buffer.from('Content-Transfer-Encoding: base64\r\n\r\naGVsbG8=')).includes('base64'));
assert.ok(gw.extractTextPreview(Buffer.from('Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\n')).includes('multipart'));

// --- pollOnce pipeline with a fake IMAP client ---
function fakeClient(mailbox, messages) {
  const store = { seenFlags: [], reopened: [] };
  return {
    store,
    async mailboxOpen(box, opts = {}) {
      store.reopened.push(Boolean(opts.readOnly));
      return { uidValidity: mailbox.uidValidity };
    },
    async *fetch(range, query) {
      assert.strictEqual(typeof range.uid, 'string', 'uid range passed');
      for (const m of messages) yield m;
    },
    async messageFlagsAdd(uids, flags, opts) {
      assert.deepStrictEqual(flags, ['\\Seen'], 'the ONLY mailbox write is \\Seen');
      assert.strictEqual(opts.uid, true);
      store.seenFlags.push(...uids);
    },
    async logout() {},
    async close() {},
  };
}

// notify: unseen message above watermark → mail to hub, seen flagged, state advanced
hub = makeHub('poll1', { mail_v2: true, gmail_watch: { enabled: true } });
gw.saveState(hub, { uidValidity: '7', lastUid: 7 });
const client1 = fakeClient({ uidValidity: 7 }, [
  msg({ uid: 8, from: 'alice@customer.example', subject: 'Help' }),
  msg({ uid: 11, flags: new Set(['\\Seen']), subject: 'already read' }),
  msg({ uid: 12, from: 'bob@nowhere.example', subject: 'New' }),
]);
sent.length = 0; events.length = 0;
let res = await gw.pollOnce(hub, client1, { logEvent: log, writeOutboxMessage: fakeWrite, recipientSlugs: () => new Set(['hub']) });
assert.deepStrictEqual(client1.store.seenFlags, [8, 12], 'unseen messages flagged \\Seen; already-seen skipped');
assert.strictEqual(sent.length, 2);
assert.strictEqual(sent[0].from, 'office-manager');
assert.strictEqual(sent[0].to, 'hub');
assert.ok(sent[0].subject.startsWith('[gmail] alice@customer.example: Help'));
assert.strictEqual(res.notified, 2);
assert.strictEqual(res.markedSeen, 2);
assert.strictEqual(res.lastUid, 12);
assert.deepStrictEqual(gw.loadState(hub), { uidValidity: '7', lastUid: 12 });
assert.ok(client1.store.reopened[0] === true, 'scan opens EXAMINE (read-only)');
assert.ok(client1.store.reopened[1] === false, 'read-write reopen only for the \\Seen store');

// archive action: no mail, seen flagged, logged
hub = makeHub('poll2', { mail_v2: true });
fs.writeFileSync(path.join(hub, 'company', 'gmail-triage.json'), JSON.stringify({ rules: [{ from_domain: 'big.example', action: 'archive' }] }));
gw.saveState(hub, { uidValidity: '7', lastUid: 0 });
sent.length = 0; events.length = 0;
res = await gw.pollOnce(hub, fakeClient({ uidValidity: 7 }, [msg({ uid: 3, from: 'news@big.example' })]), { logEvent: log, writeOutboxMessage: fakeWrite, recipientSlugs: () => new Set(['hub']) });
assert.strictEqual(sent.length, 0, 'archive sends no notify mail');
assert.strictEqual(res.archived, 1);
assert.strictEqual(res.markedSeen, 1);
assert.ok(events.some((e) => e.event === 'gmail_watch_archived'));

// route:<slug> known → mail to slug; unknown slug → falls back to hub
hub = makeHub('poll3', { mail_v2: true });
fs.writeFileSync(path.join(hub, 'company', 'gmail-triage.json'), JSON.stringify({ rules: [
  { from_domain: 'customer.example', action: 'route:marketing' },
  { from_domain: 'ghost.example', action: 'route:ghost' },
] }));
gw.saveState(hub, { uidValidity: '7', lastUid: 0 });
sent.length = 0;
res = await gw.pollOnce(hub, fakeClient({ uidValidity: 7 }, [
  msg({ uid: 2, from: 'a@customer.example' }),
  msg({ uid: 3, from: 'b@ghost.example' }),
]), { logEvent: log, writeOutboxMessage: fakeWrite, recipientSlugs: () => new Set(['hub', 'marketing']) });
assert.strictEqual(sent[0].to, 'marketing');
assert.strictEqual(sent[1].to, 'hub', 'unknown route slug falls back to hub');
assert.ok(events.some((e) => e.event === 'gmail_watch_route_unknown_slug' && e.slug === 'ghost'));

// notify write failure → not marked seen, watermark stays contiguous, retry next cycle
hub = makeHub('poll4', { mail_v2: true });
gw.saveState(hub, { uidValidity: '7', lastUid: 0 });
const failingWrite = () => { throw new Error('outbox unavailable'); };
events.length = 0;
res = await gw.pollOnce(hub, fakeClient({ uidValidity: 7 }, [
  msg({ uid: 5, subject: 'first' }),
  msg({ uid: 6, subject: 'second' }),
]), { logEvent: log, writeOutboxMessage: failingWrite, recipientSlugs: () => new Set(['hub']) });
assert.strictEqual(res.failed, 1);
assert.strictEqual(res.markedSeen, 0, 'failed message not flagged seen');
assert.strictEqual(res.lastUid, 0, 'watermark not advanced past the failure');
assert.ok(events.some((e) => e.event === 'gmail_watch_notify_failed'));

// UIDVALIDITY change → watermark reset, but already-seen mail never re-notifies
hub = makeHub('poll5', { mail_v2: true });
gw.saveState(hub, { uidValidity: '7', lastUid: 50 });
sent.length = 0;
res = await gw.pollOnce(hub, fakeClient({ uidValidity: 9 }, [
  msg({ uid: 4, flags: new Set(['\\Seen']) }),
  msg({ uid: 5, subject: 'fresh mailbox' }),
]), { logEvent: log, writeOutboxMessage: fakeWrite, recipientSlugs: () => new Set(['hub']) });
assert.strictEqual(res.freshMailbox, true);
assert.strictEqual(sent.length, 1, 'only the unseen message notifies after uidvalidity reset');
assert.deepStrictEqual(gw.loadState(hub), { uidValidity: '9', lastUid: 5 });

// module loads without imapflow installed; pollMailbox skips cleanly
hub = makeHub('poll6', { gmail_watch: { enabled: true } });
events.length = 0;
res = await gw.pollMailbox(hub, { logEvent: log });
assert.strictEqual(res.skipped, 'not_configured', 'missing creds skip before any connection');
assert.ok(events.some((e) => e.event === 'gmail_watch_not_configured'));
// with creds present but imapflow missing → dependency skip (never a crash);
// only asserted when imapflow is genuinely not resolvable from the repo tree.
let imapflowInstalled = true;
try { require.resolve('imapflow', { paths: [ROOT] }); } catch (_err) { imapflowInstalled = false; }
if (!imapflowInstalled) {
  process.env.GMAIL_WATCH_ADDRESS = 'watch@example.com';
  process.env.GMAIL_WATCH_APP_PASSWORD = 'notarealpassword';
  events.length = 0;
  res = await gw.pollMailbox(hub, { logEvent: log });
  assert.strictEqual(res.skipped, 'dependency_missing');
  assert.ok(events.some((e) => e.event === 'gmail_watch_dependency_missing'));
  delete process.env.GMAIL_WATCH_ADDRESS; delete process.env.GMAIL_WATCH_APP_PASSWORD;
}
// disabled → no-op
hub = makeHub('poll7', { gmail_watch: { enabled: false } });
assert.deepStrictEqual(await gw.pollMailbox(hub, { logEvent: log }), { skipped: 'disabled' });
assert.strictEqual(gw.startGmailWatch(hub, log), null, 'disabled watcher never starts a loop');

// credentials helper: env names (watch aliases win over legacy names)
process.env.GMAIL_ADDRESS = 'legacy@example.com';
process.env.GMAIL_APP_PASSWORD = 'legacypass';
assert.deepStrictEqual(gw.credentials(), { address: 'legacy@example.com', password: 'legacypass' });
process.env.GMAIL_WATCH_ADDRESS = 'watch@example.com';
assert.strictEqual(gw.credentials().address, 'watch@example.com');
delete process.env.GMAIL_ADDRESS; delete process.env.GMAIL_APP_PASSWORD; delete process.env.GMAIL_WATCH_ADDRESS;
assert.strictEqual(gw.credentials(), null, 'no creds → not configured');

console.log('gmail-watch unit/pipeline block: all assertions passed');
})().catch((err) => { console.error(err); process.exit(1); });
NODE

echo "  ok: gmail-watch"
