#!/usr/bin/env bash
# test-short-term-memory.sh — two-tier memory, short-term tier
# (control-plane/lib/short-term-memory.js).
#
# Covers: settings (default-on, clamps, disable), the cursor-driven indexer
# over all three sources (agent→hub mail from inbox+archive with seen-name
# dedupe, journal appends via byte-offset cursor, session turns via
# turn-identity dedupe robust to wholesale re-renders), card shape (frontmatter
# + gist + Source pointer),
# the recency-ordered INDEX.md rebuild + max_cards cap, the nightly
# promote-and-wipe (retention window, promotions file, wipe, idempotence) and
# the static wiring (server.js boot, hub-memory.js read-path order,
# scripts/nightly.sh step, weekly.sh orphan-cleanup skip, machine-generated
# store note). No model calls anywhere — the whole suite is deterministic.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fail() { echo "  FAIL: $1"; exit 1; }

if ! command -v node >/dev/null 2>&1; then
  echo "  ok: short-term-memory (node not installed)"
  exit 0
fi

# --- static wiring block -----------------------------------------------------
grep -q "startShortTermMemory" "$ROOT/control-plane/server.js" \
  || fail "server.js does not wire startShortTermMemory"
grep -q "short_term_memory" "$ROOT/control-plane/lib/short-term-memory.js" \
  || fail "short-term-memory.js is not gated on settings.short_term_memory"
grep -q "knowledge-stack/short-term/INDEX.md" "$ROOT/control-plane/lib/hub-memory.js" \
  || fail "hub runtime prompt does not name the short-term index in the lookup order"
grep -q "session memory → short-term index" "$ROOT/control-plane/lib/hub-memory.js" \
  || fail "hub runtime prompt missing the session → short-term → long-term lookup order"
grep -q "only then query an agent" "$ROOT/control-plane/lib/hub-memory.js" \
  || fail "hub runtime prompt missing the query-an-agent fallback tier"
grep -q "short-term-promote.js" "$ROOT/scripts/nightly.sh" \
  || fail "scripts/nightly.sh does not run the promote-and-wipe"
grep -q "promoteAndWipeShortTerm" "$ROOT/scripts/short-term-promote.js" \
  || fail "scripts/short-term-promote.js does not call promoteAndWipeShortTerm"
grep -q "playbooks|short-term" "$ROOT/scripts/weekly.sh" \
  || fail "weekly.sh orphan cleanup does not skip the short-term store"
grep -q "never hand-written" "$ROOT/control-plane/lib/short-term-memory.js" \
  || fail "short-term store does not document the machine-generated-only rule"
if grep -inE "openai|anthropic|fetch\(|xmlhttp|model_call|llm" "$ROOT/control-plane/lib/short-term-memory.js" | grep -v "no model calls\|model calls"; then
  fail "short-term-memory.js must not make model calls"
fi

# --- unit block ---------------------------------------------------------------
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
node - "$TMP" "$ROOT" <<'NODE' || fail "short-term-memory unit block failed"
const path = require('path');
const fs = require('fs');
const assert = require('assert');
const TMP = process.argv[2];
const ROOT = process.argv[3];
const stm = require(path.join(ROOT, 'control-plane', 'lib', 'short-term-memory.js'));
const mf = require(path.join(ROOT, 'control-plane', 'lib', 'mail-format.js'));

function makeHub(name, settings = {}) {
  const hub = path.join(TMP, name);
  fs.mkdirSync(path.join(hub, 'inbox', 'archive'), { recursive: true });
  fs.mkdirSync(path.join(hub, 'journal'), { recursive: true });
  fs.mkdirSync(path.join(hub, '.bizagent'), { recursive: true });
  fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
    org: 'test-org',
    products: [{ slug: 'beakernet', name: 'Beakernet', projects: [{ name: 'beakernet', path: 'projects/beakernet' }] }],
    settings,
  }));
  return hub;
}

const cardsDir = (hub) => path.join(hub, 'knowledge-stack', 'short-term', 'cards');
const indexFile = (hub) => path.join(hub, 'knowledge-stack', 'short-term', 'INDEX.md');
const listCards = (hub) => fs.existsSync(cardsDir(hub)) ? fs.readdirSync(cardsDir(hub)).filter((f) => f.endsWith('.md')) : [];

function writeV2Mail(hub, from, to, subject, body, timestampMs) {
  const name = mf.buildMailFilename({ timestampMs, from, to, stamp: true });
  fs.writeFileSync(path.join(hub, 'inbox', name), mf.buildMailBody(subject, body));
  return name;
}

// --- settings -----------------------------------------------------------------
{
  const hub = makeHub('settings-hub');
  const s = stm.shortTermSettings(hub);
  assert.strictEqual(s.enabled, true, 'short-term memory must be enabled by default');
  assert.strictEqual(s.interval_seconds, 60, 'default interval must be 60s');
  assert.strictEqual(s.max_cards, 400, 'default max_cards must be 400');
  assert.strictEqual(s.retention_days, 7, 'default retention must be 7 days');
  const hub2 = makeHub('settings-hub2', { short_term_memory: { enabled: false, interval_seconds: 5, max_cards: 10, retention_days: 400 } });
  const s2 = stm.shortTermSettings(hub2);
  assert.strictEqual(s2.enabled, false, 'enabled:false must disable');
  assert.strictEqual(s2.interval_seconds, 10, 'interval clamps to the minimum');
  assert.strictEqual(s2.max_cards, 10, 'max_cards passes through above the floor');  assert.strictEqual(s2.retention_days, 365, 'retention clamps to the maximum');
}

// --- mail source + cursor -------------------------------------------------------
{
  const hub = makeHub('mail-hub');
  const t0 = Date.parse('2026-12-13T10:00:00Z');
  writeV2Mail(hub, 'beakernet', 'hub', 'beakernet: shipped ternary fix', 'Summary of the turn work.\n\nSecond line.', t0);
  writeV2Mail(hub, 'hub', 'beakernet', 'dispatch: do work', 'Task body.', t0 + 1000); // hub→agent: not a summary
  writeV2Mail(hub, 'operator', 'hub', 'operator question', 'Status?', t0 + 2000); // operator: not an agent summary

  let r = stm.indexShortTerm(hub, { nowMs: t0 + 5000 });
  assert.strictEqual(r.mail, 1, `exactly one agent→hub mail card expected, got ${r.mail}`);
  let cards = listCards(hub);
  assert.strictEqual(cards.length, 1, 'one card file expected');
  const cardBody = fs.readFileSync(path.join(cardsDir(hub), cards[0]), 'utf8');
  assert.match(cardBody, /^---\nkind: short-term-card\ntimestamp: /m, 'card frontmatter missing');
  assert.match(cardBody, /^source: mail/m, 'card source missing');
  assert.match(cardBody, /^agent: beakernet/m, 'card agent missing');
  assert.match(cardBody, /beakernet: shipped ternary fix/, 'card gist missing the mail subject');
  assert.match(cardBody, /^Source: inbox\//m, 'card Source pointer missing');
  assert.match(fs.readFileSync(indexFile(hub), 'utf8'), /beakernet: shipped ternary fix/, 'INDEX.md missing the card');

  // Cursor: re-run with no new mail → no new cards, no duplicates.
  r = stm.indexShortTerm(hub, { nowMs: t0 + 6000 });
  assert.strictEqual(r.mail, 0, 'cursor must not re-index processed mail');
  assert.strictEqual(listCards(hub).length, 1, 'duplicate card written');

  // Inbox → archive move: same filename must not re-card (seen-name dedupe).
  for (const f of fs.readdirSync(path.join(hub, 'inbox')).filter((f) => f.endsWith('.md'))) {
    fs.renameSync(path.join(hub, 'inbox', f), path.join(hub, 'inbox', 'archive', f));
  }
  r = stm.indexShortTerm(hub, { nowMs: t0 + 7000 });
  assert.strictEqual(r.mail, 0, 'archived copy of processed mail must not re-card');
  assert.strictEqual(listCards(hub).length, 1, 'duplicate card after archive move');

  // New mail arrives → exactly one new card.
  writeV2Mail(hub, 'beakernet', 'hub', 'beakernet: second summary', 'More work done.', t0 + 60 * 1000);
  r = stm.indexShortTerm(hub, { nowMs: t0 + 65 * 1000 });
  assert.strictEqual(r.mail, 1, 'new mail must produce exactly one card');
  assert.strictEqual(listCards(hub).length, 2, 'two cards expected total');
}

// --- journal source + append cursor ----------------------------------------------
{
  const hub = makeHub('journal-hub');
  const t0 = Date.parse('2026-12-13T11:00:00Z');
  const jfile = path.join(hub, 'journal', '2026-12-13.md');
  fs.writeFileSync(jfile, '# 2026-12-13\n\n- **First fix shipped:** details here\n- **Second fix shipped:** more details\n');

  let r = stm.indexShortTerm(hub, { nowMs: t0 });
  assert.strictEqual(r.journal, 2, `two journal bullets expected, got ${r.journal}`);
  const idx = fs.readFileSync(indexFile(hub), 'utf8');
  assert.match(idx, /First fix shipped/, 'INDEX missing journal card 1');
  assert.match(idx, /Second fix shipped/, 'INDEX missing journal card 2');
  const hubCard = listCards(hub).map((f) => fs.readFileSync(path.join(cardsDir(hub), f), 'utf8')).find((b) => /First fix/.test(b));
  assert.match(hubCard, /^agent: hub/m, 'hub journal card must carry agent: hub');
  assert.match(hubCard, /^Source: journal\//m, 'journal card Source pointer missing');

  // Append → only the new bullet is indexed (byte-offset cursor, no re-scan).
  fs.appendFileSync(jfile, '- **Third fix shipped:** appended later\n');
  r = stm.indexShortTerm(hub, { nowMs: t0 + 1000 });
  assert.strictEqual(r.journal, 1, 'append must index only the new bullet');
  assert.strictEqual(listCards(hub).length, 3, 'three cards expected after append');

  // No change → nothing new.
  r = stm.indexShortTerm(hub, { nowMs: t0 + 2000 });
  assert.strictEqual(r.journal, 0, 'unchanged journal must not re-index');

  // Compaction-style rewrite (shrink) → skipped, never re-indexed.
  fs.writeFileSync(jfile, '# 2026-12-13\n\n- compacted\n');
  r = stm.indexShortTerm(hub, { nowMs: t0 + 3000 });
  assert.strictEqual(r.journal, 0, 'rewritten (shrunken) journal must be skipped');
  assert.strictEqual(listCards(hub).length, 3, 'rewrite must not add cards');

  // Project journal (registry project path) → agent = project dir name.
  const projJournal = path.join(hub, 'projects', 'beakernet', '.agent', 'journal');
  fs.mkdirSync(projJournal, { recursive: true });
  fs.writeFileSync(path.join(projJournal, '2026-12-13.md'), '- **beakernet did a thing**\n');
  r = stm.indexShortTerm(hub, { nowMs: t0 + 4000 });
  assert.strictEqual(r.journal, 1, 'project journal bullet expected');
  const projCard = listCards(hub).map((f) => fs.readFileSync(path.join(cardsDir(hub), f), 'utf8')).find((b) => /beakernet did a thing/.test(b));
  assert.match(projCard, /^agent: beakernet/m, 'project journal card must carry the project slug');

  // Event time: a journal card carries the file's date, not discovery time —
  // a baseline backfill of historical journals must age out (not promote).
  const oldJ = path.join(hub, 'journal', '2026-11-01.md');
  fs.writeFileSync(oldJ, '- **old backfill bullet from november**\n');
  stm.indexShortTerm(hub, { nowMs: t0 + 5000 });
  const oldCard = listCards(hub).map((f) => fs.readFileSync(path.join(cardsDir(hub), f), 'utf8')).find((b) => /old backfill bullet/.test(b));
  assert.ok(oldCard, 'old journal bullet must still be indexed into a card');
  assert.match(oldCard, /^timestamp: 2026-11-01T12:00:00/m, 'journal card timestamp must be the file date (event time), not discovery time');
}

// --- session source + rewrite skip -------------------------------------------------
{
  const hub = makeHub('session-hub');
  const t0 = Date.parse('2026-12-13T12:00:00Z');
  const sessDir = path.join(hub, '.bizagent', 'sessions');
  fs.mkdirSync(sessDir, { recursive: true });
  const sess = path.join(sessDir, 'conv-1.md');
  fs.writeFileSync(sess, [
    '# Hub Session Memory',
    '## Rolling Summary',
    '- You: older summarized stuff',
    '## Recent Turns',
    '### You - 2026-12-13T11:55:00Z',
    '',
    '```text',
    'Ship the memory tier next week.',
    '```',
    '### Hub - 2026-12-13T11:56:00Z',
    '',
    '```text',
    'On it.',
    '```',
  ].join('\n'));
  let r = stm.indexShortTerm(hub, { nowMs: t0 });
  assert.strictEqual(r.session, 1, `one operator turn expected, got ${r.session}`);
  const card = listCards(hub).map((f) => fs.readFileSync(path.join(cardsDir(hub), f), 'utf8')).find((b) => /Ship the memory tier/.test(b));
  assert.ok(card, 'operator decision card missing');
  assert.match(card, /^agent: operator/m, 'session card must carry agent: operator');
  assert.ok(!/On it/.test(fs.readFileSync(indexFile(hub), 'utf8')), 'hub turns must not be indexed from session memory');

  // Append → only the new operator turn (role label = profile display name,
  // not literally "You" — any non-Hub role is the operator).
  fs.appendFileSync(sess, '\n### Tony - 2026-12-13T12:01:00Z\n\n```text\nApprove the promote-and-wipe design.\n```\n');
  r = stm.indexShortTerm(hub, { nowMs: t0 + 2000 });
  assert.strictEqual(r.session, 1, 'append must index only the new operator turn');

  // Compaction rewrite (wholesale, head hash changes) → skipped.
  fs.writeFileSync(sess, '# Hub Session Memory\n\n## Rolling Summary\n- You: compacted summary of everything\n\n## Recent Turns\n_No recent turns yet._\n');
  r = stm.indexShortTerm(hub, { nowMs: t0 + 3000 });
  assert.strictEqual(r.session, 0, 'compacted (rewritten) session must be skipped');
}

// --- session sliding-window rewrite regression (2026-12-15 empty-tier bug) ---------
// compactHubSession re-renders the WHOLE session file on every turn and the
// sliding 12-turn window changes the Rolling Summary length each time, so the
// old byte-offset/boundary-hash cursor misread every normal turn rewrite as a
// compaction and skipped it — session cards were never produced after the
// baseline and the short-term tier stayed empty. Turn-identity dedupe must
// index each new operator turn exactly once across re-renders.
{
  const hub = makeHub('session-rewrite-hub');
  const hm = require(path.join(ROOT, 'control-plane', 'lib', 'hub-memory.js'));
  const t0 = Date.parse('2026-12-13T16:00:00Z');
  const mkTurn = (role, i) => ({ role, content: `turn ${i} filler `.padEnd(160, 'x') + ` [rewrite-marker-${i}]`, created_at: new Date(t0 + i * 60000).toISOString() });
  const conv = { id: 'rewrite-conv', name: 'Rewrite', created_at: new Date(t0).toISOString(), updated_at: new Date(t0).toISOString(), products: [], messages: [] };
  for (let i = 0; i < 14; i++) conv.messages.push(mkTurn(i % 2 ? 'hub' : 'user', i));
  hm.compactHubSession(hub, conv);
  let r = stm.indexShortTerm(hub, { nowMs: t0 + 1000 });
  assert.ok(r.session >= 5, `baseline session cards expected from the rendered window, got ${r.session}`);
  // One new operator turn → wholesale re-render → exactly one new card.
  conv.messages.push(mkTurn('user', 14));
  conv.updated_at = new Date(t0 + 15 * 60000).toISOString();
  hm.compactHubSession(hub, conv);
  r = stm.indexShortTerm(hub, { nowMs: t0 + 16000 });
  assert.strictEqual(r.session, 1, `rewritten session must index exactly the new operator turn, got ${r.session}`);
  // Hub turn + operator turn → only the operator turn cards.
  conv.messages.push(mkTurn('hub', 15));
  conv.messages.push(mkTurn('user', 16));
  conv.updated_at = new Date(t0 + 17 * 60000).toISOString();
  hm.compactHubSession(hub, conv);
  r = stm.indexShortTerm(hub, { nowMs: t0 + 18000 });
  assert.strictEqual(r.session, 1, 'hub turns must not card; the new operator turn must card');
  // No change → no duplicates.
  r = stm.indexShortTerm(hub, { nowMs: t0 + 19000 });
  assert.strictEqual(r.session, 0, 're-index must not duplicate session cards');
  // Event time: the card carries the turn's own timestamp, not discovery time.
  const card = listCards(hub).map((f) => fs.readFileSync(path.join(cardsDir(hub), f), 'utf8')).find((b) => /rewrite-marker-16/.test(b));
  assert.ok(card, 'latest operator turn card missing');
  assert.match(card, /^timestamp: 2026-12-13T16:16:00/m, 'session card timestamp must be the turn time, not discovery time');
}

// --- INDEX ordering + max_cards cap --------------------------------------------------
{
  const hub = makeHub('cap-hub', { short_term_memory: { max_cards: 3 } });
  const t0 = Date.parse('2026-12-13T13:00:00Z');
  for (let i = 0; i < 5; i++) {
    writeV2Mail(hub, 'beakernet', 'hub', `summary number ${i}`, 'body', t0 + i * 1000);
  }
  stm.indexShortTerm(hub, { nowMs: t0 + 10 * 1000 });
  const kept = listCards(hub);
  assert.strictEqual(kept.length, 3, `cap must keep exactly 3 cards, kept ${kept.length}`);
  const idx = fs.readFileSync(indexFile(hub), 'utf8');
  const lines = idx.split('\n').filter((l) => l.startsWith('- 20'));
  assert.strictEqual(lines.length, 3, 'INDEX must list exactly the kept cards');
  assert.ok(lines[0].includes('summary number 4'), 'INDEX must be recency-first (newest at top)');
  assert.ok(lines[2].includes('summary number 2'), 'INDEX recency order broken');
  assert.ok(!idx.includes('summary number 0'), 'capped-out cards must leave the index');
}

// --- nightly promote-and-wipe ---------------------------------------------------------
{
  const hub = makeHub('wipe-hub', { short_term_memory: { retention_days: 7 } });
  const now = Date.parse('2026-12-13T14:00:00Z');
  const dir = cardsDir(hub);
  fs.mkdirSync(dir, { recursive: true });
  const mk = (stamp, ts, gist, src) => {
    const name = `${stamp}-mail-beakernet-ab12.md`;
    fs.writeFileSync(path.join(dir, name), [
      '---', 'kind: short-term-card', `timestamp: ${new Date(ts).toISOString()}`, 'source: mail', 'agent: beakernet', '---', '', gist, '', `Source: ${src}`, '',
    ].join('\n'));
    return name;
  };
  const recent = mk('2026-12-12T120000Z', Date.parse('2026-12-12T12:00:00Z'), 'recent decision kept', 'journal/2026-12-12.md');
  const old = mk('2026-11-20T120000Z', Date.parse('2026-11-20T12:00:00Z'), 'ancient event expired', 'journal/2026-11-20.md');

  let r = stm.promoteAndWipeShortTerm(hub, { nowMs: now });
  assert.strictEqual(r.promoted, 1, `recent card must be promoted, got ${r.promoted}`);
  assert.strictEqual(r.dropped, 1, `expired card must be dropped, got ${r.dropped}`);
  assert.strictEqual(listCards(hub).length, 0, 'wipe must empty the cards dir');
  assert.match(fs.readFileSync(indexFile(hub), 'utf8'), /promote-and-wipe cleared the store/, 'INDEX must reset after the wipe');
  const promoFile = path.join(hub, 'knowledge-stack', 'promotions', '2026-12.md');
  const promo = fs.readFileSync(promoFile, 'utf8');
  assert.match(promo, /recent decision kept/, 'promotions file missing the promoted gist');
  assert.match(promo, /source: journal\/2026-12-12\.md/, 'promoted bullet must keep the original source pointer');
  assert.ok(!promo.includes('ancient event expired'), 'expired card must not be promoted');

  // Idempotent: second run over the empty store is a no-op.
  r = stm.promoteAndWipeShortTerm(hub, { nowMs: now + 1000 });
  assert.strictEqual(r.promoted, 0, 'second run must promote nothing');
  assert.strictEqual(r.dropped, 0, 'second run must drop nothing');
  const promo2 = fs.readFileSync(promoFile, 'utf8');
  assert.strictEqual((promo2.match(/## /g) || []).length, 1, 'second run must not append another promotions block');

  // Baseline: empty store, no promotions dir → clean no-op.
  const hub2 = makeHub('wipe-hub-empty');
  r = stm.promoteAndWipeShortTerm(hub2, { nowMs: now });
  assert.deepStrictEqual(r, { promoted: 0, dropped: 0 }, 'empty-store baseline must be a clean no-op');

  // Disabled → skipped.
  const hub3 = makeHub('wipe-hub-off', { short_term_memory: { enabled: false } });
  assert.deepStrictEqual(stm.promoteAndWipeShortTerm(hub3, { nowMs: now }), { skipped: 'disabled' }, 'disabled settings must skip the wipe');
  assert.deepStrictEqual(stm.indexShortTerm(hub3, { nowMs: now }), { skipped: 'disabled' }, 'disabled settings must skip indexing');
}

// --- CLI entry (scripts/short-term-promote.js) -----------------------------------------
{
  const hub = makeHub('cli-hub');
  const t0 = Date.parse('2026-12-13T15:00:00Z');
  writeV2Mail(hub, 'beakernet', 'hub', 'cli smoke summary', 'body', t0);
  stm.indexShortTerm(hub, { nowMs: t0 + 1000 });
  const { execFileSync } = require('child_process');
  const out = execFileSync('node', [path.join(ROOT, 'scripts', 'short-term-promote.js'), '--hub', hub], { encoding: 'utf8' });
  assert.match(out, /promoted 1 card/, `CLI output unexpected: ${out}`);
  assert.strictEqual(listCards(hub).length, 0, 'CLI run must wipe the store');
}

console.log('short-term-memory unit block: all assertions passed');
NODE

echo "ok: test-short-term-memory"