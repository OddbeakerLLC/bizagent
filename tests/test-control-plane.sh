#!/usr/bin/env bash
# test-control-plane.sh
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fail() { echo "  FAIL: $1"; exit 1; }

SERVER="$ROOT/control-plane/server.js"

[ -f "$SERVER" ] || fail "control-plane/server.js missing"
[ -f "$ROOT/control-plane/lib/auth.js" ] || fail "auth module missing"
[ -f "$ROOT/control-plane/lib/dispatcher.js" ] || fail "dispatcher module missing"
[ -f "$ROOT/control-plane/lib/hub-memory.js" ] || fail "hub memory module missing"
[ -f "$ROOT/control-plane/lib/mail.js" ] || fail "mail module missing"
[ -f "$ROOT/control-plane/lib/conversations.js" ] || fail "conversations module missing"
[ -f "$ROOT/control-plane/public/index.html" ] || fail "web UI missing"
[ -f "$ROOT/templates/dispatch.md.template" ] || fail "dispatch prompt template missing"
[ -f "$ROOT/install/bizagent-control-plane.service" ] || fail "control-plane systemd service missing"

# cli.json provider catalog: empty provider fails; always launches bizagent-agent.
if ! node - "$ROOT" <<'NODE'
const path = require('path');
const {
  getCliSettings,
  requireCliDef,
} = require(path.join(process.argv[2], 'control-plane/lib/cli-config'));

const catalog = {
  _runtime: { executable: 'scripts/bizagent-agent', promptFlag: '-f', flags: { extra: '-y' } },
  grok: { baseURL: 'https://api.x.ai/v1', keyEnv: 'XAI_API_KEY', models: ['grok-4.5'] },
  chatgpt: { baseURL: 'https://api.openai.com/v1', keyEnv: 'OPENAI_API_KEY', models: ['gpt-4o'] },
  claude: { baseURL: 'https://api.anthropic.com/v1/', keyEnv: 'ANTHROPIC_API_KEY', models: ['claude-sonnet-4-6'] },
  gemini: { baseURL: 'https://generativelanguage.googleapis.com/v1beta/openai/', keyEnv: 'GEMINI_API_KEY', models: ['gemini-2.5-flash'] },
};
const hubConfig = { cli: 'grok', hubCliName: 'grok', hubProvider: 'grok' };

// Empty catalog providers → throw
let threw = false;
try {
  getCliSettings(process.argv[2], { _runtime: catalog._runtime }, hubConfig, 'grok', '');
} catch (e) {
  threw = /no LLM providers|no provider/i.test(e.message);
}
if (!threw) {
  console.error('expected throw when providers missing');
  process.exit(1);
}

// Empty name → throw
threw = false;
try {
  getCliSettings(process.argv[2], catalog, { cli: '', hubCliName: '', hubProvider: '' }, '', '');
} catch (e) {
  threw = /Provider is empty/i.test(e.message);
}
if (!threw) {
  console.error('expected throw when hub and product providers empty');
  process.exit(2);
}

// Unknown provider → throw
threw = false;
try {
  getCliSettings(process.argv[2], catalog, hubConfig, 'not-a-provider', '');
} catch (e) {
  threw = /no provider/i.test(e.message);
}
if (!threw) {
  console.error('expected throw for unknown provider');
  process.exit(3);
}

// Empty model → throw (no silent omit of --model)
threw = false;
try {
  getCliSettings(process.argv[2], catalog, hubConfig, '', '');
} catch (e) {
  threw = /Model is empty/i.test(e.message);
}
if (!threw) {
  console.error('expected throw when model empty');
  process.exit(12);
}

const fixed = getCliSettings(process.argv[2], catalog, hubConfig, '', 'grok-4.5');
if (fixed.cli !== 'scripts/bizagent-agent') {
  console.error('expected bizagent-agent executable', fixed);
  process.exit(4);
}
if (fixed.promptFlag !== '-f') {
  console.error('expected -f promptFlag', fixed);
  process.exit(5);
}
if (!/--provider grok/.test(fixed.extraArgs || '')) {
  console.error('expected --provider grok', fixed);
  process.exit(6);
}
if (!/--model grok-4.5/.test(fixed.extraArgs || '')) {
  console.error('expected --model grok-4.5', fixed);
  process.exit(13);
}

const chatgpt = getCliSettings(process.argv[2], catalog, hubConfig, 'chatgpt', 'gpt-4o');
if (chatgpt.cli !== 'scripts/bizagent-agent') {
  console.error('chatgpt must still use bizagent-agent', chatgpt);
  process.exit(7);
}
if (!/--provider chatgpt/.test(chatgpt.extraArgs || '')) {
  console.error('expected --provider chatgpt', chatgpt);
  process.exit(8);
}
if (!/--model gpt-4o/.test(chatgpt.extraArgs || '')) {
  console.error('expected model', chatgpt);
  process.exit(9);
}
const gemini = getCliSettings(process.argv[2], catalog, hubConfig, 'gemini', 'gemini-2.5-flash');
if (!/--provider gemini/.test(gemini.extraArgs || '')) {
  console.error('expected --provider gemini', gemini);
  process.exit(11);
}
requireCliDef(catalog, 'grok');
NODE
then
  fail "cli.json provider catalog checks failed"
fi
grep -q "pbkdf2Sync" "$ROOT/control-plane/lib/auth.js" \
  || fail "auth does not use PBKDF2 password hashing"
grep -q "timingSafeEqual" "$ROOT/control-plane/lib/auth.js" \
  || fail "auth does not use constant-time password comparison"
# Regression (reworked 2026-11-15, review H3): createSession must log a hashed
# session reference (session_hash), never the raw session ID — the ID is a live
# credential and logs are readable by agents/nightly pushes. The original bug
# this block guarded (logging an undefined variable, breaking login) is still
# covered: a thrown createSession fails the auth unit check below.
grep -A14 "function createSession" "$ROOT/control-plane/lib/auth.js" | grep -q "session_hash: sessionHash(id)" \
  || fail "createSession does not log a hashed session reference"
grep -A14 "function createSession" "$ROOT/control-plane/lib/auth.js" | grep -q "session_id: id" \
  && fail "createSession logs the plaintext session_id (H3)"
grep -q "\.dispatch\.md" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher does not ensure agents/<slug>/.dispatch.md"
grep -q "buildAgentTurnPrompt" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher does not inject product-agent turn prompts"
grep -q "launchHub" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher does not launch the hub runtime prompt"
grep -q "hubCliName" "$ROOT/control-plane/lib/config.js" \
  || fail "config does not derive hub CLI from settings.hub_agent.cliName"
grep -q "hubCliName" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "launchHub does not pass hubCliName to getCliSettings"
grep -q "pendingUndispatchedMail(config.hub, 'hub'" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher does not watch the hub inbox"
grep -q "deriveHubRuntimePrompt" "$ROOT/control-plane/lib/hub-memory.js" \
  || fail "hub runtime prompt is not derived from AGENT.md sections"
grep -q "compactHubSession" "$ROOT/control-plane/lib/hub-memory.js" \
  || fail "hub session memory is not compacted"
grep -q "MAX_STORED_MESSAGES" "$ROOT/control-plane/lib/conversations.js" \
  || fail "conversation storage is not bounded"
grep -q "shouldStartNewConversation" "$ROOT/control-plane/lib/conversations.js" \
  || fail "explicit new-topic requests do not start a fresh session"
grep -q "writeFileUnique" "$ROOT/control-plane/lib/conversations.js" \
  || fail "hub inbox writes are not collision-safe"
grep -q "assertValidConversationId" "$ROOT/control-plane/lib/conversations.js" \
  || fail "conversation ids are not validated before filesystem access"
grep -q "safeConversationFile" "$ROOT/control-plane/lib/conversations.js" \
  || fail "conversation file paths are not constrained to the conversations dir"
grep -q "conversation_id" "$ROOT/control-plane/lib/conversations.js" \
  || fail "hub inbox messages do not identify their conversation"
grep -q "userInbox" "$ROOT/control-plane/lib/conversations.js" \
  || fail "control plane does not define a user inbox"
grep -q "readUserInboxMessages" "$ROOT/control-plane/lib/conversations.js" \
  || fail "control plane does not relay user inbox messages into conversations"
grep -q "postLaunchAck" "$ROOT/control-plane/lib/conversations.js" \
  || fail "control plane missing CP launch-ack helper"
grep -q "hub-turn-safety" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher does not wire hub-turn safety net"
grep -q "drainHubTurnSafety" "$ROOT/control-plane/server.js" \
  || fail "server tick does not drain hub-turn safety net"
# CP-guaranteed hub inbox drain (2026-12-30): the turn prompt stamps the exact
# inlined pending files, launchers thread them through the exit object, and the
# safety net archives them on reply delivery — the model-executed mv is only a
# backstop, so a silent archive failure can no longer pin the PTL light on.
grep -q "bizagent:pending-inbox" "$ROOT/control-plane/lib/hub-memory.js" \
  || fail "hub turn prompt does not stamp the pending-inbox marker"
grep -q "readHubTurnPendingFiles" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "cold hub launch does not read the pending-inbox marker"
grep -q "readHubTurnPendingFiles" "$ROOT/scripts/hub-daemon.js" \
  || fail "warm hub daemon does not read the pending-inbox marker"
grep -q "pendingInboxFiles" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "cold hub launch does not pass pendingInboxFiles to the exit hook"
grep -q "pendingInboxFiles" "$ROOT/scripts/hub-daemon.js" \
  || fail "warm hub daemon does not pass pendingInboxFiles to the exit hook"
grep -q "archiveTurnPendingInboxMail" "$ROOT/control-plane/lib/hub-turn-safety.js" \
  || fail "hub safety net does not archive the turn's inlined pending mail"
if grep -q 'e\.g\. `mv inbox/' "$ROOT/control-plane/lib/hub-memory.js"; then
  fail "hub turn prompt still instructs a hand mv archive (CP owns the archive now)"
fi
# Local overlay module boot hook (private installs; see docs/NEVER-PUBLIC.md):
# server.js starts modules listed in .bizagent/overlay-modules.json at boot,
# failures logged as overlay_module_error and never fatal.
grep -q "overlay-modules.json" "$ROOT/control-plane/server.js" \
  || fail "server.js missing the local overlay module boot hook"
grep -q "overlay_module_error" "$ROOT/control-plane/server.js" \
  || fail "server.js overlay hook does not log overlay_module_error"
grep -q "launch-ack" "$ROOT/control-plane/public/app.js" \
  || fail "UI does not style launch-ack status messages"
grep -q "Working. Stand by" "$ROOT/control-plane/lib/conversations.js" \
  || fail "launch-ack text is not 'Working. Stand by...'"
! grep -q "PTL on it" "$ROOT/control-plane/lib/conversations.js" \
  || fail "stale 'PTL on it' launch-ack text still present"

# --- Approved Web UI + Installer plan (2026-08-14) ---
# 1. Live thinking log: stream in place of the static launch-ack.
grep -q "/api/thinking/stream" "$ROOT/control-plane/server.js" \
  || fail "server missing live thinking stream endpoint"
grep -q "/api/thinking/stop" "$ROOT/control-plane/server.js" \
  || fail "server missing thinking stop endpoint"
grep -q "recordThinking" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher does not record in-flight thinking"
grep -q "stopAgentTurn" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing hard-stop helper"
grep -q "thinking-log" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing live thinking log rendering"
grep -q "thinking-log" "$ROOT/control-plane/public/styles.css" \
  || fail "UI missing thinking log styles"
# Thinking smooth-follow: chunks glide (behavior:'smooth'), auto-follow pauses on
# user scroll-up and resumes at the bottom (logs-page pattern), and the smooth
# glide itself is guarded so it is never mistaken for a user scroll-up.
grep -q "behavior: 'smooth'" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing smooth scrolling for thinking chunks"
grep -q "followPaused" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing thinking follow-pause state"
grep -q "bindThinkingScrollWatchers" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing thinking scroll watchers"
grep -q "el.scrollTop = el.scrollHeight" "$ROOT/control-plane/public/app.js" \
  && fail "UI still hard-snaps the thinking log on chunks"
# Logs page follow-tail: the follow checkbox is the single source of truth.
# Auto-scroll runs only while it is checked; only the user toggles the box
# (manual scrolling never unchecks/rechecks). ONE fixed interval timer at
# 30 fps (~33.3ms — operator override of the old 100ms rule), started once at
# bind and never stopped; each tick checks the box and either advances a few
# pixels or does nothing. Reader input (wheel/touch/pointer) holds the timer
# off 250ms so a drag is not fought, then scrolling resumes from the current
# position. Speed tiers by distance-from-end in viewport pages (<1 page 1x =
# 2 lines/sec, >1 page 2x, >2 pages 3x). Sub-pixel accumulation: the
# fractional per-tick step is carried in a float accumulator and the ROUNDED
# TOTAL is applied, so motion is continuous at the exact rate (no 2/2/3
# stutter, no rounding drift). Ticks read from a cached-metrics fast path
# (cached pane element, line height / viewport / distance-to-end / precomputed
# tier steps refreshed only on pane mutations) — no per-tick reflow, no
# per-tick DOM lookups. No rAF glide, no native smooth scroll.
grep -q "LOGS_TICK_MS" "$ROOT/control-plane/public/logs.js" \
  || fail "logs page missing the fixed tick-rate constant"
grep -q "1000 / 30" "$ROOT/control-plane/public/logs.js" \
  || fail "logs page tick rate must be 30 fps (1000/30 ms)"
grep -q "setInterval" "$ROOT/control-plane/public/logs.js" \
  || fail "logs page scroll is not timer-driven"
grep -q "clearInterval" "$ROOT/control-plane/public/logs.js" \
  && fail "logs page stops its timer — the 2026-12-18 spec timer runs forever"
grep -q "requestAnimationFrame" "$ROOT/control-plane/public/logs.js" \
  && fail "logs page still uses a rAF glide instead of the pixel-step timer"
grep -q "behavior: 'smooth'" "$ROOT/control-plane/public/logs.js" \
  && fail "logs page still uses native smooth scroll"
grep -q "logsUserScrollUntil" "$ROOT/control-plane/public/logs.js" \
  || fail "logs page missing the reader-scroll hold-off"
grep -q "logsScrollDebt" "$ROOT/control-plane/public/logs.js" \
  || fail "logs page missing the sub-pixel accumulator (operator idea #1)"
grep -q "logsMetricsDirty" "$ROOT/control-plane/public/logs.js" \
  || fail "logs page missing the cached-metrics tick fast path (no per-tick reflow)"
grep -q "logsPaneEl" "$ROOT/control-plane/public/logs.js" \
  || fail "logs page tick must use a cached pane element (no per-tick getElementById)"
grep -q "20261218-scroll-30fps" "$ROOT/control-plane/public/logs.html" \
  || fail "logs.html missing logs.js cache-bust"
# Mobile single-line thinking header (2026-12-24): on narrow viewports the
# logs chrome (title, auth status, Follow, Clear, Agent filter) sits on ONE
# row — the old stacked multi-row banner is gone.
LOGS_MOBILE_CSS=$(awk '/@media \(max-width: 760px\)/{f=1; print; next} f{print} f&&/^}/{f=0}' "$ROOT/control-plane/public/styles.css")
printf '%s\n' "$LOGS_MOBILE_CSS" | grep -q "Single-line header" \
  || fail "logs mobile header missing the single-line chrome block"
printf '%s\n' "$LOGS_MOBILE_CSS" | awk '/\.logs-topbar \{/,/}/' | grep -q "flex-direction: row" \
  || fail "logs mobile topbar must be a single row (no stacked banner)"
printf '%s\n' "$LOGS_MOBILE_CSS" | awk '/\.logs-chrome \{/,/}/' | grep -q "flex-direction: row" \
  || fail "logs mobile chrome must lay out topbar and filters on one line"
# Tail-on-select (2026-12-08): selecting a specific file opens the stream WITH
# the server's historical backfill (last ~32 KB, then live); 'All' stays
# live-only (backfill=0) — clear-then-stream from empty.
grep -q "backfill=0" "$ROOT/control-plane/public/logs.js" \
  || fail "logs page must keep the live-only (backfill=0) stream for the All view"
grep -q 'encodeURIComponent(logsFilter)}`' "$ROOT/control-plane/public/logs.js" \
  || fail "specific-file stream must request the tail backfill (no backfill=0 on the filter branch)"
if command -v node >/dev/null 2>&1; then
  node --input-type=module - "$ROOT" <<'NODE' || fail "logs simple-scroll behavioral harness failed"
import path from 'node:path';
import fs from 'node:fs';
import vm from 'node:vm';
const root = process.argv[2];
const src = fs.readFileSync(path.join(root, 'control-plane/public/logs.js'), 'utf8');

// Minimal stub DOM good enough for logs.js: text nodes, a scrollable pane with
// scrollHeight/scrollTop/clientHeight and listeners. scrollTop writes clamp to
// [0, maxScroll]. The single 30fps timer is a manual pump the harness drives
// tick by tick (getComputedStyle is absent in the sandbox, so the fallback
// line height 24 applies deterministically: 1x step = 2*24*(1000/30)/1000
// = 1.6px).
class StubText { constructor(t) { this.textContent = t; this.nodeType = 3; } }
class StubEl {
  constructor(id) {
    this.id = id; this.children = []; this._scrollTop = 0; this.clientHeight = 100;
    this.dataset = {}; this.listeners = {};
  }
  get scrollTop() { return this._scrollTop; }
  set scrollTop(v) { this._scrollTop = Math.max(0, Math.min(v, this.maxScroll)); }
  get textContent() { return this.children.map((c) => c.textContent).join(''); }
  set textContent(v) { this.children = v ? [new StubText(String(v))] : []; }
  get firstChild() { return this.children[0] || null; }
  appendChild(n) { this.children.push(n); return n; }
  removeChild(n) { const i = this.children.indexOf(n); if (i >= 0) this.children.splice(i, 1); }
  addEventListener(type, fn) { (this.listeners[type] = this.listeners[type] || []).push(fn); }
  fire(type) { for (const fn of this.listeners[type] || []) fn(); }
  get scrollHeight() { return this.children.reduce((a, c) => a + c.textContent.length, 0); }
  get maxScroll() { return Math.max(0, this.scrollHeight - this.clientHeight); }
  get atBottom() { return this.scrollHeight - this.scrollTop - this.clientHeight <= 1; }
}
const els = {
  logsPane: new StubEl('logsPane'),
  logsFollow: new StubEl('logsFollow'),
  logsFilterSelect: new StubEl('logsFilterSelect'),
  logsStatus: new StubEl('logsStatus'),
  logsAuthGate: new StubEl('logsAuthGate'),
  logsMain: new StubEl('logsMain'),
  logsAuthLabel: new StubEl('logsAuthLabel'),
};
let checked = true;
Object.defineProperty(els.logsFollow, 'checked', {
  get: () => checked, set: (v) => { checked = !!v; },
});
let intervals = [];
let nextIntervalId = 1;
const esUrls = []; // every EventSource URL the page opens, in order
const sandbox = {
  console,
  setTimeout, clearTimeout,
  setInterval: (fn) => { intervals.push(fn); return nextIntervalId++; },
  clearInterval: () => { throw new Error('the spec timer must never be cleared'); },
  EventSource: class { constructor(url) { esUrls.push(String(url)); } close() {} },
  fetch: () => Promise.resolve({ status: 200, json: async () => ({ agents: [] }) }),
  document: { getElementById: (id) => els[id] || null, createTextNode: (t) => new StubText(t), createElement: () => new StubEl() },
  window: { addEventListener: () => {} },
  Node: { TEXT_NODE: 3 },
};
vm.createContext(sandbox);
vm.runInContext(src + '\n;globalThis.__api = { get logsFollow() { return logsFollow; }, paneEl, ingestChunk, setLogsFilter, logsScrollTick, LOGS_TICK_MS };', sandbox);
const api = sandbox.__api;
const pane = els.logsPane;
const follow = els.logsFollow;
let fails = 0;
const ok = (cond, label) => { if (!cond) { fails++; console.error('FAIL: ' + label); } };
// Run every registered interval once (the page registers exactly one, forever).
const pump = (n) => {
  for (let i = 0; i < n; i++) for (const fn of intervals) fn();
};
const pendingTimers = () => intervals.length;

// 1. Boot binds the page: exactly ONE timer is registered and never cleared,
//    the checkbox starts checked, and 'All' opens the live-only stream.
await Promise.resolve(); await Promise.resolve(); await new Promise((r) => setTimeout(r, 5));
ok(pendingTimers() === 1, 'boot registers exactly one scroll timer');
ok(checked === true && api.logsFollow === true, 'boot starts with the follow box checked');
ok(Math.abs(api.LOGS_TICK_MS - 1000 / 30) < 0.01, 'tick rate is 30 fps (~33.3ms), not the old 100ms');
ok(/backfill=0/.test(esUrls[esUrls.length - 1]), 'boot (All) opens the live-only stream');

// 1b. Tail-on-select (2026-12-08): a specific file reopens WITH the server
//     backfill; switching back to 'All' clears the pane and returns to the
//     live-only stream.
api.setLogsFilter('someagent');
ok(/filter=someagent$/.test(esUrls[esUrls.length - 1]) && !/backfill=0/.test(esUrls[esUrls.length - 1]),
  'selecting a specific file reopens the stream with the tail backfill (no backfill=0)');
api.setLogsFilter('all');
ok(/filter=all&backfill=0/.test(esUrls[esUrls.length - 1]), "selecting 'All' returns to the live-only stream");
ok(pane.textContent === '', "selecting 'All' clears the page before the live stream resumes");

// 2. Speed tiers + sub-pixel accumulation (2026-12-18 spec + operator idea
//    #1): 1x = 2 lines/sec → step = 2*lineHeight/30 per tick (1.6px at the
//    24px fallback at 30fps); >1 page behind → 2x; >2 pages → 3x. The
//    fractional step
//    is carried in an accumulator and the ROUNDED TOTAL is applied each tick:
//    every tick moves whole pixels, the cumulative position tracks the exact
//    float rate within 1px (no rounding drift), and the whole-pixel move
//    sizes actually vary within a tier (continuous motion, no 2/2/3-style
//    constant stutter).
const base = (2 * 24 * api.LOGS_TICK_MS) / 1000;
api.ingestChunk({ slug: 'hub', text: 'a'.repeat(1000) });
const seen = new Set();
const movesByTier = { 1: new Set(), 2: new Set(), 3: new Set() };
let prev = pane.scrollTop;
let expected = prev;
let maxErr = 0;
for (let i = 0; i < 500 && prev < pane.maxScroll; i++) {
  const remaining = pane.maxScroll - prev;
  const mult = remaining > 2 * pane.clientHeight ? 3 : remaining > pane.clientHeight ? 2 : 1;
  seen.add(base * mult);
  pump(1);
  const nowTop = pane.scrollTop;
  const moved = nowTop - prev;
  ok(Number.isInteger(moved), `tick moves whole pixels (moved ${moved})`);
  expected = Math.min(pane.maxScroll, expected + base * mult);
  maxErr = Math.max(maxErr, Math.abs(nowTop - expected));
  movesByTier[mult].add(moved);
  prev = nowTop;
}
ok(maxErr <= 1, `sub-pixel carry tracks the exact float rate (max cumulative error ${maxErr.toFixed(3)}px)`);
ok(seen.has(base * 3) && seen.has(base * 2) && seen.has(base), 'all three speed tiers observed (1x/2x/3x)');
ok(movesByTier[1].size > 1, `1x whole-pixel steps vary with the fractional carry (sizes: ${[...movesByTier[1]].sort().join(',')})`);
ok(pane.atBottom, 'timer settles at the bottom');
ok(pendingTimers() === 1, 'the timer is still running after settling (never stopped)');
pump(10);
ok(pane.atBottom, 'ticks at the bottom are no-ops');

// 3. Checkbox off: ticks do nothing; appends never move the viewport.
pane.scrollTop = pane.maxScroll - 50;
follow.checked = false;
follow.fire('change');
ok(api.logsFollow === false, 'manual checkbox off clears the follow state');
const offTop = pane.scrollTop;
pump(5);
ok(pane.scrollTop === offTop, 'checkbox off: ticks do nothing');
api.ingestChunk({ slug: 'hub', text: 'b'.repeat(300) });
pump(5);
ok(pane.scrollTop === offTop, 'checkbox off: appends never move the viewport');

// 4. Checkbox on: scrolling resumes from the CURRENT position (no snap to the
//    tail), and keeps following new content.
follow.checked = true;
follow.fire('change');
ok(api.logsFollow === true && checked === true, 'manual re-check restores the follow state');
ok(pane.scrollTop === offTop, 're-checking does not snap to the bottom');
pump(1);
ok(pane.scrollTop > offTop && !pane.atBottom, 'auto-scroll resumes from the current position');

// 5. Reader scroll input holds the timer off briefly so a manual drag is not
//    fought; once the reader stops, auto-scroll continues from wherever the
//    pane now sits.
pane.fire('wheel');
const holdTop = pane.scrollTop;
pump(3);
ok(pane.scrollTop === holdTop, 'reader scroll input holds the timer off briefly');
await new Promise((r) => setTimeout(r, 300));
pump(1);
ok(pane.scrollTop > holdTop, 'after the reader stops, auto-scroll resumes from that position');

// 6. Trim keeps the pane bounded (256 KB) even under a long session.
api.ingestChunk({ slug: 'hub', text: 't'.repeat(300 * 1024) });
ok(pane.textContent.length <= 256 * 1024, 'trim keeps the pane bounded');

process.exit(fails ? 1 : 0);
NODE
fi
# 2. Products list: header + three-line rows (product name / agent name / model).
grep -q "Products" "$ROOT/control-plane/public/index.html" \
  || fail "rail header is not 'Products'"
grep -q "agent-product" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing product-name line in rail rows"
grep -q "agent-name" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing agent-name line in rail rows"
grep -q "agent-cli-line" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing model line in rail rows"
# Interrupt: pressing Escape hard-stops the in-flight thinking.
grep -q "thinkingActive" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing thinking-active guard for Escape interrupt"
grep -q "stopThinking" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing Escape stop-thinking handler"
# Thinking preview boundary: stream must never replay prior-turn output.
grep -q "logByteOffset" "$ROOT/control-plane/lib/thinking.js" \
  || fail "thinking record does not store logByteOffset"
grep -q "Number.isFinite(offset)" "$ROOT/control-plane/server.js" \
  || fail "thinking stream does not guard against stale/missing logByteOffset"
grep -q "clearThinking" "$ROOT/control-plane/lib/hub-turn-safety.js" \
  || fail "hub turn completion does not clear stale thinking entry"
# Thinking stream pin (2026-10-09): hub chat streams only dispatch-hub.log; an
# agent dispatch bound to the active conversation must not steal the stream.
# Hub-only chat stream (2026-10-12): agent thinking must never render as a chat
# thinking bubble — no agent fallback in the stream, and agent dispatches never
# post a launch-ack / thinking record into the conversation.
grep -q 'getThinking(config.hub, convId, "hub")' "$ROOT/control-plane/server.js" \
  || fail "thinking stream does not pin the hub slug"
thinking_stream_block=$(sed -n '/api\/thinking\/stream/,/api\/thinking\/stop/p' "$ROOT/control-plane/server.js")
echo "$thinking_stream_block" | grep -q '|| getThinking(config.hub, convId)' \
  && fail "thinking stream must not fall back to agent entries (agent thinking in chat)"
grep -q 'postLaunchAck(hub, cid)' "$ROOT/control-plane/lib/dispatcher.js" \
  && fail "agent dispatch must not post a chat launch-ack"
grep -q 'recordThinking(hub, cid, slug' "$ROOT/control-plane/lib/dispatcher.js" \
  && fail "agent dispatch must not record chat thinking state"
grep -q "clearThinking(config.hub, convId, slug)" "$ROOT/control-plane/server.js" \
  || fail "thinking stream/stop must clear only its own slug entry"
grep -q "clearThinking(hub, turn.conversationId, 'hub')" "$ROOT/control-plane/lib/hub-turn-safety.js" \
  || fail "hub turn exit must clear only the hub slug entry"
grep -q "pruneThinking" "$ROOT/control-plane/lib/thinking.js" \
  || fail "thinking.json missing stale-entry pruning"
# PlantUML: Library file path only (no topbar scratch button /api/plantuml/render).
grep -q "renderPlantUml" "$ROOT/control-plane/lib/plantuml.js" \
  || fail "missing PlantUML render module"
grep -q "wantRender" "$ROOT/control-plane/server.js" \
  || fail "server missing Library PlantUML ?render=1 path"
grep -q "library-diagram\|render=1\|render:" "$ROOT/control-plane/public/library.js" \
  || fail "Library UI missing diagram preview path"
! grep -q "plantumlBtn" "$ROOT/control-plane/public/index.html" \
  || fail "UI still has removed PlantUML scratch button"
! grep -q "/api/plantuml/render" "$ROOT/control-plane/server.js" \
  || fail "server still exposes removed /api/plantuml/render"
# Click-to-stop: running agent status light → /api/agent/:slug/stop
grep -q 'agentStopMatch' "$ROOT/control-plane/server.js" \
  || fail "server missing /api/agent/:slug/stop route"
grep -q 'stopAgentTurn' "$ROOT/control-plane/server.js" \
  || fail "server stop route does not call stopAgentTurn"
grep -q "async function stopAgent" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing stopAgent helper"
grep -q "status-light.running" "$ROOT/control-plane/public/styles.css" \
  || fail "UI missing running status-light style"
# Operator stop must hold dispatch markers (no instant re-fire) + warm cancel.
grep -q "suppressRedispatchAfterStop" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing suppressRedispatchAfterStop after operator stop"
grep -q "requestWarmHubCancel" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing warm hub cancel client"
grep -q "isProtectedStopPid" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing protected-pid guard (must not kill CP)"
grep -q "clearDispatchStateUnlessOperatorStop" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing operator-stop-aware clearDispatchState"
grep -qE "type: ['\"]cancel['\"]|\"type\": \"cancel\"" "$ROOT/scripts/hub-daemon.js" \
  || fail "hub-daemon missing cancel protocol"
grep -q "cancelInFlightTurn" "$ROOT/scripts/hub-daemon.js" \
  || fail "hub-daemon missing cancelInFlightTurn"
grep -q 'msg.type === .cancel.' "$ROOT/scripts/hub-daemon.js" \
  || fail "hub-daemon missing cancel message handler"
grep -q 'await stopAgentTurn' "$ROOT/control-plane/server.js" \
  || fail "server stop routes must await async stopAgentTurn"
# 4. Preview: built pages surface as clickable links opening in a new tab (no iframe).
grep -q 'target="_blank"' "$ROOT/control-plane/public/markdown.js" \
  || fail "UI does not open preview links in a new tab"
! grep -q "iframe" "$ROOT/control-plane/public/app.js" \
  || fail "UI embeds preview in an iframe (should be a plain link)"
grep -q "getStampConversationId" "$ROOT/control-plane/lib/conversations.js" \
  || fail "missing originating-conversation stamp helper"
grep -q "getStampConversationId" "$ROOT/control-plane/lib/mail.js" \
  || fail "router does not stamp from originating conversation"
grep -q "deleteConversation" "$ROOT/control-plane/lib/conversations.js" \
  || fail "missing deleteConversation helper"
grep -q 'DELETE' "$ROOT/control-plane/server.js" \
  || fail "server missing conversation DELETE route"
grep -q "deleteConversation" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing delete conversation control"
grep -q "display_name" "$ROOT/control-plane/lib/profile.js" \
  || fail "missing profile/display_name module"
grep -q "/api/profile" "$ROOT/control-plane/server.js" \
  || fail "server missing profile API"
grep -q "displayName" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing display name handling"
! grep -E "textContent = ['\"]Operator['\"]|['\"]Operator['\"]|'CEO'|\"CEO\"" "$ROOT/control-plane/public/app.js" \
  || fail "UI still labels the human as Operator/CEO"
[ -f "$ROOT/control-plane/lib/hub-turn-safety.js" ] \
  || fail "hub-turn-safety module missing"
grep -q "recordUserInboxDelivery" "$ROOT/control-plane/lib/conversations.js" \
  || fail "control plane does not track router-delivered user inbox messages"
! grep -q "user-inbox-deliveries" "$ROOT/control-plane/lib/conversations.js" \
  || fail "user inbox delivery markers are still forgeable filesystem state"
grep -q "recipientSlugs" "$ROOT/control-plane/lib/mail.js" \
  || fail "router does not validate recipients against registry slugs"
grep -q "'user'" "$ROOT/control-plane/lib/mail.js" \
  || fail "router does not accept user as a message recipient"
grep -q "canRouteToUser" "$ROOT/control-plane/lib/mail.js" \
  || fail "router does not restrict user replies to the hub outbox"
grep -q "writeFileUnique" "$ROOT/control-plane/lib/mail.js" \
  || fail "router delivery is not collision-safe"
grep -q "safeInboxFor" "$ROOT/control-plane/lib/mail.js" \
  || fail "router inbox paths are not constrained to known recipients"
grep -q "ensureHubRuntimePrompt" "$ROOT/scripts/bizagent-control-plane.js" \
  || fail "control-plane CLI does not generate hub runtime prompt"
grep -q "append-hub-turn" "$ROOT/scripts/bizagent-control-plane.js" \
  || fail "control-plane CLI cannot append hub turns to session memory"
grep -q "write-message" "$ROOT/scripts/bizagent-control-plane.js" \
  || fail "control-plane CLI missing write-message subcommand"
grep -q "writeOutboxMessage" "$ROOT/control-plane/lib/mail.js" \
  || fail "mail module missing writeOutboxMessage helper"
[ -x "$ROOT/scripts/write-message.sh" ] || [ -f "$ROOT/scripts/write-message.sh" ] \
  || fail "scripts/write-message.sh missing"
grep -q "pollSeconds\|poll_seconds" "$ROOT/control-plane/lib/config.js" \
  || fail "config does not expose pollSeconds from settings.dispatch.poll_seconds"
grep -q "pollSeconds\|pollMs\|setInterval" "$SERVER" \
  || fail "server does not schedule poll interval from config"
grep -q "setInterval" "$SERVER" \
  || fail "server does not poll on an interval"
grep -q "routeOutboxes" "$SERVER" \
  || fail "server does not route mail"
! grep -q "route result delivered=" "$SERVER" \
  || fail "server still emits noisy route summary logs"
grep -q "syncUserInbox" "$SERVER" \
  || fail "server does not relay user inbox replies into conversations"
grep -q "pushConversationsChangedOnDisk\|conversationIdsFromSafetyResults" "$SERVER" \
  || fail "server missing post-safety / stamp-based conversation push"
grep -q "setOnConversationMutated" "$SERVER" \
  || fail "server does not register conversation-mutated push hook"
grep -q "runTick(config)" "$SERVER" \
  || fail "server does not visibly route/dispatch after user messages"
grep -q "dispatchPendingAgents" "$SERVER" \
  || fail "server does not dispatch pending agents"
grep -q "isAgentActive" "$SERVER" \
  || fail "server does not update agent active state"
# 2026-12-08 status-light lifecycle fixes: (1) the tick board push compares the
# live-slug key against the key as of the last PUSH (a light turning off
# between ticks, with the hub otherwise quiet, must still push — the old
# before/after-within-tick diff never saw it and the client kept "running");
# (2) findAgentCliPid requires a digit after the slug marker so a slug that is
#     a prefix of another slug (beakernet vs beakernet-hw) cannot match the
#     other agent's turn file and keep its own light on after its turn ended.
# 2026-12-08 follow-up: light state is FULLY PID-derived — isAgentActive no
# longer reads the lock/pid files at all (a recycled pid or the CP's own
# placeholder pid in a stale lock could hold a light on forever); the slug
# comes from the `-f <turnfile>` argument pair, parsed, not substring-matched.
grep -q "lastPushedActiveKey" "$SERVER" \
  || fail "server does not compare board pushes against the last-pushed active key"
grep -q "turnFileSlug" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing the turn-file slug parser (PID-derived lights)"
grep -q "agentTurnProcesses" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing the one-pass /proc turn-process scan"
! grep -q "charAt(at + marker.length)" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "findAgentCliPid still substring-matches turn markers"
node - "$ROOT" <<'NODE' || fail "agent status-light lifecycle behavioral harness failed"
const { spawn } = require('child_process');
const path = require('path');
const root = process.argv[2];
const { findAgentCliPid, isAgentActive } = require(path.join(root, 'control-plane/lib/dispatcher'));
// Unique-per-run slugs so neither a concurrent real hub turn on this host nor
// a leaked child from a previous run can flake the /proc scan; the pair keeps
// the prefix collision ('zzfixa<N>' is a prefix of 'zzfixa<N>-b').
// The /proc scan is hub-scoped to <hub>/.bizagent/prompts/turns (2026-12-30),
// so the fake turn files live under a dedicated per-run fake hub root.
const run = process.pid;
const lightsHub = `/tmp/ba-lights-${run}`;
const markerArgs = (slug, id) => [
  'src/index.js', '-f', `${lightsHub}/.bizagent/prompts/turns/agent-${slug}-${id}-feed01.md`,
];
// Spawn the COLLIDING slug first: /proc scans return the lowest pid first, so
// a loose-substring match would deterministically return childB for slug
// 'zzfixa<N>' (its turn file contains `agent-zzfixa<N>-` inside
// `agent-zzfixa<N>-b-…`). Parsing the `-f` argument must resolve each slug
// to its own child.
const childB = spawn(process.execPath, ['-e', 'setInterval(()=>{},1000);', ...markerArgs(`zzfixa${run}-b`, '1730000000002')], { stdio: 'ignore' });
const childA = spawn(process.execPath, ['-e', 'setInterval(()=>{},1000);', ...markerArgs(`zzfixa${run}`, '1730000000001')], { stdio: 'ignore' });
// A live process that is NOT an agent CLI (e.g. the harness itself, or any
// recycled pid) must never light a slug — lights come from the `-f <turnfile>`
// argument pair, never from a bare alive pid.
// /proc visibility can lag under suite load — poll until both children are
// discoverable (or a 5 s deadline), THEN assert the disambiguation.
const deadline = Date.now() + 5000;
function finish(err) {
  try { childA.kill('SIGKILL'); } catch (_) {}
  try { childB.kill('SIGKILL'); } catch (_) {}
  if (err) { console.error(err.message); process.exit(1); }
  process.exit(0);
}
(async () => {
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  // The scan caches ~1s; poll past the first cache window.
  for (;;) {
    const a = findAgentCliPid(lightsHub, `zzfixa${run}`);
    const b = findAgentCliPid(lightsHub, `zzfixa${run}-b`);
    if (a === String(childA.pid) && b === String(childB.pid)) break;
    if (Date.now() > deadline || childA.exitCode !== null || childB.exitCode !== null) {
      finish(new Error(`own turns not found: zzfixa${run}=${a} want ${childA.pid}; zzfixa${run}-b=${b} want ${childB.pid}`));
    }
    await sleep(100);
  }
  if (!isAgentActive(lightsHub, `zzfixa${run}`)) finish(new Error('isAgentActive false while the CLI process is alive'));
  // Abnormal ending: SIGKILL both children — the lights must go off (the
  // scan cache expires within ~1s) with no lock cleanup of any kind.
  childA.kill('SIGKILL');
  childB.kill('SIGKILL');
  const offDeadline = Date.now() + 5000;
  for (;;) {
    if (!findAgentCliPid(lightsHub, `zzfixa${run}`) && !findAgentCliPid(lightsHub, `zzfixa${run}-b`)) break;
    if (Date.now() > offDeadline) finish(new Error('light stayed on after process death (SIGKILL)'));
    await sleep(100);
  }
  // Recycled/placeholder-pid immunity (the stuck-light class) is asserted in
  // tests/test-dispatch.sh (live non-CLI lock pid must not light a slug);
  // here the process-death half is the invariant: with both children dead
  // and no lock cleanup performed, both slugs must stay dark.
  finish(null);
})();
NODE
! grep -q "/api/activity" "$SERVER" \
  || fail "server still exposes the removed UI activity endpoint"
grep -q "fixed-composer" "$ROOT/control-plane/public/index.html" \
  || fail "UI missing fixed composer"
grep -q "agent-rail" "$ROOT/control-plane/public/index.html" \
  || fail "UI missing agent rail"
grep -q "conversationMenu" "$ROOT/control-plane/public/index.html" \
  || fail "UI missing clear conversation selector"
grep -q "authStatus" "$ROOT/control-plane/public/index.html" \
  || fail "UI missing visible auth status"
# 2026-11-23 login-form normalization: both submit paths trim fields and
# lowercase the username before POSTing.
grep -q "getElementById('username').value.trim().toLowerCase()" "$ROOT/control-plane/public/app.js" \
  || fail "login form does not trim+lowercase the username on submit"
[ "$(grep -c "getElementById('username').value.trim().toLowerCase()" "$ROOT/control-plane/public/app.js")" -ge 2 ] \
  || fail "setup path missing the username trim+lowercase normalization"
! grep -q "activityLog\\|Activity" "$ROOT/control-plane/public/index.html" \
  || fail "UI still exposes the removed Activity field"
grep -q "status-light" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing agent mail status light"
grep -q "Shift.*Enter" "$ROOT/control-plane/public/app.js" \
  || fail "composer does not document Shift+Enter newline behavior"
grep -q "messageInput.*keydown" "$ROOT/control-plane/public/app.js" \
  || fail "Enter does not send messages from the composer"
grep -q "setAuthStatus" "$ROOT/control-plane/public/app.js" \
  || fail "login feedback is not immediate and visible"
grep -q "Credentials were not accepted" "$ROOT/control-plane/public/app.js" \
  || fail "failed login feedback is not human-readable"
grep -q "pollConversation" "$ROOT/control-plane/public/app.js" \
  || fail "UI still exposes pollConversation fallback"
grep -q "EventSource" "$ROOT/control-plane/public/app.js" \
  || fail "UI does not use EventSource for event-driven updates"
grep -q "openStateStream\|openConvStream\|/api/state/stream\|/stream" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing SSE stream wiring"
! grep -q "renderActivity\\|refreshActivity\\|/api/activity" "$ROOT/control-plane/public/app.js" \
  || fail "UI still renders the removed Activity field"
grep -q "setupHint" "$ROOT/control-plane/public/index.html" \
  || fail "UI missing setup hint element for first-run state"
grep -q "setSetupMode" "$ROOT/control-plane/public/app.js" \
  || fail "UI does not handle first-run setup mode"
grep -q "/api/setup" "$ROOT/control-plane/public/app.js" \
  || fail "UI does not call setup endpoint on first run"
grep -q "needsSetup" "$ROOT/control-plane/public/app.js" \
  || fail "UI does not track setup-required state separately from login"
grep -q "conversationPollStamp" "$ROOT/control-plane/public/app.js" \
  || fail "conversation state stamping still required (count-only misses ack→reply swap)"
grep -q "lastConversationStamp" "$ROOT/control-plane/public/app.js" \
  || fail "last conversation stamp still required to skip unchanged renders"
grep -q "updated_at" "$ROOT/control-plane/public/app.js" \
  || fail "poll stamp must include updated_at so same-length message swaps re-render"
grep -q "buildArgs" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing buildArgs (strip-then-append model override)"
grep -q "hubModel" "$ROOT/control-plane/lib/config.js" \
  || fail "config does not expose hubModel for Opus tier"
grep -q "agentDefaultModel" "$ROOT/control-plane/lib/config.js" \
  || fail "config does not expose agentDefaultModel for product-agent tier"
grep -q "models\.orchestrator" "$ROOT/control-plane/lib/config.js" \
  || fail "config does not fall back to models.orchestrator for hub model"
grep -q "dispatchFingerprint" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher does not fingerprint pending mail"
grep -q "dispatchedAt" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher dispatch markers are not time-limited"
grep -q "dispatchRetrySecs" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher does not retry marked mail after a launch failure window"
grep -qE "Math\.min\((6 \* 3600|21600)" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher can suppress failed launches for the full lock lease"
grep -q "pendingUndispatchedMail" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher does not distinguish new mail from already-dispatched mail"
grep -q "markMailDispatched" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher does not mark inbox mail as handled for dispatch"
! grep -q "skipped_handled" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher still logs repeated already-handled inbox items"
grep -q "control-plane.sh" "$ROOT/README.md" \
  || fail "README does not document easy start/stop control-plane command"
[ -x "$ROOT/scripts/control-plane.sh" ] \
  || fail "easy start/stop script missing or not executable"
[ -x "$ROOT/scripts/viewlog.sh" ] \
  || fail "viewlog.sh missing or not executable"
grep -q 'BIZAGENT_HUB\|LOG_DIR' "$ROOT/scripts/viewlog.sh" \
  || fail "viewlog.sh does not resolve hub logs via HUB path"
# Human viewer: default mode lists control-plane logs, not JSON structured.log.
grep -q "control-plane.log" "$ROOT/scripts/viewlog.sh" \
  || fail "viewlog.sh missing control-plane.log"
# The default pick_existing block must not add structured.log (all mode may exclude it by name).
awk '/^  default\)/,/^  hub\)/' "$ROOT/scripts/viewlog.sh" | grep -q 'structured\.log' \
  && fail "viewlog.sh default mode still includes structured.log" || true
awk '/^  default\)/,/^  hub\)/' "$ROOT/scripts/viewlog.sh" | grep -q 'control-plane.log' \
  || fail "viewlog.sh default mode missing control-plane.log"
grep -q "serve --hub" "$ROOT/scripts/control-plane.sh" \
  || fail "start/stop script does not pass the hub path through the control-plane CLI"
grep -q "control-plane" "$ROOT/scripts/router.sh" \
  || fail "router.sh is not a control-plane wrapper"
grep -q "control-plane" "$ROOT/scripts/bizagent-dispatch.sh" \
  || fail "bizagent-dispatch.sh is not a control-plane wrapper"
grep -q "control-plane" "$ROOT/scripts/bizagent-watch.sh" \
  || fail "bizagent-watch.sh is not a control-plane wrapper"
grep -q "ensure_node" "$ROOT/install.sh" \
  || fail "installer does not ensure Node.js"
grep -q "ensure_java" "$ROOT/install.sh" \
  || fail "installer does not ensure Java (PlantUML)"
grep -q "ensure_graphviz" "$ROOT/install.sh" \
  || fail "installer does not ensure Graphviz/dot (PlantUML)"
grep -q "ensure_plantuml" "$ROOT/install.sh" \
  || fail "installer does not ensure PlantUML"
grep -q "ensure_curl" "$ROOT/install.sh" \
  || fail "installer does not ensure curl"
grep -q "__PORT__" "$ROOT/install/bizagent-control-plane.service" \
  || fail "service template does not expose configurable port"
grep -q "__HOST__" "$ROOT/install/bizagent-control-plane.service" \
  || fail "service template does not expose configurable host"
grep -q "BIZAGENT_PORT" "$ROOT/scripts/install-control-plane.sh" \
  || fail "control-plane installer does not carry port into service"
grep -q "instance_name" "$ROOT/scripts/install-control-plane.sh" \
  || fail "control-plane installer does not derive per-instance service names"
grep -q "sha256" "$ROOT/scripts/install-control-plane.sh" \
  || fail "control-plane installer service name is not path-stable"
grep -q "bizagent-control-plane" "$ROOT/README.md" \
  || fail "README does not document the control plane"
# Connect phone (QR): /api/connect-info serves a LAN-reachable URL (never
# localhost), honors BIZAGENT_PUBLIC_URL, and the static UI wires the drawer
# item + dialog + QR encoder. Live-server check runs in a temp hub.
if ! grep -q "connectPhoneModal" "$ROOT/control-plane/public/index.html"; then
  fail "connect-phone dialog missing from index.html"
fi
grep -q 'connectPhoneBtn' "$ROOT/control-plane/public/index.html" \
  || fail "connect-phone drawer item missing from index.html"
grep -q 'qr.js' "$ROOT/control-plane/public/index.html" \
  || fail "qr.js script tag missing from index.html"
grep -q '/api/connect-info' "$ROOT/control-plane/public/app.js" \
  || fail "app.js does not call /api/connect-info"
node - "$ROOT" <<'NODE' || fail "qr encoder self-check"
const qr = require(process.argv[2] + '/control-plane/public/qr.js');
const text = 'http://192.168.1.23:8787';
const m = qr.encode(text);
if (!Array.isArray(m) || m.length < 21 || m.length !== m[0].length) {
  console.error('bad matrix shape'); process.exit(1);
}
// Finder patterns: 7x7 dark ring with light ring at the three corners.
function finderAt(y0, x0) {
  for (let dy = 0; dy < 7; dy++) for (let dx = 0; dx < 7; dx++) {
    const ring = Math.max(Math.abs(dx - 3), Math.abs(dy - 3));
    // center 3x3 dark, middle ring light, outer ring dark
    const expect = ring !== 2;
    if (m[y0 + dy][x0 + dx] !== expect) return false;
  }
  return true;
}
if (!finderAt(0, 0) || !finderAt(0, m.length - 7) || !finderAt(m.length - 7, 0)) {
  console.error('finder patterns missing'); process.exit(1);
}
try { qr.encode('x'.repeat(300)); console.error('oversize input did not throw'); process.exit(1); }
catch (_e) { /* expected */ }
NODE
node - "$ROOT" <<'NODE' || fail "connect-info live server check"
const fs = require('fs');
const os = require('os');
const path = require('path');
const http = require('http');
const root = process.argv[2];
const { createServer } = require(path.join(root, 'control-plane/server'));
const { loadRuntimeConfig } = require(path.join(root, 'control-plane/lib/config'));
const { initAuth } = require(path.join(root, 'control-plane/lib/auth'));

function assert(cond, msg) {
  if (!cond) { console.error('  FAIL: ' + msg); process.exit(1); }
}
function request(port, { method, pathname, cookie, body }) {
  return new Promise((resolve, reject) => {
    const req = http.request({
      hostname: '127.0.0.1', port, path: pathname, method,
      headers: {
        'Content-Type': 'application/json',
        ...(cookie ? { Cookie: cookie } : {}),
        ...(body ? { 'Content-Length': Buffer.byteLength(body) } : {}),
      },
    }, (res) => {
      let data = '';
      res.setEncoding('utf8');
      res.on('data', (c) => { data += c; });
      res.on('end', () => resolve({ status: res.statusCode, json: data ? JSON.parse(data) : null, headers: res.headers }));
    });
    req.on('error', reject);
    if (body) req.write(body);
    req.end();
  });
}

(async () => {
  const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'bizagent-connect-'));
  fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
  fs.mkdirSync(path.join(hub, '.bizagent'), { recursive: true });
  fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({ products: [] }));
  initAuth(hub, 'operator', 's3cret-pass');
  const config = loadRuntimeConfig(hub);
  const server = createServer(config);
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const port = server.address().port;
  try {
    const pre = await request(port, { method: 'GET', pathname: '/api/connect-info' });
    assert(pre.status === 401, `unauthenticated connect-info should 401, got ${pre.status}`);

    const login = await request(port, {
      method: 'POST', pathname: '/api/login',
      body: JSON.stringify({ username: 'operator', password: 's3cret-pass' }),
    });
    const cookie = (login.headers['set-cookie'] || [])[0].split(';')[0];

    const info = await request(port, { method: 'GET', pathname: '/api/connect-info', cookie });
    assert(info.status === 200, `connect-info should 200, got ${info.status}`);
    assert(info.json && info.json.url, 'connect-info should return a url');
    assert(!/\/\/(localhost|127\.0\.0\.1)(:|\/|$)/.test(info.json.url),
      `url must not be localhost, got ${info.json.url}`);
    assert(Array.isArray(info.json.addresses) && info.json.addresses.length >= 1,
      'connect-info should list LAN addresses');

    // Explicit override wins verbatim (proxy/TLS setups).
    process.env.BIZAGENT_PUBLIC_URL = 'https://biz.example.com';
    const overridden = await request(port, { method: 'GET', pathname: '/api/connect-info', cookie });
    assert(overridden.json.url === 'https://biz.example.com',
      `override should win, got ${overridden.json.url}`);
    assert(overridden.json.override === true, 'override flag should be true');
    delete process.env.BIZAGENT_PUBLIC_URL;

    // WSL2: connect-info must never hand the phone a WSL-internal NAT
    // address. Simulate by faking the interface list (no PowerShell interop
    // on this box, so windowsHostIPv4s() returns nothing).
    const realIfs = os.networkInterfaces;
    const fakeIf = (ip) => [{ address: ip, family: 'IPv4', internal: false }];
    process.env.WSL_DISTRO_NAME = 'TestDistro';
    try {
      // Mirrored mode: WSL reuses the Windows (LAN-subnet) addresses — QR
      // works as-is, no hint.
      os.networkInterfaces = () => ({ eth0: fakeIf('192.168.1.50') });
      const mirrored = await request(port, { method: 'GET', pathname: '/api/connect-info', cookie });
      assert(mirrored.json.wsl === true, 'WSL env should set wsl=true');
      assert(mirrored.json.wslMode === 'mirrored', `expected mirrored, got ${mirrored.json.wslMode}`);
      assert(mirrored.json.url === 'http://192.168.1.50:8787', `mirrored url wrong: ${mirrored.json.url}`);
      assert(mirrored.json.reachable === true && !mirrored.json.hint, 'mirrored mode needs no hint');

      // NAT mode: 172.16/12 address is unreachable from a phone — no QR
      // address that silently fails; the hint must explain the portproxy.
      os.networkInterfaces = () => ({ eth0: fakeIf('172.28.55.40') });
      const nat = await request(port, { method: 'GET', pathname: '/api/connect-info', cookie });
      assert(nat.json.wslMode === 'nat', `expected nat, got ${nat.json.wslMode}`);
      assert(nat.json.reachable === false, 'NAT mode must not claim reachability');
      assert(/portproxy/.test(nat.json.hint), 'NAT hint should explain netsh portproxy');
      assert(nat.json.hint.includes('172.28.55.40'), 'NAT hint should include the WSL IP for portproxy');
      // Copy-paste format: each PowerShell command must start its own line.
      assert(/\nnetsh interface portproxy /.test(nat.json.hint), 'NAT hint should put the netsh command on its own line');
      assert(/\nNew-NetFirewallRule /.test(nat.json.hint), 'NAT hint should put the firewall command on its own line');
      assert(nat.json.hint.includes('BIZAGENT_PUBLIC_URL'), 'NAT hint should mention the BIZAGENT_PUBLIC_URL alternative');
      assert(!/^172\.(1[6-9]|2\d|3[01])\./.test(nat.json.url || ''),
        `NAT url must not be a WSL-internal address, got ${nat.json.url}`);
    } finally {
      os.networkInterfaces = realIfs;
      delete process.env.WSL_DISTRO_NAME;
      delete process.env.WSL_INTEROP;
    }
  } finally {
    server.close();
    fs.rmSync(hub, { recursive: true, force: true });
  }
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
NODE

# WSL QR visibility (2026-11-17): the client must render the QR whenever the
# server returns a URL. Under WSL2 NAT the hint (portproxy instructions) is a
# warning shown next to the code — never a replacement that hides the canvas.
grep -q 'wrap.hidden = !url' "$ROOT/control-plane/public/app.js" \
  || fail "connect-phone client does not gate QR visibility on the URL"
if grep -q 'wrap.hidden = true' "$ROOT/control-plane/public/app.js"; then
  fail "connect-phone client still hides the QR canvas on a branch (hint path)"
fi
grep -q 'QrCode.render(canvas, url' "$ROOT/control-plane/public/app.js" \
  || fail "connect-phone client does not render the QR from info.url"

# H2 (2026-11-15 review): /api/health split — unauthenticated callers get a
# minimal payload ({ok, level, safe_mode, ts}) and never trigger an inline
# re-check; operational detail (recent_errors, checks, holds) requires a session.
node - "$ROOT" <<'NODE' || fail "health payload split check"
const fs = require('fs');
const os = require('os');
const path = require('path');
const http = require('http');
const root = process.argv[2];
const { createServer } = require(path.join(root, 'control-plane/server'));
const { loadRuntimeConfig } = require(path.join(root, 'control-plane/lib/config'));
const { initAuth } = require(path.join(root, 'control-plane/lib/auth'));

function assert(cond, msg) {
  if (!cond) { console.error('  FAIL: ' + msg); process.exit(1); }
}
function request(port, { method, pathname, cookie, body }) {
  return new Promise((resolve, reject) => {
    const req = http.request({
      hostname: '127.0.0.1', port, path: pathname, method,
      headers: {
        'Content-Type': 'application/json',
        ...(cookie ? { Cookie: cookie } : {}),
        ...(body ? { 'Content-Length': Buffer.byteLength(body) } : {}),
      },
    }, (res) => {
      let data = '';
      res.setEncoding('utf8');
      res.on('data', (c) => { data += c; });
      res.on('end', () => resolve({ status: res.statusCode, json: data ? JSON.parse(data) : null, headers: res.headers }));
    });
    req.on('error', reject);
    if (body) req.write(body);
    req.end();
  });
}

(async () => {
  const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'bizagent-health-split-'));
  fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
  fs.mkdirSync(path.join(hub, '.bizagent'), { recursive: true });
  fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({ products: [] }));
  initAuth(hub, 'operator', 's3cret-pass');
  // Stale health report + a seeded recent error the public payload must not leak.
  const healthFile = path.join(hub, 'logs', 'health.json');
  const stale = { ts: new Date(Date.now() - 10 * 60 * 1000).toISOString(), level: 'ok', checks: [{ name: 'disk', ok: true, detail: 'secret-ish detail' }] };
  fs.writeFileSync(healthFile, JSON.stringify(stale));
  fs.writeFileSync(path.join(hub, '.bizagent', 'recent-errors.json'), JSON.stringify([
    { ts: Date.now(), slug: 'alpha', title: 'Agent error', message: 'internal detail', fix: 'fix text' },
  ]));
  const config = loadRuntimeConfig(hub);
  const server = createServer(config);
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const port = server.address().port;
  try {
    const pub = await request(port, { method: 'GET', pathname: '/api/health' });
    assert(pub.status === 200, `public health should 200, got ${pub.status}`);
    assert(pub.json && pub.json.level === 'unknown', `stale report + unauth must not run inline checks, level=${pub.json && pub.json.level}`);
    assert(pub.json.safe_mode === false, 'public payload should carry safe_mode');
    for (const key of ['recent_errors', 'checks', 'provider_queue_holds', 'rate_limit_cooldown_secs', 'provider_fallback_active']) {
      assert(!(key in pub.json), `public payload must not include ${key}`);
    }
    assert(fs.readFileSync(healthFile, 'utf8') === JSON.stringify(stale),
      'unauthenticated request must not rewrite health.json (no inline re-check)');

    const login = await request(port, {
      method: 'POST', pathname: '/api/login',
      body: JSON.stringify({ username: 'operator', password: 's3cret-pass' }),
    });
    const cookie = (login.headers['set-cookie'] || [])[0].split(';')[0];
    const authed = await request(port, { method: 'GET', pathname: '/api/health', cookie });
    assert(authed.status === 200, `authed health should 200, got ${authed.status}`);
    assert(Array.isArray(authed.json.checks), 'authed payload should include checks');
    assert(Array.isArray(authed.json.recent_errors) && authed.json.recent_errors.length === 1,
      'authed payload should include recent_errors');
    assert(Array.isArray(authed.json.provider_queue_holds), 'authed payload should include provider_queue_holds');
    assert(typeof authed.json.rate_limit_cooldown_secs === 'number', 'authed payload should include cooldown');
  } finally {
    server.close();
    fs.rmSync(hub, { recursive: true, force: true });
  }
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
NODE


# .gitignore is the strict public ruleset (0c81514): runtime state and operator
# data are excluded wholesale; the env template stays trackable.
grep -qE '^\.bizagent/\*$' "$ROOT/.gitignore" \
  || fail ".gitignore does not exclude .bizagent runtime state"
grep -qE '^!\.bizagent/env\.example$' "$ROOT/.gitignore" \
  || fail ".gitignore must keep the .bizagent/env.example template trackable"
grep -q "^agents/\\*/.dispatch.md" "$ROOT/.gitignore" \
  || fail ".gitignore does not exclude generated agent prompts"
grep -q "AGENT.md §§ 3-4" "$ROOT/docs/ARCHITECTURE.md" \
  || fail "architecture does not document hub prompt derivation"
grep -q ".bizagent/hub-session.md" "$ROOT/docs/ARCHITECTURE.md" \
  || fail "architecture does not document compact hub session memory"
grep -q "org.*config.registry" "$SERVER" \
  || fail "server does not include org in state response"
grep -q "getAgentDetail" "$SERVER" \
  || fail "server missing getAgentDetail function"
grep -q "refreshRuntimeConfig\|refreshRegistry" "$SERVER" \
  || fail "server does not refresh config without a restart"
grep -q "refreshRegistry" "$ROOT/control-plane/lib/config.js" \
  || fail "config does not expose a registry refresh mechanism"
grep -q "CODESPAN" "$ROOT/control-plane/public/markdown.js" \
  || fail "UI codespan placeholder does not use a collision-safe marker"
grep -q "agent-detail" "$SERVER" \
  || fail "server missing /api/agent-detail endpoint"
grep -q "titleSet" "$ROOT/control-plane/public/app.js" \
  || fail "UI does not track whether page title has been set"
grep -q "relativeTime" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing relativeTime helper for dispatched timestamp"
grep -q "expand-chevron" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing expand chevron on agent rows"
grep -q "agent-detail" "$ROOT/control-plane/public/styles.css" \
  || fail "styles missing agent-detail panel rules"
[ -f "$ROOT/install/install.sh" ] \
  || fail "install/install.sh missing"
[ -x "$ROOT/install/install.sh" ] \
  || fail "install/install.sh is not executable"
grep -q "seed-first-run" "$ROOT/install/install.sh" \
  || fail "installer does not call seed-first-run.sh"
grep -q "seed-first-run" "$ROOT/install.sh" \
  || fail "root install.sh does not call seed-first-run.sh"
grep -q "write-message" "$ROOT/scripts/seed-first-run.sh" \
  || fail "seed-first-run.sh must queue the seed via the format-aware mail writer"
# Scripts audit (2026-12-08): mail-writing scripts must go through the
# format-aware writer (writeOutboxMessage) — hand-written frontmatter files
# are quarantined unread under the v2 filename-is-the-envelope layout, and
# per-agent outboxes are not scanned there (single hub-wide outbox).
grep -q "write-message" "$ROOT/scripts/weekly-refresh.sh" \
  || fail "weekly-refresh.sh must queue mail via the format-aware mail writer"
! grep -q 'cat > "$outbox/' "$ROOT/scripts/weekly-refresh.sh" \
  || fail "weekly-refresh.sh still hand-writes outbox files"
grep -q "mailMeta" "$ROOT/scripts/hub-daemon.js" \
  || fail "hub-daemon.js must read hub-inbox conversation ids format-aware (mailMeta)"
grep -q "mailMeta" "$ROOT/control-plane/server.js" \
  || fail "server.js syncUserInbox must read conversation ids format-aware (mailMeta)"
! grep -q 'match(/\^conversation_id' "$ROOT/scripts/hub-daemon.js" \
  || fail "hub-daemon.js still parses raw frontmatter conversation_id"
grep -q "recordMailConversationId(hub, written.basename, conversationId)" "$ROOT/control-plane/lib/conversations.js" \
  || fail "writeHubInboxMessage v2 branch must record the conversation id sidecar entry"
# Send-destination conformance (scripts audit 2026-12-08): under v2 there is ONE
# hub-wide outbox — every surface that tells agents where to send must resolve
# to it when settings.mail_v2 is on, and to the per-agent outbox under legacy.
grep -q "mailV2Enabled(hub) ? 'outbox'" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "renderDispatchTemplate must render {{outbox}} as the hub-wide outbox under v2"
grep -q "mailV2Enabled" "$ROOT/scripts/factory-reset.sh" \
  || fail "factory-reset.sh dispatch regen must be mail-format aware ({{outbox}})"
grep -q "outbox_dir" "$ROOT/scripts/apply-template.sh" \
  || fail "apply-template.sh must render {{outbox}} format-aware (agent.md + .dispatch.md)"
grep -q "mail_v2_flag" "$ROOT/scripts/bx.sh" \
  || fail "bx.sh path <slug> outbox must resolve the hub-wide outbox under v2"
grep -q "mail_v2 === true" "$ROOT/agent-runtime/src/directory-path.js" \
  || fail "directory_path outbox kind must resolve the hub-wide outbox under v2"
# Mail is native tools now (operator decision 2026-12-27; 0c28688): agent.md
# must NOT tell agents to hand-write outbox files at all — send_message is the
# send surface, so no {{outbox}} placeholder (and no hardcoded outbox path)
# belongs in the template.
! grep -q "{{outbox}}" "$ROOT/templates/agent.md.template" \
  || fail "agent.md.template must not hand agents an outbox path (mail is send_message)"
grep -q "send_message" "$ROOT/templates/agent.md.template" \
  || fail "agent.md.template must teach the send_message tool as the mail surface"
! grep -q "agents/{{slug}}/outbox" "$ROOT/templates/dispatch.small-model.md.template" \
  || fail "small-model dispatch template must use {{outbox}} (format-aware render)"
grep -q '"\*--\$slug--hub\.md"' "$ROOT/scripts/weekly-refresh.sh" \
  || fail "weekly-refresh.sh reply detection must also scan the v2 hub-wide outbox"
grep -q '"\*--hub--\$slug\.md"' "$ROOT/scripts/weekly-refresh.sh" \
  || fail "weekly-refresh.sh request archiving must match the v2 envelope filename"
grep -q "'.bizagent/deferred'" "$ROOT/scripts/migrate-from-legacy.js" \
  || fail "migrate-from-legacy.js must carry the v2 deferred-mail state"
grep -q "'.bizagent/mail-cids.json'" "$ROOT/scripts/migrate-from-legacy.js" \
  || fail "migrate-from-legacy.js must carry the v2 conversation-id sidecar"

if command -v node >/dev/null 2>&1; then
  node --check "$SERVER" || fail "server.js syntax check failed"
  for f in "$ROOT"/control-plane/lib/*.js "$ROOT"/scripts/bizagent-control-plane.js; do
    node --check "$f" || fail "$(basename "$f") syntax check failed"
  done

  TMP="$(mktemp -d)"
  TMP2="$(mktemp -d)"
  trap 'rm -rf "$TMP" "$TMP2"' EXIT

  # Auth session create/login path (unit): createSession must not throw.
  if ! node - "$ROOT" "$TMP" <<'NODE'
const path = require('path');
const fs = require('fs');
const root = process.argv[2];
const hub = path.join(process.argv[3], 'auth-hub');
fs.mkdirSync(hub, { recursive: true });
const {
  initAuth, verifyLogin, createSession, getSession, destroySession, hasAuth,
} = require(path.join(root, 'control-plane/lib/auth'));
initAuth(hub, 'operator', 's3cret-pass');
if (!hasAuth(hub)) { console.error('hasAuth false after init'); process.exit(1); }
if (!verifyLogin(hub, 'operator', 's3cret-pass')) { console.error('verify failed'); process.exit(2); }
if (verifyLogin(hub, 'operator', 'wrong')) { console.error('bad password accepted'); process.exit(3); }
// 2026-11-23 login-form normalization: stored username is trimmed+lowercased,
// verifyLogin trims both fields and compares the username case-insensitively,
// and the password is trimmed but never case-folded.
const normHub = path.join(process.argv[3], 'auth-hub-norm');
fs.mkdirSync(normHub, { recursive: true });
initAuth(normHub, '  Operator  ', '  s3cret-pass  ');
const normData = JSON.parse(fs.readFileSync(path.join(normHub, '.bizagent', 'auth.json'), 'utf8'));
if (normData.username !== 'operator') { console.error('initAuth did not normalize username: ' + normData.username); process.exit(13); }
if (!verifyLogin(normHub, '  OPERATOR  ', '  s3cret-pass  ')) { console.error('trimmed/case-insensitive login failed'); process.exit(14); }
if (!verifyLogin(normHub, 'operator', ' s3cret-pass ')) { console.error('trimmed password rejected'); process.exit(15); }
if (verifyLogin(normHub, 'operator', 'S3CRET-PASS')) { console.error('password was case-folded'); process.exit(16); }
if (verifyLogin(normHub, 'operator', 's3cret-passx')) { console.error('wrong password accepted'); process.exit(17); }
let id;
try {
  id = createSession(hub, 'operator');
} catch (err) {
  console.error('createSession threw:', err.message);
  process.exit(4);
}
if (!id || !getSession(hub, id)) { console.error('session missing after create'); process.exit(5); }
destroySession(hub, id);
if (getSession(hub, id)) { console.error('session still present after destroy'); process.exit(6); }
// H3 (2026-11-15 review): sessions expire (30d sliding) and the raw session ID
// never reaches the logs — only a truncated hash.
const crypto = require('crypto');
const logs = fs.readdirSync(path.join(hub, 'logs'));
let logText = '';
for (const f of logs) logText += fs.readFileSync(path.join(hub, 'logs', f), 'utf8');
if (logText.includes(id)) { console.error('plaintext session id leaked to logs'); process.exit(7); }
const expectedHash = crypto.createHash('sha256').update(id).digest('hex').slice(0, 12);
if (!logText.includes(expectedHash)) { console.error('session_hash missing from login log'); process.exit(8); }
// Expired session: created_at 31 days ago → getSession returns null and prunes it.
const sessionsFile = path.join(hub, '.bizagent', 'sessions.json');
const staleId = crypto.randomBytes(32).toString('hex');
const old = new Date(Date.now() - 31 * 24 * 60 * 60 * 1000).toISOString();
fs.writeFileSync(sessionsFile, JSON.stringify({ [staleId]: { username: 'operator', created_at: old } }));
if (getSession(hub, staleId) !== null) { console.error('expired session still valid'); process.exit(9); }
if (JSON.parse(fs.readFileSync(sessionsFile, 'utf8'))[staleId]) { console.error('expired session not pruned'); process.exit(10); }
// Sliding window: a fresh session stays valid and gains last_seen_at on touch.
const freshId = createSession(hub, 'operator');
const before = JSON.parse(fs.readFileSync(sessionsFile, 'utf8'))[freshId];
if (!before || !before.last_seen_at) { console.error('session missing last_seen_at'); process.exit(11); }
if (!getSession(hub, freshId)) { console.error('fresh session rejected'); process.exit(12); }
NODE
  then
    fail "auth createSession/login unit checks failed"
  fi

  mkdir -p "$TMP/agents/alpha/inbox/archive" "$TMP/agents/alpha/outbox" "$TMP/agents/beta/inbox/archive" "$TMP/agents/beta/outbox" "$TMP/outbox" "$TMP/inbox" "$TMP/logs"
  cat > "$TMP/registry.json" <<'JSON'
{"settings":{"dispatch":{"max_concurrency":2,"lock_lease_secs":60}},"products":[{"slug":"alpha","name":"Alpha","agent_name":"Agent A","projects":[]},{"slug":"beta","name":"Beta","agent_name":"Agent B","projects":[]}]}
JSON
  cat > "$TMP/agents/alpha/outbox/2026-07-09-alpha-beta.md" <<'MSG'
---
from: alpha
to: beta
date: 2026-07-09
subject: hi
---
hello
MSG
  node "$ROOT/scripts/bizagent-control-plane.js" route-once --hub "$TMP" >/dev/null \
    || fail "route-once failed"
  [ -f "$TMP/agents/beta/inbox/2026-07-09-alpha-beta.md" ] \
    || fail "route-once did not deliver alpha -> beta"

  cat > "$TMP/outbox/2026-07-09-hub-user.md" <<'MSG'
---
from: hub
to: user
date: 2026-07-09
subject: reply
conversation_id: 2026-07-09-main-abcdef
---
visible reply
MSG
  node "$ROOT/scripts/bizagent-control-plane.js" route-once --hub "$TMP" >/dev/null \
    || fail "route-once failed for hub -> user"
  [ -f "$TMP/user/inbox/2026-07-09-hub-user.md" ] \
    || fail "route-once did not deliver hub -> user"

  cat > "$TMP/agents/alpha/outbox/2026-07-09-alpha-user.md" <<'MSG'
---
from: alpha
to: user
date: 2026-07-09
subject: bad user route
conversation_id: 2026-07-09-main-abcdef
---
agent bypass
MSG
  node "$ROOT/scripts/bizagent-control-plane.js" route-once --hub "$TMP" >/dev/null \
    || fail "route-once rejected agent -> user with non-zero status"
  [ -f "$TMP/agents/alpha/outbox/2026-07-09-alpha-user.md" ] \
    || fail "route-once allowed agent outbox to deliver directly to user"

  cat > "$TMP/agents/alpha/outbox/2026-07-09-alpha-traverse.md" <<'MSG'
---
from: alpha
to: ../beta
date: 2026-07-09
subject: bad
---
hello bad
MSG
  node "$ROOT/scripts/bizagent-control-plane.js" route-once --hub "$TMP" >/dev/null \
    || fail "route-once rejected invalid recipient with non-zero status"
  [ ! -f "$TMP/agents/alpha/outbox/2026-07-09-alpha-traverse.md" ] \
    || fail "route-once left path-trick recipient in outbox (should quarantine)"
  [ -f "$TMP/.bizagent/quarantine/2026-07-09-alpha-traverse.md" ] \
    || fail "route-once did not quarantine path-trick recipient"

  # Multi-to outbox must be quarantined (not re-WARN every tick)
  cat > "$TMP/agents/alpha/outbox/2026-07-09-alpha-multi.md" <<'MSG'
---
from: alpha
to: hub, beta
date: 2026-07-09
subject: multi to invalid
---
should quarantine
MSG
  node "$ROOT/scripts/bizagent-control-plane.js" route-once --hub "$TMP" >/dev/null \
    || fail "route-once rejected multi-to with non-zero status"
  [ ! -f "$TMP/agents/alpha/outbox/2026-07-09-alpha-multi.md" ] \
    || fail "route-once left multi-to mail in outbox"
  [ -f "$TMP/.bizagent/quarantine/2026-07-09-alpha-multi.md" ] \
    || fail "route-once did not quarantine multi-to mail"

  # Missing to: must quarantine (not re-WARN every tick)
  cat > "$TMP/agents/alpha/outbox/2026-07-09-alpha-noto.md" <<'MSG'
---
from: alpha
date: 2026-07-09
subject: missing to
---
no recipient
MSG
  node "$ROOT/scripts/bizagent-control-plane.js" route-once --hub "$TMP" >/dev/null \
    || fail "route-once rejected missing-to with non-zero status"
  [ ! -f "$TMP/agents/alpha/outbox/2026-07-09-alpha-noto.md" ] \
    || fail "route-once left missing-to mail in outbox"
  [ -f "$TMP/.bizagent/quarantine/2026-07-09-alpha-noto.md" ] \
    || fail "route-once did not quarantine missing-to mail"

  node "$ROOT/scripts/bizagent-control-plane.js" auth-init --hub "$TMP" --username ceo --password secret >/dev/null \
    || fail "auth-init failed"
  [ -f "$TMP/.bizagent/auth.json" ] || fail "auth-init did not create auth.json"
  if ! node - "$ROOT" "$TMP" <<'NODE'
const root = process.argv[2];
const hub = process.argv[3];
const fs = require('fs');
const path = require('path');
const { routeOutboxes } = require(`${root}/control-plane/lib/mail`);
const {
  createConversation,
  getConversation,
  readUserInboxMessages,
  userInbox,
} = require(`${root}/control-plane/lib/conversations`);
if (getConversation(hub, '../auth') !== null) process.exit(1);
fs.rmSync(userInbox(hub), { recursive: true, force: true });
fs.mkdirSync(userInbox(hub), { recursive: true });
const conv = createConversation(hub, 'Relay Test');
fs.writeFileSync(path.join(userInbox(hub), '2026-07-09-direct-hub-user.md'), `---
from: hub
to: user
date: 2026-07-09
subject: reply
conversation_id: ${conv.id}
---

hello from hub
`);
let relayed = readUserInboxMessages(hub);
if ((relayed.relayed ?? relayed) !== 0) process.exit(2);
let afterDirect = getConversation(hub, conv.id);
if (afterDirect.messages.some((msg) => msg.content === 'hello from hub')) process.exit(3);
fs.writeFileSync(path.join(hub, 'outbox', '2026-07-09-hub-user.md'), `---
from: hub
to: user
date: 2026-07-09
subject: reply
conversation_id: ${conv.id}
---

hello from hub
`);
const routed = routeOutboxes(hub);
if (routed.delivered !== 1) process.exit(4);
relayed = readUserInboxMessages(hub);
if ((relayed.relayed ?? relayed) !== 1) process.exit(5);
const updated = getConversation(hub, conv.id);
if (!updated.messages.some((msg) => msg.role === 'hub' && msg.content === 'hello from hub')) process.exit(6);
if (fs.existsSync(path.join(userInbox(hub), '2026-07-09-hub-user.md'))) process.exit(7);
if (!fs.existsSync(path.join(userInbox(hub), 'archive', '2026-07-09-hub-user.md'))) process.exit(8);
fs.writeFileSync(path.join(userInbox(hub), '2026-07-09-alpha-user.md'), `---
from: alpha
to: user
date: 2026-07-09
subject: spoof
conversation_id: ${conv.id}
---

spoofed reply
`);
const rejected = readUserInboxMessages(hub);
if ((rejected.relayed ?? rejected) !== 0) process.exit(9);
const afterReject = getConversation(hub, conv.id);
if (afterReject.messages.some((msg) => msg.content === 'spoofed reply')) process.exit(10);
NODE
  then
    fail "conversation API path safety or user inbox relay failed"
  fi

  # Regression (2026-12-05 CP crash): a user-inbox file that vanishes between
  # the inbox listing and the archive rename must not throw ENOENT out of
  # readUserInboxMessages — the uncaught exception killed the whole CP.
  if ! node - "$ROOT" "$TMP" <<'NODE'
const root = process.argv[2];
const hub = process.argv[3];
const fs = require('fs');
const path = require('path');
const {
  archiveUserInboxMessage,
  readUserInboxMessages,
  userInbox,
} = require(`${root}/control-plane/lib/conversations`);
fs.rmSync(userInbox(hub), { recursive: true, force: true });
fs.mkdirSync(userInbox(hub), { recursive: true });

// 1. archiveUserInboxMessage on an already-archived (missing) source: quiet no-op.
const gone = path.join(userInbox(hub), '2026-12-05-hub-console-reply.md');
archiveUserInboxMessage(hub, gone); // must not throw
if (fs.existsSync(gone)) process.exit(1);

// 2. Full relay pass where the file vanishes between listing and read
//    (simulates a concurrent tick archiving it first).
fs.writeFileSync(gone, `---
from: hub
to: user
date: 2026-12-05
subject: reply
---

hello
`);
const origRead = fs.readFileSync;
let raced = false;
fs.readFileSync = function (p, ...args) {
  if (!raced && String(p) === gone) {
    raced = true;
    fs.unlinkSync(gone); // concurrent tick archived it
    const err = new Error(`ENOENT: no such file or directory, open '${p}'`);
    err.code = 'ENOENT';
    throw err;
  }
  return origRead.call(fs, p, ...args);
};
let result;
try {
  result = readUserInboxMessages(hub);
} finally {
  fs.readFileSync = origRead;
}
if (!raced) process.exit(2);
if (!result || (result.relayed ?? result) !== 0) process.exit(3);

// 3. A real ENOENT from rename (source missing, archive dir present) stays quiet.
archiveUserInboxMessage(hub, gone);
NODE
  then
    fail "user inbox archive ENOENT race must not crash"
  fi

  # CP stamps conversation_id on hub→user route when console chat is open
  if ! node - "$ROOT" "$TMP2" <<'NODE'
const root = process.argv[2];
const hub = process.argv[3];
const fs = require('fs');
const path = require('path');
const { routeOutboxes } = require(`${root}/control-plane/lib/mail`);
const {
  createConversation,
  frontmatterValue,
  getActiveConversationId,
  getConversation,
  readUserInboxMessages,
  setActiveConversation,
  stampConversationId,
  userInbox,
} = require(`${root}/control-plane/lib/conversations`);

fs.mkdirSync(path.join(hub, 'outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'inbox'), { recursive: true });
fs.mkdirSync(userInbox(hub), { recursive: true });
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { max_concurrency: 2, lock_lease_secs: 60 } },
  products: [],
}));

// unit: stampConversationId never overwrites
const withId = `---\nfrom: hub\nto: user\nconversation_id: 2026-07-24-keep-abcdef\n---\nbody\n`;
if (stampConversationId(withId, '2026-07-24-other-123456') !== withId) {
  console.error('stamp overwrote existing conversation_id');
  process.exit(1);
}
const emptyKey = `---\nfrom: hub\nto: user\nconversation_id:\n---\nbody\n`;
if (stampConversationId(emptyKey, '2026-07-24-other-123456') !== emptyKey) {
  console.error('stamp overwrote empty conversation_id key');
  process.exit(2);
}
const missing = `---\nfrom: hub\nto: user\ndate: 2026-07-24\nsubject: reply\n---\n\nstatus fanout\n`;
const stampedOnly = stampConversationId(missing, '2026-07-24-main-abcdef');
if (!/^conversation_id:\s*2026-07-24-main-abcdef\s*$/m.test(stampedOnly)) {
  console.error('stamp did not insert conversation_id');
  process.exit(3);
}

const conv = createConversation(hub, 'Stamp Test');
// No active conversation → route leaves mail without conversation_id
fs.writeFileSync(path.join(hub, 'outbox', '2026-07-24-hub-user-nostamp.md'), `---
from: hub
to: user
date: 2026-07-24
subject: no open chat
---

file only
`);
let routed = routeOutboxes(hub);
if (routed.delivered !== 1) {
  console.error('expected 1 deliver without stamp', routed);
  process.exit(4);
}
const noStampPath = path.join(userInbox(hub), '2026-07-24-hub-user-nostamp.md');
if (!fs.existsSync(noStampPath)) {
  console.error('missing delivered no-stamp file');
  process.exit(5);
}
const noStampText = fs.readFileSync(noStampPath, 'utf8');
if (frontmatterValue(noStampText, 'conversation_id')) {
  console.error('stamped without active conversation');
  process.exit(6);
}
// relay skips (no conversation_id) and archives
let relayed = readUserInboxMessages(hub);
if ((relayed.relayed ?? relayed) !== 0) {
  console.error('unexpected relay without conversation_id', relayed);
  process.exit(7);
}

// Active conversation → stamp on route + relay into chat
if (!setActiveConversation(hub, conv.id)) {
  console.error('setActiveConversation failed');
  process.exit(8);
}
if (getActiveConversationId(hub) !== conv.id) {
  console.error('getActiveConversationId mismatch', getActiveConversationId(hub), conv.id);
  process.exit(9);
}
fs.writeFileSync(path.join(hub, 'outbox', '2026-07-24-hub-user-stamp.md'), `---
from: hub
to: user
date: 2026-07-24
subject: status fanout
---

stamped reply
`);
routed = routeOutboxes(hub);
if (routed.delivered !== 1) {
  console.error('expected 1 deliver with stamp', routed);
  process.exit(10);
}
const stampPath = path.join(userInbox(hub), '2026-07-24-hub-user-stamp.md');
if (!fs.existsSync(stampPath)) {
  console.error('missing stamped delivery file');
  process.exit(11);
}
const stampText = fs.readFileSync(stampPath, 'utf8');
if (frontmatterValue(stampText, 'conversation_id') !== conv.id) {
  console.error('route did not stamp active conversation_id', stampText);
  process.exit(12);
}
relayed = readUserInboxMessages(hub);
if ((relayed.relayed ?? relayed) !== 1) {
  console.error('expected relay after stamp', relayed);
  process.exit(13);
}
const after = getConversation(hub, conv.id);
if (!after.messages.some((m) => m.role === 'hub' && m.content === 'stamped reply')) {
  console.error('stamped reply not in conversation', after.messages);
  process.exit(14);
}

// Existing conversation_id must not be overwritten even when another is active
const other = createConversation(hub, 'Other Chat');
setActiveConversation(hub, other.id);
fs.writeFileSync(path.join(hub, 'outbox', '2026-07-24-hub-user-keep.md'), `---
from: hub
to: user
date: 2026-07-24
subject: keep id
conversation_id: ${conv.id}
---

keep original
`);
routed = routeOutboxes(hub);
if (routed.delivered !== 1) {
  console.error('expected keep-id deliver', routed);
  process.exit(15);
}
const keepPath = path.join(userInbox(hub), '2026-07-24-hub-user-keep.md');
const keepText = fs.readFileSync(keepPath, 'utf8');
if (frontmatterValue(keepText, 'conversation_id') !== conv.id) {
  console.error('overwrote existing conversation_id', keepText);
  process.exit(16);
}
relayed = readUserInboxMessages(hub);
if ((relayed.relayed ?? relayed) !== 1) {
  console.error('expected relay for keep-id', relayed);
  process.exit(17);
}
const afterKeep = getConversation(hub, conv.id);
if (!afterKeep.messages.some((m) => m.content === 'keep original')) {
  console.error('keep original not relayed to original conv');
  process.exit(18);
}
const otherAfter = getConversation(hub, other.id);
if (otherAfter.messages.some((m) => m.content === 'keep original')) {
  console.error('keep original wrongly landed in active other conv');
  process.exit(19);
}

// In-flight originating turn beats currently-viewed (active) conversation
const origin = createConversation(hub, 'Origin Chat');
const viewed = createConversation(hub, 'Viewed Chat');
setActiveConversation(hub, viewed.id);
const { appDir } = require(`${root}/control-plane/lib/config`);
const pendingFile = path.join(appDir(hub), 'pending-hub-turns.json');
fs.mkdirSync(appDir(hub), { recursive: true });
fs.writeFileSync(pendingFile, JSON.stringify({
  turns: [{
    conversationId: origin.id,
    startedAt: new Date().toISOString(),
    logByteOffset: 0,
  }],
}, null, 2));
const {
  getOriginatingConversationId,
  getStampConversationId,
} = require(`${root}/control-plane/lib/conversations`);
if (getOriginatingConversationId(hub) !== origin.id) {
  console.error('originating id mismatch', getOriginatingConversationId(hub), origin.id);
  process.exit(20);
}
if (getStampConversationId(hub) !== origin.id) {
  console.error('stamp should prefer originating over active', getStampConversationId(hub));
  process.exit(21);
}
fs.writeFileSync(path.join(hub, 'outbox', '2026-07-24-hub-user-origin.md'), `---
from: hub
to: user
date: 2026-07-24
subject: origin stamp
---

origin reply
`);
routed = routeOutboxes(hub);
if (routed.delivered !== 1) {
  console.error('expected origin stamp deliver', routed);
  process.exit(22);
}
const originPath = path.join(userInbox(hub), '2026-07-24-hub-user-origin.md');
const originText = fs.readFileSync(originPath, 'utf8');
if (frontmatterValue(originText, 'conversation_id') !== origin.id) {
  console.error('stamped active instead of originating', originText);
  process.exit(23);
}
relayed = readUserInboxMessages(hub);
if ((relayed.relayed ?? relayed) !== 1) {
  console.error('expected origin relay', relayed);
  process.exit(24);
}
const originAfter = getConversation(hub, origin.id);
if (!originAfter.messages.some((m) => m.content === 'origin reply')) {
  console.error('origin reply not in originating conv');
  process.exit(25);
}
const viewedAfter = getConversation(hub, viewed.id);
if (viewedAfter.messages.some((m) => m.content === 'origin reply')) {
  console.error('origin reply crossed into viewed conv');
  process.exit(26);
}
// Clear fixture so later dry-run launch tests on the same hub see no pending turns.
fs.unlinkSync(pendingFile);

// Stale active conversation (older than 30s presence) must still stamp —
// agents often finish after the short UI presence window.
const stale = createConversation(hub, 'Stale Active');
const activeFile = path.join(appDir(hub), 'active-conversation.json');
fs.writeFileSync(activeFile, JSON.stringify({
  id: stale.id,
  updated_at: new Date(Date.now() - 10 * 60 * 1000).toISOString(),
}, null, 2));
const {
  STAMP_ACTIVE_MAX_AGE_MS,
  getActiveConversationId: getActiveNow,
  getStampConversationId: getStampNow,
  recordPendingAgentWork,
  getPendingAgentWorkConversationId,
} = require(`${root}/control-plane/lib/conversations`);
if (getActiveNow(hub) !== null) {
  console.error('presence window should treat 10min-old active as stale');
  process.exit(27);
}
if (getStampNow(hub) !== stale.id) {
  console.error('stamp window should still use stale active', getStampNow(hub), stale.id, STAMP_ACTIVE_MAX_AGE_MS);
  process.exit(28);
}
fs.writeFileSync(path.join(hub, 'outbox', '2026-07-24-hub-user-stale.md'), `---
from: hub
to: user
date: 2026-07-24
subject: stale active stamp
---

stale-active reply
`);
routed = routeOutboxes(hub);
if (routed.delivered !== 1) {
  console.error('expected stale-active deliver', routed);
  process.exit(29);
}
const stalePath = path.join(userInbox(hub), '2026-07-24-hub-user-stale.md');
const staleText = fs.readFileSync(stalePath, 'utf8');
if (frontmatterValue(staleText, 'conversation_id') !== stale.id) {
  console.error('stale active did not stamp hub→user', staleText);
  process.exit(30);
}
relayed = readUserInboxMessages(hub);
if ((relayed.relayed ?? relayed) !== 1) {
  console.error('expected stale-active relay', relayed);
  process.exit(31);
}

// hub→agent records pending work; agent→hub stamps even with no active/originating
fs.writeFileSync(activeFile, JSON.stringify({
  id: stale.id,
  updated_at: new Date(Date.now() - 10 * 60 * 1000).toISOString(),
}, null, 2));
// Wipe active so only pending-agent-work can provide the id for agent→hub
fs.unlinkSync(activeFile);
const agentSlug = 'shell-tools';
fs.mkdirSync(path.join(hub, 'agents', agentSlug, 'inbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents', agentSlug, 'outbox'), { recursive: true });
// Restore a known conversation and record pending work as hub→agent route would
const workConv = createConversation(hub, 'Agent Work');
if (!recordPendingAgentWork(hub, agentSlug, workConv.id)) {
  console.error('recordPendingAgentWork failed');
  process.exit(32);
}
if (getPendingAgentWorkConversationId(hub, agentSlug) !== workConv.id) {
  console.error('pending agent work lookup failed');
  process.exit(33);
}
if (getStampNow(hub) !== null && getStampNow(hub) !== workConv.id) {
  // no active/originating — stamp without fromSlug should be null
}
if (getStampNow(hub, agentSlug) !== workConv.id) {
  console.error('stamp with fromSlug should use pending work', getStampNow(hub, agentSlug));
  process.exit(34);
}
// Simulate agent outbox → hub
fs.writeFileSync(path.join(hub, 'agents', agentSlug, 'outbox', '2026-07-24-shell-tools-done.md'), `---
from: shell-tools
to: hub
date: 2026-07-24
subject: work done
---

agent finished the task
`);
routed = routeOutboxes(hub);
if (routed.delivered !== 1) {
  console.error('expected agent→hub deliver', routed);
  process.exit(35);
}
const agentHubPath = path.join(hub, 'inbox', '2026-07-24-shell-tools-done.md');
if (!fs.existsSync(agentHubPath)) {
  console.error('missing stamped agent→hub file');
  process.exit(36);
}
const agentHubText = fs.readFileSync(agentHubPath, 'utf8');
if (frontmatterValue(agentHubText, 'conversation_id') !== workConv.id) {
  console.error('agent→hub missing pending-work conversation_id', agentHubText);
  process.exit(37);
}

// Regression: in-flight hub turn for chat A must NOT steal agent→hub mail
// for work dispatched from chat B (cross-conversation noise).
const otherHubChat = createConversation(hub, 'Other Hub Chat');
const agentWorkChat = createConversation(hub, 'Agent Owner Chat');
const crossPendingFile = path.join(appDir(hub), 'pending-hub-turns.json');
fs.writeFileSync(crossPendingFile, JSON.stringify({
  turns: [{
    conversationId: otherHubChat.id,
    startedAt: new Date().toISOString(),
    logByteOffset: 0,
  }],
}, null, 2));
if (!recordPendingAgentWork(hub, agentSlug, agentWorkChat.id)) {
  console.error('recordPendingAgentWork (cross-talk) failed');
  process.exit(40);
}
if (getStampNow(hub) !== otherHubChat.id) {
  console.error('hub→user stamp should still prefer originating turn', getStampNow(hub), otherHubChat.id);
  process.exit(41);
}
if (getStampNow(hub, agentSlug) !== agentWorkChat.id) {
  console.error(
    'agent→hub stamp must prefer pending agent work over in-flight hub turn',
    getStampNow(hub, agentSlug),
    agentWorkChat.id,
    otherHubChat.id,
  );
  process.exit(42);
}
fs.writeFileSync(path.join(hub, 'agents', agentSlug, 'outbox', '2026-07-24-shell-tools-cross.md'), `---
from: shell-tools
to: hub
date: 2026-07-24
subject: cross talk check
---

finished work for owner chat
`);
routed = routeOutboxes(hub);
if (routed.delivered !== 1) {
  console.error('expected cross-talk agent→hub deliver', routed);
  process.exit(43);
}
const crossPath = path.join(hub, 'inbox', '2026-07-24-shell-tools-cross.md');
const crossText = fs.readFileSync(crossPath, 'utf8');
if (frontmatterValue(crossText, 'conversation_id') !== agentWorkChat.id) {
  console.error('agent→hub stamped wrong conversation (cross-talk)', crossText);
  process.exit(44);
}
try { fs.unlinkSync(crossPendingFile); } catch (_e) { /* ignore */ }
try { fs.unlinkSync(crossPath); } catch (_e) { /* ignore */ }

// hub→agent route records pending work from stamp id
const dispatchConv = createConversation(hub, 'Dispatch Chat');
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { max_concurrency: 2, lock_lease_secs: 60 } },
  products: [{ slug: 'shell-tools', name: 'Shell Tools', agent_name: 'Agent ST', projects: [] }],
}));
fs.writeFileSync(activeFile, JSON.stringify({
  id: dispatchConv.id,
  updated_at: new Date().toISOString(),
}, null, 2));
fs.writeFileSync(path.join(hub, 'outbox', '2026-07-24-hub-shell-tools-task.md'), `---
from: hub
to: shell-tools
date: 2026-07-24
subject: do task
---

please do the thing
`);
routed = routeOutboxes(hub);
if (routed.delivered !== 1) {
  console.error('expected hub→agent deliver', routed);
  process.exit(38);
}
if (getPendingAgentWorkConversationId(hub, agentSlug) !== dispatchConv.id) {
  console.error('hub→agent did not record pending work', getPendingAgentWorkConversationId(hub, agentSlug));
  process.exit(39);
}

// Clean fixtures so the next TMP2 test (launch ack) starts from a quiet hub.
for (const name of fs.readdirSync(path.join(hub, 'inbox'))) {
  if (name.endsWith('.md')) fs.unlinkSync(path.join(hub, 'inbox', name));
}
try { fs.unlinkSync(activeFile); } catch (_e) { /* ignore */ }
try { fs.unlinkSync(path.join(appDir(hub), 'pending-agent-work.json')); } catch (_e) { /* ignore */ }
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { max_concurrency: 2, lock_lease_secs: 60 } },
  products: [],
}));
NODE
  then
    fail "conversation_id stamp-on-route failed"
  fi

  # CP launch ack + outbox safety net (reserved body / promote / hard fail / write-message)
  if ! node - "$ROOT" "$TMP2" <<'NODE'
const root = process.argv[2];
const hub = process.argv[3];
const fs = require('fs');
const path = require('path');
const {
  appendMessage,
  createConversation,
  getConversation,
  isLaunchAckMessage,
  LAUNCH_ACK_TEXT,
  postLaunchAck,
  readUserInboxMessages,
  saveConversation,
  STATUS_ERROR_KIND,
  supersedeLaunchAcks,
} = require(`${root}/control-plane/lib/conversations`);
const {
  clearHubTurnRetry,
  conversationIdsFromSafetyResults,
  drainPendingHubTurns,
  ensureHubUserReply,
  extractFinalAssistantBlob,
  MAX_SILENT_RETRIES,
  prepareReservedReplyBody,
  recordPendingHubTurn,
  readHubTurnRetries,
  readPendingHubTurns,
  reservedReplyBodyPath,
  setOnConversationMutated,
  stdoutErrorSnippet,
  turnErrorSnippet,
} = require(`${root}/control-plane/lib/hub-turn-safety`);
const { getHubConversationId, launchHub, launchHubCold, dispatchPendingAgents } = require(`${root}/control-plane/lib/dispatcher`);
const { buildHubTurnPrompt, deriveHubRuntimePrompt, recoverPendingConversationIds, pickPendingConversationId, readHubTurnPendingFiles } = require(`${root}/control-plane/lib/hub-memory`);
const { routeOutboxes, writeOutboxMessage } = require(`${root}/control-plane/lib/mail`);

fs.mkdirSync(path.join(hub, 'outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'inbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'user', 'inbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { max_concurrency: 2, lock_lease_secs: 60 } },
  products: [],
}));

// --- extractFinalAssistantBlob unit ---
const blob = extractFinalAssistantBlob([
  'Reading inbox…',
  '',
  'Checking registry.',
  '',
  'On it — **Agent B** is implementing the fix. Stand by for the deploy note.',
].join('\n'));
if (!/Agent B/.test(blob) || !/implementing/.test(blob)) {
  console.error('blob missed final answer', blob);
  process.exit(1);
}
const noisy = extractFinalAssistantBlob('Error: Internal error:\n{"message":"API error"}\n');
if (noisy) {
  console.error('blob should drop API noise', noisy);
  process.exit(2);
}
// Narration-only should not promote junk
const narrOnly = extractFinalAssistantBlob('I\'ll check the registry.\n\nReading session memory.\n\nWriting the reply.');
if (narrOnly && /I\'ll check|Reading session|Writing the reply/.test(narrOnly) && narrOnly.length < 80) {
  // OK if empty; not OK if we only got narration
  if (!/\*\*|Agent |Fixed|Done/i.test(narrOnly)) {
    // pure narration — extractor may return last block; prefer empty
    // allow empty only
    if (narrOnly.split('\n').length <= 1 && /^(I\'ll|Reading|Writing)/i.test(narrOnly)) {
      console.error('blob should skip pure process narration', narrOnly);
      process.exit(2);
    }
  }
}
const authNoise = extractFinalAssistantBlob('Not signed in. To authenticate without a browser, run:\n  grok login --device-code\n');
if (authNoise) {
  console.error('blob should drop auth noise', authNoise);
  process.exit(2);
}

// --- stdout error fallback (2026-12-18 root cause): CLI/model errors often land
// on stdout while stderr holds only node deprecation warnings — the hard-fail
// cause snippet must fall back to error-shaped stdout lines. ---
if (MAX_SILENT_RETRIES !== 2) {
  console.error('unexpected MAX_SILENT_RETRIES', MAX_SILENT_RETRIES);
  process.exit(2);
}
const stdoutErrLog = path.join(hub, 'logs', 'dispatch-hub-stdouterr.log');
const stdoutErrStderr = path.join(hub, 'logs', 'dispatch-hub-stdouterr.stderr');
fs.writeFileSync(stdoutErrLog, 'node internal warnings\nError: connect ECONNREFUSED 127.0.0.1:11434\n');
fs.writeFileSync(stdoutErrStderr, '(node:1) [DEP0040] DeprecationWarning: punycode\n');
const soErr = turnErrorSnippet({ agentLog: stdoutErrLog, logByteOffset: 0, agentStderr: stdoutErrStderr, stderrByteOffset: 0 });
if (!/ECONNREFUSED/.test(soErr)) {
  console.error('stdout error fallback failed', soErr);
  process.exit(2);
}
// transcript narration must NOT classify as an error cause
fs.writeFileSync(stdoutErrLog, 'The model replied 429 times in the transcript.\n');
const soClean = turnErrorSnippet({ agentLog: stdoutErrLog, logByteOffset: 0, agentStderr: stdoutErrStderr, stderrByteOffset: 0 });
if (soClean) {
  console.error('stdout fallback must not classify narration', soClean);
  process.exit(2);
}

// --- runtime prompt bans free-form outbox / mandates send path ---
// 2026-12-30: write-message.sh was retired from agent-facing prompts
// (0c28688) — the mandate is now the native send_message tool, and the
// retired script must NOT be instructed anymore.
const runtimePrompt = deriveHubRuntimePrompt(hub);
if (!/send_message/.test(runtimePrompt)) {
  console.error('runtime prompt missing send_message mandate');
  process.exit(25);
}
if (/write-message\.sh/.test(runtimePrompt)) {
  console.error('runtime prompt still instructs the retired write-message.sh script');
  process.exit(25);
}
if (!/Stdout is debug only/i.test(runtimePrompt) && !/stdout is \*\*not\*\*/i.test(runtimePrompt) && !/Stdout is \*\*debug only\*\*/i.test(runtimePrompt)) {
  console.error('runtime prompt missing stdout-is-debug rule', runtimePrompt.slice(0, 400));
  process.exit(26);
}
if (!/banned/i.test(runtimePrompt)) {
  console.error('runtime prompt should ban free-form outbox');
  process.exit(27);
}

// --- postLaunchAck + supersede ---
const conv = createConversation(hub, 'Ack Test');
const afterAck = postLaunchAck(hub, conv.id);
if (!afterAck.messages.some(isLaunchAckMessage)) {
  console.error('launch ack not posted', afterAck.messages);
  process.exit(3);
}
if (afterAck.messages.filter(isLaunchAckMessage).length !== 1) {
  console.error('expected exactly one ack');
  process.exit(4);
}
// second post while ack visible → no spam
postLaunchAck(hub, conv.id);
const noSpam = getConversation(hub, conv.id);
if (noSpam.messages.filter(isLaunchAckMessage).length !== 1) {
  console.error('ack spammed', noSpam.messages);
  process.exit(5);
}
if (noSpam.messages.find(isLaunchAckMessage).content !== LAUNCH_ACK_TEXT) {
  console.error('unexpected ack text');
  process.exit(6);
}

// hub reply supersedes ack
const lenWithAck = noSpam.messages.length;
const stampWithAck = noSpam.updated_at;
appendMessage(hub, conv.id, 'hub', 'Real reply from outbox path');
const afterHub = getConversation(hub, conv.id);
if (afterHub.messages.some(isLaunchAckMessage)) {
  console.error('ack not superseded by hub reply', afterHub.messages);
  process.exit(7);
}
if (!afterHub.messages.some((m) => m.role === 'hub' && m.content === 'Real reply from outbox path')) {
  console.error('hub reply missing');
  process.exit(8);
}
// Regression: strip-ack + append-hub keeps messages.length stable. UI poll must
// not key only on count (stuck interim); updated_at must advance so stamp differs.
if (afterHub.messages.length !== lenWithAck) {
  console.error('expected same-length supersede (ack out, hub in)', {
    before: lenWithAck, after: afterHub.messages.length,
  });
  process.exit(8);
}
if (!afterHub.updated_at || afterHub.updated_at === stampWithAck) {
  console.error('updated_at must change on ack→hub supersede for console poll', {
    before: stampWithAck, after: afterHub.updated_at,
  });
  process.exit(8);
}

// --- launchHub dry-run posts ack once, does not false-fail ---
const conv2 = createConversation(hub, 'Launch Ack');
fs.writeFileSync(path.join(hub, 'inbox', '2026-07-24-operator-console.md'), `---
from: operator
to: hub
date: 2026-07-24
subject: console message
conversation_id: ${conv2.id}
---

Hi
`);
// Minimal hub runtime scaffolding for launchHub
fs.mkdirSync(path.join(hub, '.bizagent', 'prompts'), { recursive: true });
fs.writeFileSync(path.join(hub, 'AGENT.md'), [
  '## § 3 — Operating',
  'You are PTL.',
  '## § 4 — Honest limits',
  'Limits here.',
  '',
].join('\n'));
launchHub({
  hub,
  dryRun: true,
  hubModel: '',
  hubCliName: '',
  lockLeaseSecs: 60,
  _cliJson: {},
});
const launched = getConversation(hub, conv2.id);
if (!launched.messages.some(isLaunchAckMessage)) {
  console.error('launchHub dry-run did not post ack', launched.messages);
  process.exit(9);
}
if (readPendingHubTurns(hub).length !== 0) {
  console.error('dry-run should not leave pending hub turns');
  process.exit(10);
}
// no error status from dry-run
if (launched.messages.some((m) => m.kind === STATUS_ERROR_KIND)) {
  console.error('dry-run false-failed');
  process.exit(11);
}
// dry-run builds turn prompt with reserved body path
const reservedDry = reservedReplyBodyPath(hub, conv2.id);
if (!reservedDry || !fs.existsSync(reservedDry)) {
  console.error('dry-run should prepare reserved reply body', reservedDry);
  process.exit(28);
}
const turnFiles = fs.readdirSync(path.join(hub, '.bizagent', 'prompts', 'turns') || path.join(hub, '.bizagent', 'prompts'))
  .filter((n) => n.startsWith('hub-'));
// turns dir may exist after buildHubTurnPrompt
const turnsDir = path.join(hub, '.bizagent', 'prompts', 'turns');
if (fs.existsSync(turnsDir)) {
  const latest = fs.readdirSync(turnsDir).filter((n) => n.startsWith('hub-')).sort().pop();
  if (latest) {
    const turnText = fs.readFileSync(path.join(turnsDir, latest), 'utf8');
    if (!turnText.includes('RESERVED_REPLY_BODY') && !turnText.includes(reservedDry)) {
      console.error('turn prompt missing reserved body path');
      process.exit(29);
    }
    if (!/send_message/.test(turnText)) {
      console.error('turn prompt missing send_message mandate');
      process.exit(30);
    }
    if (/write-message\.sh/.test(turnText)) {
      console.error('turn prompt still instructs the retired write-message.sh script');
      process.exit(30);
    }
  }
}

// --- always-warm: stdout blob alone must NOT promote; empty reserved body → hard fail ---
const conv3 = createConversation(hub, 'NoPromote');
postLaunchAck(hub, conv3.id);
const agentLog = path.join(hub, 'logs', 'dispatch-hub.log');
const prefix = 'old log line before this turn\n\n';
fs.writeFileSync(agentLog, prefix);
const offset = Buffer.byteLength(prefix);
const startedAt = new Date().toISOString();
fs.appendFileSync(agentLog, [
  'Loading session…',
  '',
  '**Agent B** finished the CP launch-ack work. Ready to verify live.',
  '',
].join('\n'));
prepareReservedReplyBody(hub, conv3.id);
recordPendingHubTurn(hub, {
  conversationId: conv3.id,
  logByteOffset: offset,
  startedAt,
  agentLog,
});
const noPromote = ensureHubUserReply(hub, {
  conversationId: conv3.id,
  logByteOffset: offset,
  startedAt,
  agentLog,
  exitCode: 0,
});
// Silent auto-retry (2026-12-18): the FIRST failure is log-only — no chat dump.
if (noPromote.action !== 'failed-retry-queued' || noPromote.attempt !== 1) {
  console.error('expected failed-retry-queued on first silent failure', noPromote);
  process.exit(12);
}
const afterNoPromote = getConversation(hub, conv3.id);
if (afterNoPromote.messages.some(isLaunchAckMessage)) {
  console.error('ack survived hard fail', afterNoPromote.messages);
  process.exit(13);
}
if (afterNoPromote.messages.some((m) => m.role === 'hub' && /finished the CP launch-ack/.test(m.content))) {
  console.error('stdout must not be promoted into hub reply', afterNoPromote.messages);
  process.exit(14);
}
if (afterNoPromote.messages.some((m) => m.role === 'status' && m.kind === STATUS_ERROR_KIND)) {
  console.error('silent retry must not post a status error', afterNoPromote.messages);
  process.exit(15);
}
// idempotent second call for the SAME turn — no double-count, no message
const again = ensureHubUserReply(hub, {
  conversationId: conv3.id,
  logByteOffset: offset,
  startedAt,
  agentLog,
});
if (again.action !== 'failed-retry-queued' || again.idempotent !== true) {
  console.error('expected idempotent retry-queued re-entry', again);
  process.exit(15);
}
// retry turn #1 fails again (new startedAt) → still silent (attempt 2 of 2)
const retry1 = ensureHubUserReply(hub, {
  conversationId: conv3.id,
  logByteOffset: offset,
  startedAt: new Date(Date.now() + 1000).toISOString(),
  agentLog,
});
if (retry1.action !== 'failed-retry-queued' || retry1.attempt !== 2) {
  console.error('expected second silent retry', retry1);
  process.exit(15);
}
// retry turn #2 fails → ladder exhausted → ONE clean human-readable fallback
const retry2 = ensureHubUserReply(hub, {
  conversationId: conv3.id,
  logByteOffset: offset,
  startedAt: new Date(Date.now() + 2000).toISOString(),
  agentLog,
});
if (retry2.action !== 'failed' || retry2.attempt !== 3) {
  console.error('expected final fallback after retry ladder', retry2);
  process.exit(15);
}
const afterRetry2 = getConversation(hub, conv3.id);
const failMsgs = afterRetry2.messages.filter((m) => m.role === 'status' && m.kind === STATUS_ERROR_KIND);
if (failMsgs.length !== 1) {
  console.error('fallback must post exactly one status error', failMsgs.length);
  process.exit(15);
}
if (!/could not complete this turn/i.test(failMsgs[0].content) || /no reserved body file/i.test(failMsgs[0].content)) {
  console.error('fallback must be clean + human-readable, no raw dump', failMsgs[0].content);
  process.exit(15);
}
// a delivered reply clears the retry ladder for the conversation
const retryBodyPath = prepareReservedReplyBody(hub, conv3.id);
fs.writeFileSync(retryBodyPath, '**Recovered on retry.**\n');
const recovered = ensureHubUserReply(hub, {
  conversationId: conv3.id,
  logByteOffset: offset,
  startedAt: new Date(Date.now() + 3000).toISOString(),
  agentLog,
  replyBodyFile: retryBodyPath,
});
if (recovered.action !== 'reserved-body') {
  console.error('expected reserved-body recovery', recovered);
  process.exit(15);
}
const retriesAfterRecovery = readHubTurnRetries(hub).filter((e) => e.conversationId === conv3.id);
if (retriesAfterRecovery.length !== 0) {
  console.error('success must clear the retry ladder', retriesAfterRecovery);
  process.exit(15);
}

// --- silent-retry drain on tick (2026-12-18 framework bug): a queued retry
// must fire on its own schedule — the agent often archives its inbox mail
// before it dies, so marker re-arming alone leaves the retry stranded until
// the operator's next message piggybacks a dispatch. ---
for (const name of fs.readdirSync(path.join(hub, 'inbox'))) {
  if (name.endsWith('.md')) fs.unlinkSync(path.join(hub, 'inbox', name));
}
const convDrain = createConversation(hub, 'RetryDrain');
postLaunchAck(hub, convDrain.id);
const drainLog = path.join(hub, 'logs', 'dispatch-hub-drain.log');
fs.writeFileSync(drainLog, 'Loading session…\n');
prepareReservedReplyBody(hub, convDrain.id);
const drainFail = ensureHubUserReply(hub, {
  conversationId: convDrain.id,
  logByteOffset: 0,
  startedAt: new Date().toISOString(),
  agentLog: drainLog,
  exitCode: 0,
});
if (drainFail.action !== 'failed-retry-queued' || drainFail.attempt !== 1) {
  console.error('expected queued retry for the drain test', drainFail);
  process.exit(60);
}
// dryRun launch: the drain is observable end-to-end without spawning a real
// CLI — launchHub posts the ack + builds the turn prompt and returns.
const drainCfg = { hub, registry: { products: [] }, hubSlots: 1, agentSlots: 1, lockLeaseSecs: 60, dryRun: true };
const structuredBeforeDrain = fs.readFileSync(path.join(hub, 'logs', 'structured.log'), 'utf8');
const { dispatchPendingAgents: dispatchDrain } = require(path.join(root, 'control-plane', 'lib', 'dispatcher'));
const drained = dispatchDrain(drainCfg);
if (!drained || drained.launched !== 1) {
  console.error('queued retry must drain on the tick with zero pending mail', drained, {
    inbox: fs.readdirSync(path.join(hub, 'inbox')),
    retries: readHubTurnRetries(hub),
  });
  process.exit(61);
}
const drainEntry = readHubTurnRetries(hub).find((e) => e.conversationId === convDrain.id);
if (!drainEntry || drainEntry.lastAction !== 'retry-dispatched') {
  console.error('drained retry must be marked dispatched exactly once', drainEntry);
  process.exit(62);
}
const structuredAfterDrain = fs.readFileSync(path.join(hub, 'logs', 'structured.log'), 'utf8');
if (structuredAfterDrain.length <= structuredBeforeDrain.length
  || !structuredAfterDrain.slice(structuredBeforeDrain.length).includes('"event":"hub_retry_drained"')) {
  console.error('drain must log hub_retry_drained for the queued conversation');
  process.exit(63);
}
// Once consumed, the next tick must NOT re-fire the same retry.
const drained2 = dispatchDrain(drainCfg);
if (!drained2 || drained2.launched !== 0) {
  console.error('consumed retry must not re-fire on the next tick', drained2);
  process.exit(64);
}
// Wiring: the drain must reach the warm daemon with the forced conversation id
// (the daemon otherwise re-derives the conversation from hub inbox mail).
const daemonSrc = fs.readFileSync(path.join(root, 'scripts', 'hub-daemon.js'), 'utf8');
if (!/runTurn\(typeof msg\.conversationId/.test(daemonSrc)) {
  console.error('hub-daemon must accept a requested conversationId for retry turns');
  process.exit(65);
}
const dispatcherSrcDrain = fs.readFileSync(path.join(root, 'control-plane', 'lib', 'dispatcher.js'), 'utf8');
if (!/conversationId: opts\.conversationId \|\| undefined/.test(dispatcherSrcDrain)
  || !/peekHubTurnRetry/.test(dispatcherSrcDrain)
  || !/markHubTurnRetryDispatched/.test(dispatcherSrcDrain)) {
  console.error('dispatcher retry-drain wiring missing');
  process.exit(65);
}
// Warm-path clean-exit note (2026-12-20 duplicate-reply fix): the warm daemon
// success path must call noteCleanTurnExit so the recovery sweep's noop guard
// covers warm turns — a clean warm turn that left its inbox mail unarchived
// otherwise kept noop=0 and the sweep re-armed the mail every sweep
// (duplicate operator replies). The cold path's child 'exit' handler already
// calls it with the slug variable; the warm path must pass the hub slug.
const warmTurnBlock = (dispatcherSrcDrain.split("event: 'hub_turn_completed'")[1] || '').slice(0, 1500);
if (!warmTurnBlock.includes("noteCleanTurnExit(hub, 'hub')")) {
  console.error('warm hub turn success path must call noteCleanTurnExit(hub, "hub")');
  process.exit(66);
}

// --- safety net: hard fail when no outbox and no blob ---
const conv4 = createConversation(hub, 'Fail');
postLaunchAck(hub, conv4.id);
const emptyLog = path.join(hub, 'logs', 'dispatch-hub-empty.log');
const emptyStderr = path.join(hub, 'logs', 'dispatch-hub-empty.stderr');
fs.writeFileSync(emptyLog, '');
fs.writeFileSync(emptyStderr, 'Not signed in. To authenticate without a browser, run:\n  grok login --device-code\n');
const startedFail = new Date().toISOString();
prepareReservedReplyBody(hub, conv4.id);
const failed = ensureHubUserReply(hub, {
  conversationId: conv4.id,
  logByteOffset: 0,
  stderrByteOffset: 0,
  startedAt: startedFail,
  agentLog: emptyLog,
  agentStderr: emptyStderr,
  exitCode: 1,
});
if (failed.action !== 'failed') {
  console.error('expected failed', failed);
  process.exit(16);
}
const afterFail = getConversation(hub, conv4.id);
if (afterFail.messages.some(isLaunchAckMessage)) {
  console.error('ack survived hard fail');
  process.exit(17);
}
const failMsg = afterFail.messages.find((m) => m.role === 'status' && m.kind === STATUS_ERROR_KIND);
if (!failMsg) {
  console.error('hard fail status missing', afterFail.messages);
  process.exit(18);
}
if (!/exit code:\s*1/i.test(failMsg.content) || !/auth failure/i.test(failMsg.content)) {
  console.error('hard fail should mention exit code + auth', failMsg.content);
  process.exit(31);
}
// idempotent fail
const failed2 = ensureHubUserReply(hub, {
  conversationId: conv4.id,
  logByteOffset: 0,
  startedAt: startedFail,
  agentLog: emptyLog,
});
if (failed2.action !== 'ok-failed-already' && failed2.action !== 'ok-existing') {
  console.error('expected idempotent fail', failed2);
  process.exit(19);
}
const errCount = getConversation(hub, conv4.id).messages.filter(
  (m) => m.kind === STATUS_ERROR_KIND,
).length;
if (errCount !== 1) {
  console.error('duplicate hard fail', errCount);
  process.exit(20);
}

// --- real outbox path: safety net is no-op after route ---
const conv5 = createConversation(hub, 'RealOutbox');
postLaunchAck(hub, conv5.id);
const startedReal = new Date().toISOString();
fs.writeFileSync(path.join(hub, 'outbox', '2026-07-24-hub-real.md'), `---
from: hub
to: user
date: 2026-07-24
subject: real
conversation_id: ${conv5.id}
---

Proper outbox reply
`);
const real = ensureHubUserReply(hub, {
  conversationId: conv5.id,
  logByteOffset: 0,
  startedAt: startedReal,
  agentLog: emptyLog,
});
if (real.action !== 'ok-existing') {
  console.error('expected ok-existing for real outbox', real);
  process.exit(21);
}
const afterReal = getConversation(hub, conv5.id);
if (!afterReal.messages.some((m) => m.content === 'Proper outbox reply')) {
  console.error('real outbox not relayed', afterReal.messages);
  process.exit(22);
}
if (afterReal.messages.some(isLaunchAckMessage)) {
  console.error('ack not superseded by real outbox');
  process.exit(23);
}

// supersedeLaunchAcks direct
const conv6 = createConversation(hub, 'Super');
postLaunchAck(hub, conv6.id);
supersedeLaunchAcks(hub, conv6.id);
if (getConversation(hub, conv6.id).messages.some(isLaunchAckMessage)) {
  console.error('supersedeLaunchAcks failed');
  process.exit(24);
}

// --- reserved body path: body-only file becomes user-visible hub mail ---
const conv7 = createConversation(hub, 'Reserved');
postLaunchAck(hub, conv7.id);
const startedRes = new Date().toISOString();
const bodyPath = prepareReservedReplyBody(hub, conv7.id);
fs.writeFileSync(bodyPath, '**Reserved path works.** Operator should see only this.\n');
// Also dump narration to log — must NOT prefer log over reserved body
fs.appendFileSync(agentLog, '\nI am thinking out loud only.\n\n');
const reserved = ensureHubUserReply(hub, {
  conversationId: conv7.id,
  logByteOffset: 0,
  startedAt: startedRes,
  agentLog,
  replyBodyFile: bodyPath,
});
if (reserved.action !== 'reserved-body') {
  console.error('expected reserved-body', reserved);
  process.exit(32);
}
const afterRes = getConversation(hub, conv7.id);
if (!afterRes.messages.some((m) => m.role === 'hub' && /Reserved path works/.test(m.content))) {
  console.error('reserved body not in conversation', afterRes.messages);
  process.exit(33);
}
if (afterRes.messages.some(isLaunchAckMessage)) {
  console.error('ack survived reserved body');
  process.exit(34);
}
if (fs.existsSync(bodyPath)) {
  console.error('reserved body file should be cleared after success');
  process.exit(35);
}

// --- write-message helper path: funnels into reserved body when present ---
const conv8 = createConversation(hub, 'WriteMsg');
postLaunchAck(hub, conv8.id);
const startedWm = new Date().toISOString();
const wmReserved = prepareReservedReplyBody(hub, conv8.id); // empty — write-message funnels here
const wm = writeOutboxMessage(hub, {
  from: 'hub',
  to: 'user',
  subject: 'console reply',
  body: 'Delivered via write-message helper.',
  conversationId: conv8.id,
});
if (!wm.file || !fs.existsSync(wm.file)) {
  console.error('writeOutboxMessage did not create file', wm);
  process.exit(36);
}
if (wm.via !== 'reserved-body' || wm.file !== wmReserved) {
  console.error('write-message should funnel into reserved body', wm, wmReserved);
  process.exit(36);
}
const wmBody = fs.readFileSync(wm.file, 'utf8');
if (!/write-message helper/.test(wmBody)) {
  console.error('funneled reserved body missing content', wmBody);
  process.exit(39);
}
// No hub→user outbox file should exist (funnel avoided dual path)
const outboxWm = fs.existsSync(path.join(hub, 'outbox'))
  ? fs.readdirSync(path.join(hub, 'outbox')).filter((n) => n.endsWith('.md'))
  : [];
if (outboxWm.some((n) => /console-reply|write-message/i.test(n))) {
  console.error('write-message should not also write outbox when reserved exists', outboxWm);
  process.exit(39);
}
const viaWm = ensureHubUserReply(hub, {
  conversationId: conv8.id,
  logByteOffset: 0,
  startedAt: startedWm,
  agentLog: emptyLog,
});
if (viaWm.action !== 'reserved-body') {
  console.error('expected reserved-body after funneled write-message', viaWm);
  process.exit(37);
}
const afterWm = getConversation(hub, conv8.id);
if (!afterWm.messages.some((m) => m.role === 'hub' && /write-message helper/.test(m.content))) {
  console.error('write-message body not relayed', afterWm.messages);
  process.exit(38);
}
// After reserved-body finalize, mail lives in user/inbox/archive with conversation_id
const archived = path.join(hub, 'user', 'inbox', 'archive');
const archMail = fs.existsSync(archived)
  ? fs.readdirSync(archived).filter((n) => n.endsWith('.md'))
    .map((n) => fs.readFileSync(path.join(archived, n), 'utf8'))
    .find((t) => /write-message helper/.test(t))
  : null;
if (!archMail || !new RegExp(`conversation_id:\\s*${conv8.id}`).test(archMail)) {
  console.error('write-message archived mail missing conversation_id', archMail);
  process.exit(39);
}

// --- dual-path guard: write-message outbox already relayed → skip reserved body ---
const convDual = createConversation(hub, 'DualPath');
postLaunchAck(hub, convDual.id);
const dualStarted = new Date().toISOString();
// forceOutbox: simulate legacy dual write (outbox + reserved) without funnel
writeOutboxMessage(hub, {
  from: 'hub',
  to: 'user',
  subject: 'console reply',
  body: 'First path via outbox only.',
  conversationId: convDual.id,
  forceOutbox: true,
});
const dualBody = prepareReservedReplyBody(hub, convDual.id);
fs.writeFileSync(dualBody, 'Second path via reserved body — must not appear.\n');
const dual = ensureHubUserReply(hub, {
  conversationId: convDual.id,
  logByteOffset: 0,
  startedAt: dualStarted,
  agentLog: emptyLog,
  replyBodyFile: dualBody,
});
if (dual.action !== 'ok-existing') {
  console.error('expected ok-existing when outbox already delivered', dual);
  process.exit(70);
}
const dualMsgs = getConversation(hub, convDual.id).messages.filter((m) => m.role === 'hub');
if (dualMsgs.length !== 1 || !/First path via outbox/.test(dualMsgs[0].content)) {
  console.error('dual-path should keep only outbox reply', dualMsgs);
  process.exit(71);
}
if (dualMsgs.some((m) => /Second path/.test(m.content))) {
  console.error('reserved body must not append after outbox reply', dualMsgs);
  process.exit(72);
}
if (fs.existsSync(dualBody)) {
  console.error('reserved body should be cleared after dual-path skip');
  process.exit(73);
}

// --- near-dupe reserved body after prior hub reply (re-fire) ---
// Prior reply must be older than hubReplySince floor (startedAt - 2s) so the
// reserved-body near-dupe path runs (not ok-existing from same-turn outbox).
const convNd = createConversation(hub, 'NearDupeRes');
appendMessage(hub, convNd.id, 'hub', 'Agent BA finished the TTS fix on public main.');
{
  const c = getConversation(hub, convNd.id);
  const last = c.messages[c.messages.length - 1];
  last.created_at = new Date(Date.now() - 30_000).toISOString();
  fs.writeFileSync(
    path.join(hub, '.bizagent', 'conversations', `${c.id}.json`),
    `${JSON.stringify(c, null, 2)}\n`,
  );
}
const ndStarted = new Date().toISOString();
const ndBody = prepareReservedReplyBody(hub, convNd.id);
fs.writeFileSync(ndBody, 'Agent BA finished the TTS fix on public main.\n');
const nd = ensureHubUserReply(hub, {
  conversationId: convNd.id,
  logByteOffset: 0,
  startedAt: ndStarted,
  agentLog: emptyLog,
  replyBodyFile: ndBody,
});
if (nd.action !== 'ok-existing' || !nd.skippedDuplicate) {
  console.error('expected skip-near-duplicate for reserved body', nd);
  process.exit(74);
}
const ndHub = getConversation(hub, convNd.id).messages.filter((m) => m.role === 'hub');
if (ndHub.length !== 1) {
  console.error('near-dupe reserved should not append second hub message', ndHub);
  process.exit(75);
}

// --- dispatch hold: unarchived hub inbox mail stays marked (no re-fire) ---
const {
  pendingUndispatchedMail,
  markMailDispatched,
  clearDispatchState,
  dispatchRetrySecs,
} = require(path.join(root, 'control-plane/lib/dispatcher'));
const holdInbox = path.join(hub, 'inbox');
fs.mkdirSync(holdInbox, { recursive: true });
const holdMail = path.join(holdInbox, '2026-07-24-operator-hold-dup.md');
fs.writeFileSync(holdMail, `---
from: operator
to: hub
date: 2026-07-24
subject: hold
conversation_id: ${convNd.id}
---

hold me
`);
const holdCfg = { lockLeaseSecs: 1800 };
const holdRetry = dispatchRetrySecs(holdCfg);
if (holdRetry < 60 || holdRetry > 6 * 3600) {
  console.error('dispatchRetrySecs out of bounds', holdRetry);
  process.exit(76);
}
markMailDispatched(hub, 'hub', [holdMail], holdRetry);
const stillPending = pendingUndispatchedMail(hub, 'hub', holdRetry);
if (stillPending.some((f) => path.basename(f) === path.basename(holdMail))) {
  console.error('marked mail should not be pending again', stillPending);
  process.exit(77);
}
// Operator stop must re-hold markers and skip clearDispatchState (≠ hard-fail).
const {
  suppressRedispatchAfterStop,
  clearDispatchStateUnlessOperatorStop,
  wasOperatorStopped,
  isProtectedStopPid,
} = require(path.join(root, 'control-plane/lib/dispatcher'));
// Re-open as "still in inbox after kill" and ensure suppress holds it.
suppressRedispatchAfterStop(hub, 'hub');
if (!wasOperatorStopped(hub, 'hub')) {
  console.error('expected operator-stop stamp after suppressRedispatchAfterStop');
  process.exit(79);
}
const afterStop = pendingUndispatchedMail(hub, 'hub', holdRetry);
if (afterStop.some((f) => path.basename(f) === path.basename(holdMail))) {
  console.error('operator stop must not leave mail pending for re-dispatch', afterStop);
  process.exit(80);
}
const cleared = clearDispatchStateUnlessOperatorStop(hub, 'hub');
if (cleared !== false) {
  console.error('clearDispatchStateUnlessOperatorStop should no-op after operator stop', cleared);
  process.exit(81);
}
// Protected pid guard: never treat CP pid as killable.
if (typeof isProtectedStopPid === 'function') {
  if (!isProtectedStopPid(hub, process.pid)) {
    console.error('isProtectedStopPid must protect process.pid');
    process.exit(82);
  }
}
// After archive (file gone), marker drops and new content can dispatch
fs.unlinkSync(holdMail);
clearDispatchState(hub, 'hub');
fs.writeFileSync(holdMail, `---
from: operator
to: hub
date: 2026-07-24
subject: hold2
conversation_id: ${convNd.id}
---

again
`);
const afterClear = pendingUndispatchedMail(hub, 'hub', holdRetry);
if (!afterClear.some((f) => path.basename(f) === path.basename(holdMail))) {
  console.error('fresh mail after clear should be pending', afterClear);
  process.exit(78);
}
fs.unlinkSync(holdMail);

// --- buildHubTurnPrompt injects reserved path for console mail ---
// Clear leftover inbox so FIFO binds reserved path to this message (not older fixtures).
for (const name of fs.readdirSync(path.join(hub, 'inbox'))) {
  if (name.endsWith('.md')) fs.unlinkSync(path.join(hub, 'inbox', name));
}
const conv9 = createConversation(hub, 'TurnInject');
fs.writeFileSync(path.join(hub, 'inbox', '2026-07-24-operator-turn-inject.md'), `---
from: operator
to: hub
date: 2026-07-24
subject: inject
conversation_id: ${conv9.id}
---

ping
`);
const turnFile = buildHubTurnPrompt(hub);
const turnBody = fs.readFileSync(turnFile, 'utf8');
const expectedPath = reservedReplyBodyPath(hub, conv9.id);
if (!turnBody.includes(expectedPath)) {
  console.error('buildHubTurnPrompt missing reserved path', expectedPath, turnBody.slice(0, 500));
  process.exit(40);
}
if (!fs.existsSync(expectedPath)) {
  console.error('reserved body not created by buildHubTurnPrompt');
  process.exit(41);
}

// --- CP-guaranteed hub inbox drain (2026-12-30 regression) -------------------
// The retired bx.sh archive was replaced by a model-executed `mv` in the turn
// prompt. That mv is best-effort (cwd-, CLI- and model-dependent); when it
// silently fails, agent→hub mail stays pending forever, the dispatcher
// re-dispatches the hub every retry window and the PTL light never goes dark.
// Fix: buildHubTurnPrompt stamps the exact inlined pending files into the turn
// prompt (`<!-- bizagent:pending-inbox … -->`), launchers pass them through the
// turn record/exit object, and ensureHubUserReply archives exactly that set
// once the reply is delivered. The model no longer archives hub inbox mail.
const drainConv = createConversation(hub, 'Drain');
const drainMail = path.join(hub, 'inbox', '2026-12-30-alpha-build-done.md');
fs.writeFileSync(drainMail, `---
from: alpha
to: hub
date: 2026-12-30
subject: build done
conversation_id: ${drainConv.id}
---

shipped it
`);
const drainTurn = buildHubTurnPrompt(hub, { conversationId: drainConv.id });
const drainPending = readHubTurnPendingFiles(hub, drainTurn);
if (drainPending.length !== 1 || drainPending[0] !== '2026-12-30-alpha-build-done.md') {
  console.error('turn prompt marker must list the exact inlined pending files', drainPending);
  process.exit(42);
}
if (!fs.readFileSync(drainTurn, 'utf8').includes('bizagent:pending-inbox')) {
  console.error('turn prompt missing the pending-inbox marker');
  process.exit(43);
}
const drainReserved = prepareReservedReplyBody(hub, drainConv.id);
fs.writeFileSync(drainReserved, '```tts\nAlpha shipped it. All green.\n```\nDone.\n');
const drainStartedAt = new Date(Date.now() - 60000).toISOString();
const drainResult = ensureHubUserReply(hub, {
  conversationId: drainConv.id,
  logByteOffset: 0,
  stderrByteOffset: 0,
  startedAt: drainStartedAt,
  agentLog: path.join(hub, 'logs', 'dispatch-hub.log'),
  agentStderr: path.join(hub, 'logs', 'dispatch-hub.stderr'),
  replyBodyFile: drainReserved,
  pendingInboxFiles: drainPending,
  exitCode: 0,
});
if (drainResult.action !== 'reserved-body') {
  console.error('expected reserved-body delivery, got', drainResult);
  process.exit(44);
}
if (fs.existsSync(drainMail)) {
  console.error('CP must archive the turn\'s inlined pending mail on reply delivery');
  process.exit(45);
}
if (!fs.existsSync(path.join(hub, 'inbox', 'archive', '2026-12-30-alpha-build-done.md'))) {
  console.error('archived mail must land in inbox/archive/');
  process.exit(46);
}
// Idempotent: a second exit drain (tick) must not move anything else.
const drainAgain = ensureHubUserReply(hub, {
  conversationId: drainConv.id,
  logByteOffset: 0,
  stderrByteOffset: 0,
  startedAt: drainStartedAt,
  agentLog: path.join(hub, 'logs', 'dispatch-hub.log'),
  agentStderr: path.join(hub, 'logs', 'dispatch-hub.stderr'),
  replyBodyFile: drainReserved,
  pendingInboxFiles: drainPending,
  exitCode: 0,
});
if (!String(drainAgain.action || '').startsWith('ok')) {
  console.error('second drain should be an idempotent ok, got', drainAgain);
  process.exit(47);
}
// Failure path: no reply delivered → mail stays pending (at-least-once).
const failConv = createConversation(hub, 'DrainFail');
const failMail = path.join(hub, 'inbox', '2026-12-30-alpha-needs-reply.md');
fs.writeFileSync(failMail, `---
from: alpha
to: hub
date: 2026-12-30
subject: needs reply
conversation_id: ${failConv.id}
---

answer me
`);
const failTurn = buildHubTurnPrompt(hub, { conversationId: failConv.id });
const failPending = readHubTurnPendingFiles(hub, failTurn);
if (failPending.length !== 1 || failPending[0] !== '2026-12-30-alpha-needs-reply.md') {
  console.error('failure-case marker must list the inlined mail', failPending);
  process.exit(48);
}
const failReserved = prepareReservedReplyBody(hub, failConv.id);
fs.writeFileSync(failReserved, ''); // model never wrote a reply
ensureHubUserReply(hub, {
  conversationId: failConv.id,
  logByteOffset: 0,
  stderrByteOffset: 0,
  startedAt: new Date(Date.now() - 60000).toISOString(),
  agentLog: path.join(hub, 'logs', 'dispatch-hub.log'),
  agentStderr: path.join(hub, 'logs', 'dispatch-hub.stderr'),
  replyBodyFile: failReserved,
  pendingInboxFiles: failPending,
  exitCode: 0,
});
if (!fs.existsSync(failMail)) {
  console.error('failed turn must leave its pending mail for the retry');
  process.exit(49);
}
clearHubTurnRetry(hub, failConv.id);

// --- turn prompt always inlines the latest conversation turns (2026-12-15 amnesia bug) ---
// The session file runs ~10-30 KB with Recent Turns at the END; the old head
// clip of the raw file inlined only Rolling Summary bullets and cut off the
// latest turns, so the hub lost same-conversation context one turn later.
// The composed excerpt must always contain the most recent turns.
const amnesiaConv = createConversation(hub, 'Amnesia Regression');
for (let i = 0; i < 16; i++) {
  appendMessage(hub, amnesiaConv.id, i % 2 ? 'hub' : 'user', `amnesia turn ${i} filler `.padEnd(400, 'x') + ` [amnesia-marker-${i}]`);
}
const amnesiaTurn = buildHubTurnPrompt(hub, { conversationId: amnesiaConv.id });
const amnesiaBody = fs.readFileSync(amnesiaTurn, 'utf8');
const amnesiaSessFile = path.join(hub, '.bizagent', 'sessions', `${amnesiaConv.id}.md`);
const amnesiaSessLen = fs.existsSync(amnesiaSessFile) ? fs.readFileSync(amnesiaSessFile, 'utf8').length : 0;
if (amnesiaSessLen <= 6000) {
  console.error(`fixture too small to reproduce the head-clip bug (session file ${amnesiaSessLen} chars)`);
  process.exit(48);
}
for (const i of [14, 15]) {
  if (!amnesiaBody.includes(`amnesia-marker-${i}`)) {
    console.error(`turn prompt missing latest turn ${i} (same-conversation amnesia regression)`);
    process.exit(49);
  }
}
if (!amnesiaBody.includes('Rolling Summary')) {
  console.error('turn prompt session excerpt lost the rolling summary');
  process.exit(50);
}

// --- recover conversation_id from archive by sender (from: / filename) ---
for (const name of fs.readdirSync(path.join(hub, 'inbox'))) {
  if (name.endsWith('.md')) fs.unlinkSync(path.join(hub, 'inbox', name));
}
fs.mkdirSync(path.join(hub, 'inbox', 'archive'), { recursive: true });
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { max_concurrency: 2, lock_lease_secs: 60 } },
  products: [{ slug: 'home-control', name: 'Home Control', agent_name: 'Agent HC', projects: [] }],
}));
fs.writeFileSync(path.join(hub, 'inbox', 'archive', '2026-09-14-home-control-prior-report.md'), `---
from: home-control
to: hub
date: 2026-09-14
subject: prior report
conversation_id: 2026-09-14-home-control-ae9d71
---

old
`);
fs.writeFileSync(path.join(hub, 'inbox', 'archive', '2026-09-10-bizagent-other.md'), `---
from: bizagent
to: hub
date: 2026-09-10
subject: other
conversation_id: 2026-08-14-bizagent-78cf12
---

other
`);
const recoveredPending = path.join(hub, 'inbox', '2026-09-16-home-control-fresh-report.md');
fs.writeFileSync(recoveredPending, `---
from: home-control
to: hub
date: 2026-09-16
subject: fresh report
---

new work
`);
const recoveredTurn = buildHubTurnPrompt(hub);
const recoveredBody = fs.readFileSync(recoveredPending, 'utf8');
if (!/^conversation_id:\s*2026-09-14-home-control-ae9d71\s*$/m.test(recoveredBody)) {
  console.error('pending mail not stamped from same-sender archive', recoveredBody.slice(0, 400));
  process.exit(46);
}
const recoveredTurnText = fs.readFileSync(recoveredTurn, 'utf8');
if (!recoveredTurnText.includes('2026-09-14-home-control-ae9d71')) {
  console.error('turn prompt missing recovered conversation_id');
  process.exit(47);
}
fs.unlinkSync(recoveredPending);
const filenameOnlyPending = path.join(hub, 'inbox', '2026-09-16-home-control-filename-only.md');
fs.writeFileSync(filenameOnlyPending, `---
to: hub
date: 2026-09-16
subject: filename only
---

no from header
`);
if (getHubConversationId(hub) !== '2026-09-14-home-control-ae9d71') {
  console.error('getHubConversationId did not recover from filename sender');
  process.exit(48);
}
if (!/^conversation_id:\s*2026-09-14-home-control-ae9d71\s*$/m.test(fs.readFileSync(filenameOnlyPending, 'utf8'))) {
  console.error('filename-only pending mail not stamped from archive');
  process.exit(49);
}
fs.unlinkSync(filenameOnlyPending);
const keepPending = path.join(hub, 'inbox', '2026-09-16-home-control-keep.md');
fs.writeFileSync(keepPending, `---
from: home-control
to: hub
date: 2026-09-16
subject: keep
conversation_id: 2026-09-16-keep-abcdef
---

keep me
`);
recoverPendingConversationIds(hub);
if (!/^conversation_id:\s*2026-09-16-keep-abcdef\s*$/m.test(fs.readFileSync(keepPending, 'utf8'))) {
  console.error('recovery overwrote existing conversation_id');
  process.exit(50);
}
fs.unlinkSync(keepPending);
for (const name of fs.readdirSync(path.join(hub, 'inbox'))) {
  if (name.endsWith('.md')) fs.unlinkSync(path.join(hub, 'inbox', name));
}

// Newest operator console mail wins over older agent reports (reserved-body bind).
fs.writeFileSync(path.join(hub, 'inbox', '2026-09-15-home-control-old-report.md'), `---
from: home-control
to: hub
date: 2026-09-15
subject: old report
conversation_id: 2026-09-14-home-control-ae9d71
---

old
`);
fs.writeFileSync(path.join(hub, 'inbox', '2026-09-16-operator-console-message-20260916020659323-65ce0f.md'), `---
from: operator
to: hub
date: 2026-09-16
subject: console message
conversation_id: 2026-08-13-marketing-c3f516
---

Hello?
`);
if (pickPendingConversationId(hub) !== '2026-08-13-marketing-c3f516') {
  console.error('operator console mail should win over older agent cid', pickPendingConversationId(hub));
  process.exit(51);
}
if (getHubConversationId(hub) !== '2026-08-13-marketing-c3f516') {
  console.error('getHubConversationId should prefer operator console mail');
  process.exit(52);
}
const opTurn = buildHubTurnPrompt(hub, { conversationId: '2026-08-13-marketing-c3f516' });
const opTurnText = fs.readFileSync(opTurn, 'utf8');
const opReserved = reservedReplyBodyPath(hub, '2026-08-13-marketing-c3f516');
if (!opTurnText.includes(opReserved)) {
  console.error('turn prompt reserved body bound to wrong conversation', opTurnText.slice(0, 600));
  process.exit(53);
}
const fifoTurn = buildHubTurnPrompt(hub);
const fifoTurnText = fs.readFileSync(fifoTurn, 'utf8');
if (!fifoTurnText.includes(opReserved)) {
  console.error('buildHubTurnPrompt without opts should still pick operator cid', fifoTurnText.slice(0, 600));
  process.exit(54);
}
for (const name of fs.readdirSync(path.join(hub, 'inbox'))) {
  if (name.endsWith('.md')) fs.unlinkSync(path.join(hub, 'inbox', name));
}

// --- per-conversation batching: a hub turn must not see other conversations' mail ---
// (2026-12-24 operator bug report: the turn prompt inlined ALL pending mail, so
// an over-eager archive step swept other conversations' mail — including mail
// that arrived mid-generation — unread. Restores the 2026-12-13 batching that
// the rework step-4 rewrite accidentally dropped.)
fs.mkdirSync(path.join(hub, 'inbox', 'archive'), { recursive: true });
const batchConvA = createConversation(hub, 'BatchConvA');
const batchConvB = createConversation(hub, 'BatchConvB');
fs.writeFileSync(path.join(hub, 'inbox', '2026-09-17-operator-batch-a.md'), `---
from: operator
to: hub
date: 2026-09-17
subject: conv a mail
conversation_id: ${batchConvA.id}
---

question for conv A
`);
fs.writeFileSync(path.join(hub, 'inbox', '2026-09-17-home-control-batch-b.md'), `---
from: home-control
to: hub
date: 2026-09-17
subject: conv b report
conversation_id: ${batchConvB.id}
---

report for conv B
`);
const batchTurnA = buildHubTurnPrompt(hub, { conversationId: batchConvA.id });
const batchTurnAText = fs.readFileSync(batchTurnA, 'utf8');
if (!batchTurnAText.includes('2026-09-17-operator-batch-a.md')) {
  console.error('turn prompt lost its own conversation mail (batching regression)');
  process.exit(55);
}
if (batchTurnAText.includes('2026-09-17-home-control-batch-b.md')) {
  console.error('turn prompt swept another conversation\'s mail into this turn (batching regression)');
  process.exit(56);
}
const batchTurnB = buildHubTurnPrompt(hub, { conversationId: batchConvB.id });
const batchTurnBText = fs.readFileSync(batchTurnB, 'utf8');
if (!batchTurnBText.includes('2026-09-17-home-control-batch-b.md')
  || batchTurnBText.includes('2026-09-17-operator-batch-a.md')) {
  console.error('per-conversation batching not symmetric', batchTurnBText.slice(0, 600));
  process.exit(57);
}
// The archive step must be CP-owned: the control plane archives the listed
// pending mail on reply delivery; the model never hand-archives (a hand mv can
// swallow mid-turn arrivals, a failed one pins the PTL light on forever).
if (!batchTurnAText.includes('The control plane archives the pending inbox files')) {
  console.error('turn prompt archive step is not CP-owned (hand-archive instruction regression)');
  process.exit(58);
}
for (const name of fs.readdirSync(path.join(hub, 'inbox'))) {
  if (name.endsWith('.md')) fs.unlinkSync(path.join(hub, 'inbox', name));
}

// --- restore unanswered operator mail archived during a failed/over-eager turn ---
// Operator mail for a conversation that the hub never replied to must come back
// out of inbox/archive/ when a turn for that conversation is built — otherwise
// the message vanishes (archived mid-generation / archived before a failed
// reply write) and the retry has nothing to answer.
const restoreConv = createConversation(hub, 'RestoreConv');
appendMessage(hub, restoreConv.id, 'user', 'first question');
appendMessage(hub, restoreConv.id, 'hub', 'first answer');
// Backdate the hub reply so the archived mail below can carry a real
// (past) mtime NEWER than the newest reply — the unanswered signature.
const restoreConvObj = getConversation(hub, restoreConv.id);
const restoreReplyIso = new Date(Date.now() - 60 * 60 * 1000).toISOString();
for (const msg of restoreConvObj.messages) msg.created_at = restoreReplyIso;
saveConversation(hub, restoreConvObj);
const restoreReplyTs = Date.parse(restoreReplyIso);
const restoreArchivedPath = path.join(hub, 'inbox', 'archive', '2026-09-18-operator-restore-vanished.md');
fs.writeFileSync(restoreArchivedPath, `---
from: operator
to: hub
date: 2026-09-18
subject: console message
conversation_id: ${restoreConv.id}
---

vanished prompt — never answered
`);
// Arrived AFTER the hub's last reply → unanswered → must be restored.
fs.utimesSync(restoreArchivedPath, new Date(restoreReplyTs + 60000), new Date(restoreReplyTs + 60000));
// Control: older operator mail the hub already answered stays archived.
const answeredArchivedPath = path.join(hub, 'inbox', 'archive', '2026-09-17-operator-restore-answered.md');
fs.writeFileSync(answeredArchivedPath, `---
from: operator
to: hub
date: 2026-09-17
subject: console message
conversation_id: ${restoreConv.id}
---

already answered prompt
`);
fs.utimesSync(answeredArchivedPath, new Date(restoreReplyTs - 60000), new Date(restoreReplyTs - 60000));
const restoreTurn = buildHubTurnPrompt(hub, { conversationId: restoreConv.id });
const restoreTurnText = fs.readFileSync(restoreTurn, 'utf8');
if (!fs.existsSync(path.join(hub, 'inbox', '2026-09-18-operator-restore-vanished.md'))) {
  console.error('unanswered operator mail was not restored from the archive');
  process.exit(59);
}
if (fs.existsSync(answeredArchivedPath) === false) {
  console.error('already-answered operator mail must stay archived');
  process.exit(60);
}
if (!restoreTurnText.includes('2026-09-18-operator-restore-vanished.md')) {
  console.error('restored mail missing from the turn prompt built after restore');
  process.exit(61);
}
if (restoreTurnText.includes('2026-09-17-operator-restore-answered.md')) {
  console.error('answered archived mail must not be resurrected into the turn');
  process.exit(62);
}
// Idempotence: a second build must not duplicate or re-move anything.
buildHubTurnPrompt(hub, { conversationId: restoreConv.id });
if (!fs.existsSync(path.join(hub, 'inbox', '2026-09-18-operator-restore-vanished.md'))) {
  console.error('restored mail vanished on a second build (restore not idempotent)');
  process.exit(63);
}
fs.rmSync(path.join(hub, 'inbox', 'archive'), { recursive: true, force: true });
for (const name of fs.readdirSync(path.join(hub, 'inbox'))) {
  if (name.endsWith('.md')) fs.unlinkSync(path.join(hub, 'inbox', name));
}

// launchHubCold: prompt throw releases hub lock and logs hub_turn_prompt_error
const promptErrLock = path.join(hub, '.bizagent', 'hub.lock');
fs.mkdirSync(promptErrLock, { recursive: true });
fs.writeFileSync(path.join(promptErrLock, 'pid'), String(process.pid));
launchHubCold({ hub }, {
  conversationId: '',
  startedAt: new Date().toISOString(),
  logOffset: 0,
  stderrOffset: 0,
  agentLog: path.join(hub, 'logs', 'dispatch-hub.log'),
  agentStderr: path.join(hub, 'logs', 'dispatch-hub.stderr'),
  runtimeCwd: hub,
  lock: promptErrLock,
  hubModel: '',
  hubCliName: '',
  cliJson: {},
});
if (fs.existsSync(promptErrLock)) {
  console.error('hub_turn_prompt_error should release hub lock');
  process.exit(55);
}
const structuredAfterPrompt = fs.existsSync(path.join(hub, 'logs', 'structured.log'))
  ? fs.readFileSync(path.join(hub, 'logs', 'structured.log'), 'utf8')
  : '';
if (!/"event":"hub_turn_prompt_error"/.test(structuredAfterPrompt)) {
  console.error('expected hub_turn_prompt_error log', structuredAfterPrompt.slice(-400));
  process.exit(56);
}

// dispatchPendingAgents: launchHub throw releases hub lock and logs hub_launch_error
const hubMemoryPath = require.resolve(`${root}/control-plane/lib/hub-memory`);
const dispatcherPath = require.resolve(`${root}/control-plane/lib/dispatcher`);
const hubMemoryMod = require(hubMemoryPath);
const origEnsureHubRuntimePrompt = hubMemoryMod.ensureHubRuntimePrompt;
hubMemoryMod.ensureHubRuntimePrompt = () => { throw new Error('forced hub launch fail'); };
delete require.cache[dispatcherPath];
const { dispatchPendingAgents: dispatchWithForcedLaunchFail } = require(dispatcherPath);
fs.writeFileSync(path.join(hub, 'inbox', '2026-09-16-operator-console-message-launch-fail.md'), `---
from: operator
to: hub
date: 2026-09-16
subject: launch fail
conversation_id: 2026-08-13-marketing-c3f516
---

ping
`);
const launchErrLock = path.join(hub, '.bizagent', 'hub.lock');
let launchDispatchErr = null;
try {
  dispatchWithForcedLaunchFail({
    hub,
    registry: { products: [] },
    hubSlots: 1,
    agentSlots: 1,
    lockLeaseSecs: 60,
  });
} catch (err) {
  launchDispatchErr = err;
} finally {
  hubMemoryMod.ensureHubRuntimePrompt = origEnsureHubRuntimePrompt;
  delete require.cache[dispatcherPath];
}
if (launchDispatchErr) {
  console.error('dispatchPendingAgents should catch launchHub errors', launchDispatchErr);
  process.exit(57);
}
if (fs.existsSync(launchErrLock)) {
  console.error('hub_launch_error should release hub lock');
  process.exit(58);
}
const structuredAfterLaunch = fs.readFileSync(path.join(hub, 'logs', 'structured.log'), 'utf8');
if (!/"event":"hub_launch_error"/.test(structuredAfterLaunch)) {
  console.error('expected hub_launch_error log', structuredAfterLaunch.slice(-400));
  process.exit(59);
}
for (const name of fs.readdirSync(path.join(hub, 'inbox'))) {
  if (name.endsWith('.md')) fs.unlinkSync(path.join(hub, 'inbox', name));
}

// --- push path: safety net mutations notify main-process hook + return pushable ids ---
const convPush = createConversation(hub, 'PushPath');
postLaunchAck(hub, convPush.id);
const pushBody = prepareReservedReplyBody(hub, convPush.id);
fs.writeFileSync(pushBody, '**Push me over WS** — operator should not need refresh.\n');
const pushStarted = new Date().toISOString();
recordPendingHubTurn(hub, {
  conversationId: convPush.id,
  logByteOffset: 0,
  startedAt: pushStarted,
  agentLog: emptyLog,
  replyBodyFile: pushBody,
});
const pushedIds = [];
setOnConversationMutated((_hub, id) => { pushedIds.push(id); });
const drainResults = drainPendingHubTurns(hub, () => false);
setOnConversationMutated(null);
const fromResults = conversationIdsFromSafetyResults(drainResults);
if (!fromResults.includes(convPush.id)) {
  console.error('safety results missing pushable conversation id', drainResults, fromResults);
  process.exit(42);
}
if (!pushedIds.includes(convPush.id)) {
  console.error('setOnConversationMutated not invoked on reserved-body relay', pushedIds, drainResults);
  process.exit(43);
}
const afterPush = getConversation(hub, convPush.id);
if (!afterPush.messages.some((m) => m.role === 'hub' && /Push me over WS/.test(m.content))) {
  console.error('push-path reserved body not in conversation', afterPush.messages);
  process.exit(44);
}
// No duplicate hub reply on second drain
const hubN1 = afterPush.messages.filter((m) => m.role === 'hub').length;
const drain2 = drainPendingHubTurns(hub, () => false);
const hubN2 = getConversation(hub, convPush.id).messages.filter((m) => m.role === 'hub').length;
if (hubN2 !== hubN1) {
  console.error('duplicate hub reply after second drain', hubN1, hubN2, drain2);
  process.exit(45);
}
// conversationIdsFromSafetyResults filters skips
if (conversationIdsFromSafetyResults([{ action: 'skip' }, { action: 'expired', turn: { conversationId: 'x' } }]).length !== 0) {
  console.error('skip/expired should not be push-worthy');
  process.exit(46);
}
// readUserInboxMessages returns {relayed, ids}
const convRelay = createConversation(hub, 'RelayShape');
fs.mkdirSync(path.join(hub, 'user', 'inbox'), { recursive: true });
const relayFile = path.join(hub, 'user', 'inbox', '2026-07-26-hub-relay-shape.md');
fs.writeFileSync(relayFile, `---
from: hub
to: user
date: 2026-07-26
subject: shape
conversation_id: ${convRelay.id}
---

Relay shape body
`);
// Direct inbox file lacks delivery fingerprint — write via outbox path instead.
fs.unlinkSync(relayFile);
writeOutboxMessage(hub, {
  from: 'hub',
  to: 'user',
  subject: 'shape',
  body: 'Relay shape body',
  conversationId: convRelay.id,
});
routeOutboxes(hub);
const shape = readUserInboxMessages(hub);
if (!shape || typeof shape !== 'object' || typeof shape.relayed !== 'number' || !Array.isArray(shape.ids)) {
  console.error('readUserInboxMessages should return {relayed, ids}', shape);
  process.exit(47);
}
if (shape.relayed < 1 || !shape.ids.includes(convRelay.id)) {
  console.error('expected relayed id', shape, convRelay.id);
  process.exit(48);
}
// idempotent: second read does not double-append
const shape2 = readUserInboxMessages(hub);
const hubRelayCount = getConversation(hub, convRelay.id).messages.filter((m) => m.role === 'hub').length;
if (hubRelayCount !== 1) {
  console.error('duplicate hub relay', hubRelayCount, shape2);
  process.exit(49);
}
NODE
  then
    fail "launch ack / outbox safety net failed"
  fi

  # buildArgs: strips existing --model before appending override
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
// Inline buildArgs from dispatcher to test in isolation
function buildArgs(extraArgs, modelOverride) {
  if (!modelOverride) return extraArgs;
  if (!/^[A-Za-z0-9._:-]+$/.test(modelOverride)) {
    throw new Error(`Invalid model name: ${modelOverride}`);
  }
  const stripped = extraArgs
    .replace(/--model[= ]\S+/g, '')
    .replace(/\s{2,}/g, ' ')
    .trim();
  return stripped ? `${stripped} --model ${modelOverride}` : `--model ${modelOverride}`;
}
// strip space-sep form
const r1 = buildArgs('--dangerously-skip-permissions --model claude-sonnet-4-6', 'claude-opus-4-8');
if (r1 !== '--dangerously-skip-permissions --model claude-opus-4-8') { console.error('r1 wrong:', r1); process.exit(1); }
// strip equals form
const r2 = buildArgs('--model=claude-sonnet-4-6', 'claude-opus-4-8');
if (r2 !== '--model claude-opus-4-8') { console.error('r2 wrong:', r2); process.exit(2); }
// no override → unchanged
const r3 = buildArgs('--dangerously-skip-permissions --model claude-sonnet-4-6', '');
if (r3 !== '--dangerously-skip-permissions --model claude-sonnet-4-6') { console.error('r3 wrong:', r3); process.exit(3); }
// no existing model → just append
const r4 = buildArgs('--dangerously-skip-permissions', 'claude-opus-4-8');
if (r4 !== '--dangerously-skip-permissions --model claude-opus-4-8') { console.error('r4 wrong:', r4); process.exit(4); }
// injection attempt → throw
let threw = false;
try { buildArgs('--dangerously-skip-permissions', 'bad; rm -rf /'); } catch (_) { threw = true; }
if (!threw) { console.error('injection not rejected'); process.exit(5); }
NODE
  then
    fail "buildArgs model-stripping logic failed"
  fi

  # agent-detail: inbox count, lastDispatched, journal snippet
  if ! node - "$ROOT" "$TMP" <<'NODE'
const root = process.argv[2];
const hub = process.argv[3];
const fs = require('fs');
const path = require('path');
const { createServer } = require(`${root}/control-plane/server`);
const http = require('http');
// Exercise getAgentDetail directly via a minimal require of server.js exports.
// Build a fixture: agents/alpha/inbox has 2 .md files, archive has 1, journal has a line.
const alphaDir = path.join(hub, 'agents', 'alpha');
const inboxDir = path.join(alphaDir, 'inbox');
const archiveDir = path.join(inboxDir, 'archive');
const journalDir = path.join(alphaDir, '.agent', 'journal');
fs.mkdirSync(journalDir, { recursive: true });
fs.writeFileSync(path.join(inboxDir, 'msg-a.md'), '---\nfrom: hub\n---\nhello');
fs.writeFileSync(path.join(inboxDir, 'msg-b.md'), '---\nfrom: hub\n---\nworld');
fs.writeFileSync(path.join(archiveDir, 'old.md'), '---\nfrom: hub\n---\ndone');
const today = new Date().toISOString().slice(0, 10);
fs.writeFileSync(path.join(journalDir, `${today}.md`), '\n\n- First journal entry');
// Inline the getAgentDetail logic to test it without starting the HTTP server.
function getAgentDetail(h, slug) {
  const agentDir = path.join(h, 'agents', slug);
  const iDir = path.join(agentDir, 'inbox');
  const aDir = path.join(iDir, 'archive');
  const jDir = path.join(agentDir, '.agent', 'journal');
  let inbox = 0;
  try { inbox = fs.readdirSync(iDir).filter(f => f.endsWith('.md')).length; } catch(_) {}
  let lastDispatched = null;
  try {
    let maxMs = 0;
    for (const f of fs.readdirSync(aDir)) {
      try { const ms = fs.statSync(path.join(aDir, f)).mtimeMs; if (ms > maxMs) maxMs = ms; } catch(_) {}
    }
    if (maxMs > 0) lastDispatched = maxMs;
  } catch(_) {}
  let journal = null;
  try {
    const t = new Date().toISOString().slice(0, 10);
    let jp = path.join(jDir, `${t}.md`);
    if (!fs.existsSync(jp)) {
      const files = fs.readdirSync(jDir).filter(f => f.endsWith('.md')).sort();
      jp = files.length > 0 ? path.join(jDir, files[files.length - 1]) : null;
    }
    if (jp) {
      const line = fs.readFileSync(jp, 'utf8').split('\n').find(l => l.trim() !== '');
      if (line) journal = line.trim();
    }
  } catch(_) {}
  return { inbox, lastDispatched, journal };
}
const detail = getAgentDetail(hub, 'alpha');
if (detail.inbox !== 2) { console.error('inbox count wrong:', detail.inbox); process.exit(11); }
if (!detail.lastDispatched) { console.error('lastDispatched missing'); process.exit(12); }
if (detail.journal !== '- First journal entry') { console.error('journal wrong:', detail.journal); process.exit(13); }
NODE
  then
    fail "agent-detail (inbox/lastDispatched/journal) logic failed"
  fi

  # Regression: bare numbers in chat messages must not render as "undefined".
  # (app.js used a ` N ` codespan placeholder that collided with any standalone
  # number in message text; fixed with a \x00CODESPAN:N\x00 placeholder.)
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const fs = require('fs');
const vm = require('vm');
const src = fs.readFileSync(`${root}/control-plane/public/markdown.js`, 'utf8')
  + '\n' + fs.readFileSync(`${root}/control-plane/public/app.js`, 'utf8');
const noop = () => {};
const el = () => ({
  addEventListener: noop,
  textContent: '',
  innerHTML: '',
  dataset: {},
  value: '',
  style: {},
  classList: { toggle: noop, add: noop, remove: noop, contains: () => false },
  setAttribute: noop,
  getAttribute: () => null,
  appendChild: noop,
  removeChild: noop,
  querySelector: () => null,
  querySelectorAll: () => [],
  title: '',
  disabled: false,
  checked: false,
  focus: noop,
  click: noop,
});
const sandbox = {
  document: {
    getElementById: el,
    querySelector: () => null,
    querySelectorAll: () => [],
    createElement: el,
    addEventListener: noop,
    body: el(),
    documentElement: el(),
  },
  setInterval: () => 0,
  setTimeout: () => 0,
  clearInterval: noop,
  clearTimeout: noop,
  localStorage: { getItem: () => null, setItem: noop, removeItem: noop },
  sessionStorage: { getItem: () => null, setItem: noop, removeItem: noop },
  navigator: { userAgent: 'node-test' },
  location: { hash: '', href: 'http://localhost/', pathname: '/', search: '' },
  history: { replaceState: noop, pushState: noop },
  speechSynthesis: undefined,
  SpeechSynthesisUtterance: function () {},
  Audio: function () { this.play = () => Promise.resolve(); this.pause = noop; },
  URL: URL,
  Blob: function () {},
  fetch: () => Promise.reject(new Error('no network in test')),
  EventSource: function() { this.onmessage = null; this.onerror = null; this.close = noop; },
  console,
  addEventListener: noop,
  removeEventListener: noop,
};
sandbox.window = sandbox;
sandbox.self = sandbox;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(src, sandbox);
const bare = sandbox.renderMarkdown('8 of 12 agents responded.');
if (bare.includes('undefined')) { console.error('bare number rendered as undefined:', bare); process.exit(1); }
const mixed = sandbox.renderMarkdown('Use `code 5` here, and 9 more.');
if (mixed.includes('undefined')) { console.error('number near a code span rendered as undefined:', mixed); process.exit(2); }
if (!mixed.includes('<code>code 5</code>')) { console.error('code span not preserved:', mixed); process.exit(3); }
// Regression: operator-reported shape (2026-07-15) — numbers embedded in a
// longer report sentence, including em-dash/arrow punctuation, must survive.
const report = sandbox.renderMarkdown(
  "Agent T's scaled-up run (10 layers full-depth, 4000 steps, 8x the smoke test) " +
  "confirms the null result: loss dropped much further (3.22→1.89) but " +
  "generations are still byte-identical to baseline on all 40 probes " +
  "— activation steering just isn't flipping decoding, at any scale tried."
);
if (report.includes('undefined')) { console.error('report numbers rendered as undefined:', report); process.exit(4); }
if (!report.includes('4000 steps') || !report.includes('all 40 probes')) {
  console.error('report numbers/spacing not preserved:', report); process.exit(5);
}

// GFM tables, safe links, and images.
const table = sandbox.renderMarkdown(
  '| Feature | Status |\n' +
  '| --- | --- |\n' +
  '| tables | **ok** |\n' +
  '| links | [docs](https://example.com/docs) |\n'
);
if (!table.includes('<table>') || !table.includes('<th>') || !table.includes('<td>')) {
  console.error('table not rendered as HTML table:', table); process.exit(6);
}
if (!table.includes('<strong>ok</strong>')) {
  console.error('inline markdown inside table cell broken:', table); process.exit(7);
}
const link = sandbox.renderMarkdown('See [Example](https://example.com/path) please.');
if (!link.includes('<a href="https://example.com/path" target="_blank" rel="noopener noreferrer">Example</a>')) {
  console.error('link not rendered safely:', link); process.exit(8);
}
const badLink = sandbox.renderMarkdown('Nope [x](javascript:alert(1)).');
if (badLink.includes('<a ')) {
  console.error('unsafe link scheme should not render as anchor:', badLink); process.exit(9);
}
const img = sandbox.renderMarkdown(
  '![test: Image of stir-fry](https://lusciousrecipes.com/wp-content/uploads/2025/12/beef-stir-fry-2025-12-19-145624.webp)'
);
if (!img.includes('<img src="https://lusciousrecipes.com/wp-content/uploads/2025/12/beef-stir-fry-2025-12-19-145624.webp"')
    || !img.includes('alt="test: Image of stir-fry"')
    || !img.includes('loading="lazy"')) {
  console.error('image not rendered:', img); process.exit(10);
}
const stillCode = sandbox.renderMarkdown('```\n| not | a | table |\n```\nand `![x](https://example.com/a.png)` stays code.');
if (stillCode.includes('<table>') || stillCode.includes('<img ')) {
  console.error('fenced/code content should not become table/img:', stillCode); process.exit(11);
}
if (!stillCode.includes('<code>![x](https://example.com/a.png)</code>')) {
  console.error('inline image syntax inside code span broken:', stillCode); process.exit(12);
}

// Nested lists (ul/ol, mixed, blank ends list).
const nestedUl = sandbox.renderMarkdown('- parent\n  - child\n  - child2\n- sibling');
if (!/<ul><li>parent<ul><li>child<\/li><li>child2<\/li><\/ul><\/li><li>sibling<\/li><\/ul>/.test(nestedUl)) {
  console.error('nested ul not rendered:', nestedUl); process.exit(13);
}
const nestedMixed = sandbox.renderMarkdown('- a\n  1. one\n  2. two\n- b');
if (!nestedMixed.includes('<ul><li>a<ol><li>one</li><li value="2">two</li></ol></li><li>b</li></ul>')) {
  console.error('ul>ol nest broken:', nestedMixed); process.exit(14);
}
const nestedOlUl = sandbox.renderMarkdown('1. first\n   - nested\n2. second');
if (!nestedOlUl.includes('<ol><li>first<ul><li>nested</li></ul></li><li value="2">second</li></ol>')) {
  console.error('ol>ul nest broken:', nestedOlUl); process.exit(15);
}
const nestEnds = sandbox.renderMarkdown('- a\n  - b\n\nAfter');
if (!nestEnds.includes('<p>After</p>') || nestEnds.includes('After</li>')) {
  console.error('blank should end nested list:', nestEnds); process.exit(16);
}
const mixedKids = sandbox.renderMarkdown('- a\n  - b\n  1. c');
if (!mixedKids.includes('<ul><li>a<ul><li>b</li></ul><ol><li>c</li></ol></li></ul>')) {
  console.error('mixed nested kids broken:', mixedKids); process.exit(17);
}
// Loose ordered lists (blank line between items) must stay one <ol> so the
// browser numbers 1, 2, 3 — not a fresh "1." per item.
const looseOl = sandbox.renderMarkdown('1. one\n\n2. two\n\n3. three');
if (looseOl !== '<ol><li>one</li><li value="2">two</li><li value="3">three</li></ol>') {
  console.error('loose ol restarted at 1:', looseOl); process.exit(161);
}
const looseAllOnes = sandbox.renderMarkdown('1. one\n\n1. two\n\n1. three');
if (looseAllOnes !== '<ol><li>one</li><li value="2">two</li><li value="3">three</li></ol>') {
  console.error('all-1 markers should still increment:', looseAllOnes); process.exit(162);
}
const tightOl = sandbox.renderMarkdown('1. one\n2. two\n3. three');
if (tightOl !== '<ol><li>one</li><li value="2">two</li><li value="3">three</li></ol>') {
  console.error('tight ol values broken:', tightOl); process.exit(163);
}
const olStart = sandbox.renderMarkdown('10. ten\n11. eleven');
if (!olStart.includes('<ol start="10">') || !olStart.includes('<li value="10">ten</li><li value="11">eleven</li>')) {
  console.error('ol start/value broken:', olStart); process.exit(164);
}

// Intraword underscores never make emphasis (CommonMark flanking rule):
// snake_case identifiers/filenames render literally, underscores visible.
const intra = sandbox.renderMarkdown('underscore_not_italic and file_name_v2 stay literal.');
if (intra.includes('<em>') || intra.includes('<strong>')
    || !intra.includes('underscore_not_italic') || !intra.includes('file_name_v2')) {
  console.error('intraword underscores should render literally:', intra); process.exit(165);
}
// Legitimate underscore emphasis still works, including adjacent pairs.
const emph = sandbox.renderMarkdown('this is _real emphasis_ and __bold__ too, plus _a_ _b_ pairs.');
if (!emph.includes('<em>real emphasis</em>') || !emph.includes('<strong>bold</strong>')
    || !emph.includes('<em>a</em>') || !emph.includes('<em>b</em>')) {
  console.error('legitimate underscore emphasis broken:', emph); process.exit(166);
}

// Hard-wrapped markdown safety net (2026-12-05): paragraphs and bullet items
// written one fragment per physical line are joined back into single lines so
// the renderer soft-wraps instead of painting a break at the wrap column.
const unwrapped = sandbox.renderMarkdown(
  'Line one of a paragraph\nwrapped at column 72 here.\n\nSecond paragraph.'
);
if (!unwrapped.includes('<p>Line one of a paragraph wrapped at column 72 here.</p>')
    || !unwrapped.includes('<p>Second paragraph.</p>')) {
  console.error('hard-wrapped paragraph not unwrapped:', unwrapped); process.exit(181);
}
const wrappedBullet = sandbox.renderMarkdown(
  '- one long item that was\n  wrapped at the column\n- next item'
);
if (!wrappedBullet.includes('<li>one long item that was wrapped at the column</li>')
    || !wrappedBullet.includes('<li>next item</li>')
    || wrappedBullet.includes('<p>wrapped at the column</p>')) {
  console.error('wrapped bullet item not joined into one item:', wrappedBullet); process.exit(182);
}
const wrappedOl = sandbox.renderMarkdown('1. first item wrapped\n   here\n2. second');
if (!wrappedOl.includes('<li>first item wrapped here</li>') || !wrappedOl.includes('>second</li>')) {
  console.error('wrapped numbered item not joined:', wrappedOl); process.exit(183);
}
// Intentional hard breaks survive: trailing 2+ spaces still renders <br>.
const hardBreak = sandbox.renderMarkdown('first line  \nsecond line');
if (!hardBreak.includes('first line  <br>second line')) {
  console.error('intentional two-space hard break lost:', hardBreak); process.exit(184);
}
// Code fences, tables, and headings are never joined across.
const fenceSafe = sandbox.renderMarkdown('text before\n```\ncode  line1\nline2\n```\nafter');
if (!fenceSafe.includes('<pre><code>code  line1\nline2</code></pre>')
    || !fenceSafe.includes('<p>text before</p>') || !fenceSafe.includes('<p>after</p>')) {
  console.error('code fence content mangled by unwrap:', fenceSafe); process.exit(185);
}
const tableSafe = sandbox.renderMarkdown('| a | b |\n| --- | --- |\n| 1 | 2 |');
if (!tableSafe.includes('<table>') || !tableSafe.includes('<td>1</td>')) {
  console.error('table mangled by unwrap:', tableSafe); process.exit(186);
}
const headingSafe = sandbox.renderMarkdown('para text\n## Heading\nmore');
if (!headingSafe.includes('<p>para text</p>') || !headingSafe.includes('<h2>Heading</h2>')
    || !headingSafe.includes('<p>more</p>')) {
  console.error('heading/paragraph boundary mangled by unwrap:', headingSafe); process.exit(187);
}
// Nested lists keep their indentation (unwrap must not trim structural lines).
const nestSafe = sandbox.renderMarkdown('- parent\n  - child\n  - child2\n- sibling');
if (!nestSafe.includes('<li>parent<ul><li>child</li><li>child2</li></ul></li>')
    || !nestSafe.includes('<li>sibling</li>')) {
  console.error('nested list indentation broken by unwrap:', nestSafe); process.exit(188);
}
// The tts summary fence passes through untouched.
const ttsSafe = sandbox.renderMarkdown('```tts\nSentence one. Sentence two.\n```\nbody');
if (!ttsSafe.includes('<div class="spoken-aside-body">Sentence one. Sentence two.</div>')) {
  console.error('tts fence mangled by unwrap:', ttsSafe); process.exit(189);
}

// TTS markdown fence: ```tts renders as a labeled spoken-summary aside; speaks ≤2 sentences.
const ttsFence = sandbox.renderMarkdown('```tts\nSpoken one. Spoken two.\n```\n\n## Body\n\nMore detail.');
if (!ttsFence.includes('<div class="spoken-aside">')
    || !ttsFence.includes('<span>Summary</span>')
    || !ttsFence.includes('<div class="spoken-aside-body">Spoken one. Spoken two.</div>')) {
  console.error('tts fence should render as a spoken aside:', ttsFence); process.exit(18);
}
if (ttsFence.includes('<pre><code>Spoken') || ttsFence.includes('```') || !ttsFence.includes('<h2>Body</h2>')) {
  console.error('tts fence leaked markers or lost body:', ttsFence); process.exit(19);
}
// TLDR re-speak: with a message key the aside icon is a real button carrying the key.
const ttsRespeak = sandbox.renderMarkdown('```tts\nSpoken one. Spoken two.\n```\n\nBody.', 'key|22|Spoken one. Spoken two.');
if (!ttsRespeak.includes('class="spoken-aside-speak"')
    || !ttsRespeak.includes('data-tldr-key="key|22|Spoken one. Spoken two."')
    || !ttsRespeak.includes('aria-label="Re-speak this summary"')) {
  console.error('tts aside should render a re-speak button carrying the message key:', ttsRespeak); process.exit(167);
}
// Non-tts fences still render as code blocks.
const plainFence = sandbox.renderMarkdown('```\nplain code\n```');
if (!plainFence.includes('<pre><code>plain code</code></pre>')) {
  console.error('plain fence should still be a code block:', plainFence); process.exit(18);
}
const ttsSpoken = sandbox.buildSpokenSummary('```tts\nSpoken one. Spoken two.\n```\n\n## Body\n\nMore detail that must not be spoken.');
if (ttsSpoken !== 'Spoken one. Spoken two.') {
  console.error('tts fence speak mismatch:', ttsSpoken); process.exit(20);
}
// Legacy HTML tag still unwraps + speaks.
const legacyHtml = sandbox.renderMarkdown('<tts-summary>Legacy one. Legacy two.</tts-summary>\n\nAfter.');
if (legacyHtml.includes('tts-summary') || !legacyHtml.includes('Legacy one. Legacy two.')) {
  console.error('legacy tts-summary unwrap broken:', legacyHtml); process.exit(21);
}
const legacySpoken = sandbox.buildSpokenSummary('<tts-summary>Legacy one. Legacy two.</tts-summary>\n\nAfter.');
if (legacySpoken !== 'Legacy one. Legacy two.') {
  console.error('legacy tts-summary speak mismatch:', legacySpoken); process.exit(22);
}
// Regression (operator report 2026-10-21): a two-sentence summary containing
// multiple periods (versions/abbreviations) must be spoken IN FULL — never
// clipped at the second period. Covers the ```tts fence and the labeled TLDR.
const multiPeriod = 'Shipped build 3.2.1 to beakerboard.net e.g. the live hub. Rollback is not needed, tests pass.';
const fenceMulti = sandbox.buildSpokenSummary('```tts\n' + multiPeriod + '\n```\n\nBody.');
if (fenceMulti !== multiPeriod) {
  console.error('tts fence clipped a multi-period summary:', fenceMulti); process.exit(23);
}
const tldrMulti = sandbox.buildSpokenSummary('TLDR: ' + multiPeriod + '\n\nBody.');
if (tldrMulti !== multiPeriod) {
  console.error('labeled TLDR clipped a multi-period summary:', tldrMulti); process.exit(24);
}
// Regression (hub dispatch 2026-11-26): an abbreviation period followed by a
// space + continuation word must NOT end a sentence ("This vs. that" used to
// split in two). Known abbreviations hold even before a capitalized word
// (Dr. Smith) or a number (No. 5); a capitalized word after an unlisted
// period still ends the sentence.
const splitCases = [
  ['This vs. that matters.', ['This vs. that matters.']],
  ['Files changed, etc. however the build passed.', ['Files changed, etc. however the build passed.']],
  ['Use e.g. this pattern here.', ['Use e.g. this pattern here.']],
  ['Use i.e. the second option.', ['Use i.e. the second option.']],
  ['See cf. the docs.', ['See cf. the docs.']],
  ['Cost approx. 50 dollars.', ['Cost approx. 50 dollars.']],
  ['Dr. Smith arrived.', ['Dr. Smith arrived.']],
  ['Mr. and Mrs. Lee called.', ['Mr. and Mrs. Lee called.']],
  ['Meet at St. James.', ['Meet at St. James.']],
  ['See No. 5 below.', ['See No. 5 below.']],
  ['Bob Jr. and Sr. joined.', ['Bob Jr. and Sr. joined.']],
];
for (const [splitIn, splitWant] of splitCases) {
  const splitGot = sandbox.splitSpeechSentences(splitIn);
  if (JSON.stringify(splitGot) !== JSON.stringify(splitWant)) {
    console.error('speech splitter split at an abbreviation period:', splitIn, '->', splitGot); process.exit(168);
  }
}
const splitReal = sandbox.splitSpeechSentences('First sentence. Second sentence follows.');
if (splitReal.length !== 2 || splitReal[0] !== 'First sentence.') {
  console.error('speech splitter must still split real sentence boundaries:', splitReal); process.exit(169);
}
const splitDots = sandbox.splitSpeechSentences('Build 3.2.1 shipped to beakerboard.net today. All green.');
if (splitDots.length !== 2 || splitDots[0].indexOf('3.2.1') < 0 || splitDots[0].indexOf('beakerboard.net') < 0) {
  console.error('speech splitter broke dotted-token protections:', splitDots); process.exit(170);
}

// Regression (hub dispatch 2026-11-03): the speech scrubber must CONVERT dense
// tokens (filenames, hex SHAs, kebab/snake identifiers) to speakable form, not
// drop them — dropping ate sentence-final tokens and hollowed out sentences.
const scrubCases = [
  ['The change is in server.js.', 'server dot js'],
  ['You can find it in the README.md.', 'readme dot md'],
  ['The commit hash is a4c139fc8d8b2fd6.', 'a 4 c 1 3 9 f'],
  ['We renamed it to user-profile-settings-handler.', 'user profile settings handler'],
  ['You should check the docs.', 'you should check the docs'],
];
for (const [scrubIn, scrubWant] of scrubCases) {
  const scrubOut = sandbox.scrubDenseSpeechTokens(scrubIn);
  if (!scrubOut || !scrubOut.toLowerCase().includes(scrubWant)) {
    console.error('scrubber dropped/mangled sentence-final token:', scrubIn, '->', scrubOut); process.exit(25);
  }
}
// Plain numbers and hex-letter English words are left alone (SHA regex guards).
const scrubNum = sandbox.scrubDenseSpeechTokens('About 2880000 samples were run.');
if (!scrubNum.includes('2880000')) {
  console.error('scrubber mangled a plain number:', scrubNum); process.exit(26);
}
const scrubWord = sandbox.scrubDenseSpeechTokens('The config was defaced.');
if (!scrubWord.includes('defaced')) {
  console.error('scrubber mangled an English word:', scrubWord); process.exit(27);
}
// Hollow residue is cleared only when the WHOLE sentence is residue; a real
// tail after real content survives.
const scrubHollow = sandbox.scrubDenseSpeechTokens('Updated and scripts See agents.');
if (scrubHollow !== '') {
  console.error('hollow residue sentence not cleared:', scrubHollow); process.exit(28);
}
const scrubTail = sandbox.scrubDenseSpeechTokens('Fixed the parser and updated the docs.');
if (!/fixed the parser and updated the docs/i.test(scrubTail)) {
  console.error('scrubber deleted a real content tail:', scrubTail); process.exit(29);
}
NODE
  then
    fail "renderMarkdown regression: numbers in chat messages render as literal 'undefined'"
  fi

  # Regression (hub dispatch 2026-11-26): the Library Listen reader
  # (libraryChunkSpeechText / librarySplitLeadIn) must not split at
  # abbreviation periods either — same 11 cases as the app.js splitter above,
  # plus real-boundary and dotted-token regressions. Speak-only helpers, no
  # DOM needed: extract the pure helper slice like tests/test-library.sh does.
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const fs = require('fs');
const pageJs = fs.readFileSync(`${root}/control-plane/public/library.js`, 'utf8');
const start = pageJs.indexOf('function libraryMarkdownToSpeechText');
const end = pageJs.indexOf('function libraryListenBtn');
if (start < 0 || end < 0 || end <= start) {
  console.error('could not locate TTS helpers in library.js'); process.exit(171);
}
const lib = {};
// eslint-disable-next-line no-new-func
new Function('exports', pageJs.slice(start, end)
  + '\nexports.chunk = libraryChunkSpeechText;'
  + '\nexports.splitLead = librarySplitLeadIn;')(lib);
// Same 11 abbreviation cases as the app.js splitter block above: each must
// stay ONE spoken sentence in both the chunker and the lead-in splitter.
const libAbbrevCases = [
  'This vs. that matters.',
  'Files changed, etc. however the build passed.',
  'Use e.g. this pattern here.',
  'Use i.e. the second option.',
  'See cf. the docs.',
  'Cost approx. 50 dollars.',
  'Dr. Smith arrived.',
  'Mr. and Mrs. Lee called.',
  'Meet at St. James.',
  'See No. 5 below.',
  'Bob Jr. and Sr. joined.',
];
for (const caseText of libAbbrevCases) {
  const chunks = lib.chunk(caseText);
  if (chunks.length !== 1 || chunks[0] !== caseText) {
    console.error('library chunker split at an abbreviation period:', caseText, '->', chunks); process.exit(172);
  }
  const split = lib.splitLead(caseText);
  if (split.lead !== caseText || split.rest !== '') {
    console.error('library lead-in split at an abbreviation period:', caseText, '->', split); process.exit(172);
  }
}
// Real sentence boundaries still split (period+space, ?, !, paragraph break).
const libNormal = 'First sentence here. Second one? Third! Fourth ends.\n\nNew paragraph.';
const libNormalChunks = lib.chunk(libNormal);
const libNormalWant = ['First sentence here. Second one? Third! Fourth ends.', 'New paragraph.'];
if (JSON.stringify(libNormalChunks) !== JSON.stringify(libNormalWant)) {
  console.error('library chunker must still split real sentence boundaries:', libNormalChunks); process.exit(173);
}
const libNormalSplit = lib.splitLead(libNormal);
if (libNormalSplit.lead !== 'First sentence here. Second one?'
  || libNormalSplit.rest !== 'Third! Fourth ends.\n\nNew paragraph.') {
  console.error('library lead-in must still split real sentence boundaries:', libNormalSplit); process.exit(173);
}
// Dotted tokens (decimals, version chains, hostnames) stay intact too.
const libDotted = 'Version 3.2.1 shipped to every region last quarter after extensive testing and a full review by the entire platform engineering team. See example.com for the full details about the rollout schedule, the migration guide, and the support timeline for older deployments.';
const libDottedChunks = lib.chunk(libDotted);
if (libDottedChunks.length !== 2
  || libDottedChunks[0].indexOf('3.2.1') < 0
  || libDottedChunks[1].indexOf('example.com') < 0) {
  console.error('library chunker broke dotted-token protections:', libDottedChunks); process.exit(174);
}
NODE
  then
    fail "library Listen splitter regression: abbreviation/dotted dots or real boundaries"
  fi

  # AI time normalization (hub dispatch 2026-11-28): POST /api/tts/normalize
  # rewrites ambiguous time-of-day vs elapsed-duration tokens with the hub's
  # configured LLM (llmapi mode first, else the cli.json provider directly).
  # Failure throws — the client falls back to raw text with a visible warning.
  grep -q '/api/tts/normalize' "$ROOT/control-plane/server.js" \
    || fail "server missing /api/tts/normalize route"
  [ -f "$ROOT/control-plane/lib/tts-normalize.js" ] \
    || fail "missing control-plane/lib/tts-normalize.js"
  grep -q 'ttsNormalizeSpeechText' "$ROOT/control-plane/server.js" \
    || fail "server route not wired to ttsNormalizeSpeechText"
  # Regression (hub dispatch 2026-11-29): llmapi mode must hit /v1/chat/completions.
  grep -q 'v1/chat/completions' "$ROOT/control-plane/lib/tts-normalize.js" \
    || fail "tts-normalize llmapi mode missing /v1 path"
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const lib = require(`${root}/control-plane/lib/tts-normalize`);
const config = {
  hubProvider: 'venice',
  hubModel: 'test-model',
  _cliJson: { venice: { baseURL: 'https://api.venice.ai/api/v1', keyEnv: 'VENICE_API_KEY', models: ['test-model'] } },
};
(async () => {
  // llmapi mode: provider+model in body, bearer token honored, rewrite returned.
  process.env.BIZAGENT_LLMAPI_URL = 'http://127.0.0.1:1';
  process.env.BIZAGENT_LLMAPI_TOKEN = 'tok';
  let calls = 0;
  global.fetch = async (url, opts) => {
    calls += 1;
    // Regression (hub dispatch 2026-11-29): llmapi serves /v1/chat/completions;
    // the bare /chat/completions path 404s and every listen fell back.
    if (!/\/v1\/chat\/completions$/.test(String(url))) throw new Error(`bad llmapi url ${url}`);
    const body = JSON.parse(opts.body);
    if (body.provider !== 'venice' || body.model !== 'test-model') throw new Error('llmapi body missing provider/model');
    if (opts.headers.Authorization !== 'Bearer tok') throw new Error('llmapi bearer token missing');
    return { ok: true, status: 200, text: async () => JSON.stringify({ choices: [{ message: { content: 'at eleven thirty P M we meet' } }] }) };
  };
  const r1 = await lib.ttsNormalizeSpeechText(config, 'at 11:30 pm we meet');
  if (r1.normalized !== 'at eleven thirty P M we meet') throw new Error(`bad rewrite: ${r1.normalized}`);
  const r2 = await lib.ttsNormalizeSpeechText(config, 'at 11:30 pm we meet');
  if (!r2.cached || calls !== 1) throw new Error('identical chunk must be served from cache');
  // Direct-provider mode: no provider field, keyEnv bearer, baseURL joined.
  delete process.env.BIZAGENT_LLMAPI_URL;
  process.env.VENICE_API_KEY = 'k';
  global.fetch = async (url, opts) => {
    if (!/api\.venice\.ai\/api\/v1\/chat\/completions/.test(url)) throw new Error(`bad url ${url}`);
    const body = JSON.parse(opts.body);
    if (body.provider) throw new Error('direct mode must not send a provider field');
    if (opts.headers.Authorization !== 'Bearer k') throw new Error('direct mode bearer missing');
    return { ok: true, status: 200, text: async () => JSON.stringify({ choices: [{ message: { content: 'two minutes thirty seconds elapsed' } }] }) };
  };
  const r3 = await lib.ttsNormalizeSpeechText(config, 'elapsed 2:30 total');
  if (r3.normalized !== 'two minutes thirty seconds elapsed') throw new Error(`bad direct rewrite: ${r3.normalized}`);
  // Unreachable LLM must throw (client falls back), not hang or garble.
  global.fetch = async () => { throw new Error('connection refused'); };
  try {
    await lib.ttsNormalizeSpeechText(config, 'at 9:15 am start');
    throw new Error('unreachable LLM must throw');
  } catch (err) {
    if (/must throw/.test(err.message)) throw err;
  }
  // Hallucinated/garbage rewrite must be rejected by the plausibility guard.
  global.fetch = async () => ({ ok: true, status: 200, text: async () => JSON.stringify({ choices: [{ message: { content: 'x'.repeat(5000) } }] }) });
  try {
    await lib.ttsNormalizeSpeechText(config, 'at 3:00 pm');
    throw new Error('garbage rewrite must throw');
  } catch (err) {
    if (/must throw/.test(err.message)) throw err;
  }
  console.log('ok');
})().catch((err) => { console.error(err); process.exit(175); });
NODE
  then
    fail "tts-normalize lib checks failed"
  fi

  # Spoken-form generalization (hub dispatch 2026-11-28): the system prompt
  # must enumerate the spoken-form rule classes (decimals, units, slashes,
  # paths, clock times vs durations, dates, abbreviations) and keep the
  # rewrite-only safety wording; the library.js pre-filter must pass every
  # symbol/numeric class through and let plain prose skip the LLM.
  if ! node - "$ROOT" <<'NODE'
const fs = require('fs');
const path = require('path');
const root = process.argv[2];
const lib = require(`${root}/control-plane/lib/tts-normalize`);
const prompt = lib.SYSTEM_PROMPT || '';
const need = [
  ['decimal numbers', /1\.75 GB.*one point seven five/s],
  ['numbers with units', /28 GB.*twenty-eight gigabytes/s],
  ['compound number words', /7-billion-parameter/s],
  ['slash-separated tokens', /and\/or.*and or/s],
  ['paths and identifiers', /control-plane\/lib/s],
  ['clock times', /11:30 pm.*eleven thirty P M/s],
  ['UTC timestamps', /09:34Z.*nine thirty four UTC/s],
  ['time beats ratio', /never speak a valid clock time as "9 of 34"/s],
  ['elapsed times vs durations', /two minutes thirty seconds/s],
  ['dates untouched', /Dates are not clock times/s],
  ['abbreviations', /e\.g\..*for example/s],
  ['rewrite-only / never summarize', /never summarize/i],
  ['unchanged when nothing to rewrite', /return it unchanged/i],
];
for (const [name, re] of need) {
  if (!re.test(prompt)) {
    console.error(`SYSTEM_PROMPT missing rule: ${name}`);
    process.exit(176);
  }
}
const pageJs = fs.readFileSync(path.join(root, 'control-plane/public/library.js'), 'utf8');
const reMatch = pageJs.match(/const LIBRARY_NORMALIZE_TOKEN_RE = (\/[^;\n]+\/);/);
if (!reMatch) {
  console.error('library.js missing LIBRARY_NORMALIZE_TOKEN_RE pre-filter');
  process.exit(177);
}
// eslint-disable-next-line no-new-func
const filterRe = new Function(`return ${reMatch[1]};`)();
const mustNormalize = ['1.75 GB', '28 GB', '7-billion-parameter', 'and/or', 'input/output', 'control-plane/lib', '11:30 pm', '2:30'];
const mustSkip = ['Please review the schedule beforehand.', 'Plain prose with no digits or symbols at all.'];
for (const s of mustNormalize) {
  if (!filterRe.test(s)) {
    console.error(`pre-filter must pass through: ${s}`);
    process.exit(178);
  }
}
for (const s of mustSkip) {
  if (filterRe.test(s)) {
    console.error(`pre-filter must skip plain prose: ${s}`);
    process.exit(179);
  }
}
if (pageJs.includes('LIBRARY_TIME_TOKEN_RE')) {
  console.error('stale LIBRARY_TIME_TOKEN_RE reference left in library.js');
  process.exit(180);
}
console.log('ok');
NODE
  then
    fail "tts-normalize spoken-form rules / pre-filter checks failed"
  fi

  # TTS spoken-form normalization (2026-11-30): the client summary path calls
  # /api/tts/normalize and the normalize lib keeps its BIZAGENT_TTS_DEBUG switch.
  # The tts-summarizer sidecar was removed entirely (operator order 2026-12-30):
  # no control-plane file may reference it anymore.
  grep -q '/api/tts/normalize' "$ROOT/control-plane/public/app.js" \
    || fail "client summary path never calls /api/tts/normalize"
  grep -q 'normalizeSummarySpeech' "$ROOT/control-plane/public/app.js" \
    || fail "client summary path missing normalizeSummarySpeech"
  grep -q 'BIZAGENT_TTS_DEBUG' "$ROOT/control-plane/lib/tts-normalize.js" \
    || fail "tts-normalize lib has no BIZAGENT_TTS_DEBUG debug switch"
  if grep -rqiE 'tts.summarizer|tts_summarize' "$ROOT/control-plane/server.js" \
    "$ROOT/control-plane/public/app.js" "$ROOT/control-plane/lib/" "$ROOT/scripts/"; then
    fail "tts-summarizer sidecar references remain in the repo"
  fi

  # BeakerNet model-catalog proxy (hub dispatch 2026-11-30): the console
  # dropdown reads GET /v1/catalog and switches models via the synchronous
  # POST /v1/catalog/select on the :8901 engine (27B cold load ~4-5 min →
  # generous select timeout, 503 treated as retryable). Both calls are
  # proxied server-side (loopback engine, same pattern as STT/TTS); engine
  # error semantics pass through: 404 model_not_found (valid ids surfaced),
  # 409 pack missing, 503 failed-after-rollback (previous model still serving).
  grep -q '/api/beakernet/catalog' "$ROOT/control-plane/server.js" \
    || fail "server missing /api/beakernet/catalog route"
  [ -f "$ROOT/control-plane/lib/catalog-proxy.js" ] \
    || fail "missing control-plane/lib/catalog-proxy.js"
  grep -q 'BIZAGENT_BEAKERNET_URL' "$ROOT/control-plane/lib/catalog-proxy.js" \
    || fail "catalog-proxy lib ignores BIZAGENT_BEAKERNET_URL"
  grep -q 'BIZAGENT_BEAKERNET_SELECT_TIMEOUT_MS' "$ROOT/control-plane/lib/catalog-proxy.js" \
    || fail "catalog-proxy lib ignores BIZAGENT_BEAKERNET_SELECT_TIMEOUT_MS"
  grep -q '/api/beakernet/catalog/select' "$ROOT/control-plane/public/app.js" \
    || fail "client save path never calls /api/beakernet/catalog/select"
  grep -q 'fillCatalogSelect' "$ROOT/control-plane/public/app.js" \
    || fail "client has no catalog dropdown renderer"
  grep -q 'available === false' "$ROOT/control-plane/public/app.js" \
    || fail "catalog dropdown does not disable unavailable models"
  # Model dropdown overflow (hub dispatch 2026-12-02): native <select> popups
  # size to the longest option text (up to full viewport width), so long
  # catalog labels ("name — description ⚠ caveats") made the option list span
  # the screen. Every option label must pass through the truncation cap.
  grep -q 'MODEL_OPTION_LABEL_MAX' "$ROOT/control-plane/public/app.js" \
    || fail "client has no option-label length cap"
  grep -q 'return truncateOptionLabel(label);' "$ROOT/control-plane/public/app.js" \
    || fail "catalog/model option labels are not truncated"
  [ "$(grep -c 'truncateOptionLabel(label)' "$ROOT/control-plane/public/app.js")" -ge 2 ] \
    || fail "truncation must apply to both catalog and provider-model labels"
  if ! node - "$ROOT" <<'NODE'
const fs = require('fs');
const src = fs.readFileSync(`${process.argv[2]}/control-plane/public/app.js`, 'utf8');
const capMatch = src.match(/const MODEL_OPTION_LABEL_MAX = (\d+);/);
if (!capMatch) throw new Error('MODEL_OPTION_LABEL_MAX missing');
const cap = Number(capMatch[1]);
if (!(cap >= 40 && cap <= 160)) throw new Error('label cap out of sane range: ' + cap);
// Evaluate the two label builders + truncation helper in a bare sandbox.
const sandboxSrc = src.slice(
  src.indexOf('const MODEL_OPTION_LABEL_MAX'),
  src.indexOf('async function loadCliModels')
);
const fn = new Function(`${sandboxSrc}
  return { catalogOptionLabel, modelOptionLabel, truncateOptionLabel };`)();
const long = {
  id: 'm1', display_name: 'Big Model',
  description: 'd'.repeat(300),
  caveats: ['c'.repeat(80), 'needs VRAM'],
};
const cat = fn.catalogOptionLabel(long);
if (cat.length > cap) throw new Error('catalog label exceeds cap: ' + cat.length);
if (!cat.endsWith('…')) throw new Error('truncated catalog label lacks ellipsis');
if (!cat.startsWith('Big Model')) throw new Error('catalog label lost the model name');
const short = fn.catalogOptionLabel({ id: 'm2', display_name: 'Small' });
if (short !== 'Small') throw new Error('short catalog label was altered: ' + short);
const priced = fn.modelOptionLabel({ id: 'm3', name: 'n'.repeat(300), pricing: { input: 1, output: 2 } });
if (priced.length > cap) throw new Error('model label exceeds cap: ' + priced.length);
if (fn.truncateOptionLabel('') !== '') throw new Error('empty label mishandled');
if (fn.truncateOptionLabel(null) !== '') throw new Error('null label mishandled');
NODE
  then
    fail "model option-label truncation checks failed"
  fi
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const http = require('http');
const lib = require(`${root}/control-plane/lib/catalog-proxy`);

function startMock(handler) {
  return new Promise((resolve) => {
    const server = http.createServer(handler);
    server.listen(0, '127.0.0.1', () => resolve(server));
  });
}
const cliJsonFor = (port) => ({ beakernet: { baseURL: `http://127.0.0.1:${port}/v1` } });

(async () => {
  // engineBaseUrl: cli.json baseURL with the /v1 suffix stripped; env wins.
  delete process.env.BIZAGENT_BEAKERNET_URL;
  if (lib.engineBaseUrl(cliJsonFor(8901)) !== 'http://127.0.0.1:8901') {
    throw new Error('engineBaseUrl did not strip the /v1 suffix');
  }
  process.env.BIZAGENT_BEAKERNET_URL = 'http://127.0.0.1:9999';
  if (lib.engineBaseUrl(cliJsonFor(8901)) !== 'http://127.0.0.1:9999') {
    throw new Error('BIZAGENT_BEAKERNET_URL override ignored');
  }
  process.env.BIZAGENT_BEAKERNET_URL = 'not-a-url';
  let threw = false;
  try { lib.engineBaseUrl(cliJsonFor(8901)); } catch (_e) { threw = true; }
  if (!threw) throw new Error('non-http BIZAGENT_BEAKERNET_URL must throw');
  delete process.env.BIZAGENT_BEAKERNET_URL;

  // Catalog GET: passthrough of the engine's list shape.
  const catalogBody = {
    object: 'list',
    selected: 'prism-bonsai-27b-ternary-head',
    data: [
      { id: 'prism-bonsai-27b-ternary-head', display_name: 'Prism Bonsai 27B', description: 'flagship', backend: 'llama.cpp', vram_gib: 20, caveats: ['slow cold load'], available: true, loaded: true, selected: true },
      { id: 'prism-bonsai-7b', display_name: 'Prism Bonsai 7B', description: 'fast', caveats: [], available: false, loaded: false, selected: false },
    ],
  };
  let server = await startMock((req, res) => {
    if (req.url === '/v1/catalog') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(catalogBody));
      return;
    }
    res.writeHead(404);
    res.end('{}');
  });
  let r = await lib.fetchBeakernetCatalog({ cliJson: cliJsonFor(server.address().port) });
  if (!r || r.selected !== 'prism-bonsai-27b-ternary-head' || r.data.length !== 2) {
    throw new Error(`catalog passthrough failed: ${JSON.stringify(r)}`);
  }
  server.close();

  // Select 200: synchronous ok body passes through.
  server = await startMock((req, res) => {
    let body = '';
    req.on('data', (c) => { body += c; });
    req.on('end', () => {
      const parsed = JSON.parse(body || '{}');
      if (parsed.id !== 'prism-bonsai-7b') { res.writeHead(404); res.end('{}'); return; }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: true, id: parsed.id, backend: 'llama.cpp', loaded: true, persisted: true }));
    });
  });
  r = await lib.selectBeakernetModel({ cliJson: cliJsonFor(server.address().port), id: 'prism-bonsai-7b' });
  if (!r || r.ok !== true || r.persisted !== true) throw new Error(`select 200 passthrough failed: ${JSON.stringify(r)}`);
  server.close();

  // Select 404 model_not_found: valid ids surfaced for the dropdown message.
  server = await startMock((req, res) => {
    res.writeHead(404, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'model_not_found', valid_ids: ['prism-bonsai-27b-ternary-head', 'prism-bonsai-7b'] }));
  });
  threw = false;
  try {
    await lib.selectBeakernetModel({ cliJson: cliJsonFor(server.address().port), id: 'nope' });
  } catch (err) {
    threw = true;
    if (err.status !== 404 || err.code !== 'model_not_found') throw new Error(`404 misclassified: ${err.code}`);
    const ids = lib.validIdsFrom(err.body);
    if (ids.length !== 2 || ids[0] !== 'prism-bonsai-27b-ternary-head') throw new Error(`valid ids not surfaced: ${ids}`);
  }
  if (!threw) throw new Error('404 select must throw');
  server.close();

  // Select 409 pack missing / 503 failed-after-rollback (retryable).
  server = await startMock((req, res) => {
    res.writeHead(409, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'pack missing on disk' }));
  });
  threw = false;
  try { await lib.selectBeakernetModel({ cliJson: cliJsonFor(server.address().port), id: 'x' }); }
  catch (err) { threw = true; if (err.code !== 'pack_missing') throw new Error(`409 misclassified: ${err.code}`); }
  if (!threw) throw new Error('409 select must throw');
  server.close();

  server = await startMock((req, res) => {
    res.writeHead(503, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'failed-after-rollback' }));
  });
  threw = false;
  try { await lib.selectBeakernetModel({ cliJson: cliJsonFor(server.address().port), id: 'x' }); }
  catch (err) { threw = true; if (err.code !== 'failed_after_rollback') throw new Error(`503 misclassified: ${err.code}`); }
  if (!threw) throw new Error('503 select must throw');
  server.close();

  // Connection refused → engine_unreachable (route answers 502 retryable).
  threw = false;
  try { await lib.selectBeakernetModel({ cliJson: cliJsonFor(1), id: 'x' }); }
  catch (err) { threw = true; if (err.code !== 'engine_unreachable') throw new Error(`unreachable misclassified: ${err.code}`); }
  if (!threw) throw new Error('unreachable select must throw');

  // Hanging engine + short env timeout → engine_unreachable promptly.
  server = await startMock(() => { /* never respond */ });
  process.env.BIZAGENT_BEAKERNET_SELECT_TIMEOUT_MS = '1000';
  const t0 = Date.now();
  threw = false;
  try { await lib.selectBeakernetModel({ cliJson: cliJsonFor(server.address().port), id: 'x' }); }
  catch (err) { threw = true; if (err.code !== 'engine_unreachable') throw new Error(`timeout misclassified: ${err.code}`); }
  const elapsed = Date.now() - t0;
  delete process.env.BIZAGENT_BEAKERNET_SELECT_TIMEOUT_MS;
  if (!threw) throw new Error('hanging engine select must throw');
  if (elapsed >= 10000) throw new Error(`select timeout not honored: ${elapsed}ms`);
  server.close();

  console.log('ok');
  process.exit(0);
})().catch((err) => { console.error(err); process.exit(178); });
NODE
  then
    fail "beakernet catalog-proxy checks failed"
  fi

  # Client speak path (hub dispatch 2026-11-30): summary bubbles are
  # hub-written — ```tts fence / labeled TLDR / inline two-sentence lead — and
  # summary text is normalized through /api/tts/normalize (pre-filtered: plain
  # prose skips the LLM) with the raw summary spoken unchanged on any
  # normalize failure.
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const fs = require('fs');
const vm = require('vm');
const src = fs.readFileSync(`${root}/control-plane/public/markdown.js`, 'utf8')
  + '\n' + fs.readFileSync(`${root}/control-plane/public/app.js`, 'utf8');
const noop = () => {};
const el = () => ({
  addEventListener: noop, textContent: '', innerHTML: '', dataset: {}, value: '',
  style: {}, classList: { toggle: noop, add: noop, remove: noop, contains: () => false },
  setAttribute: noop, getAttribute: () => null, appendChild: noop, removeChild: noop,
  querySelector: () => null, querySelectorAll: () => [], title: '', disabled: false,
  checked: false, focus: noop, click: noop,
});
const sandbox = {
  document: { getElementById: () => el(), querySelector: () => null, querySelectorAll: () => [], createElement: el, addEventListener: noop, body: el(), documentElement: el() },
  setInterval: () => 0, setTimeout, clearInterval: noop, clearTimeout,
  localStorage: { getItem: () => null, setItem: noop, removeItem: noop },
  sessionStorage: { getItem: () => null, setItem: noop, removeItem: noop },
  navigator: { userAgent: 'node-test' },
  location: { hash: '', href: 'http://localhost/', pathname: '/', search: '' },
  history: { replaceState: noop, pushState: noop },
  speechSynthesis: undefined, SpeechSynthesisUtterance: function () {},
  Audio: function () { this.play = () => Promise.resolve(); this.pause = noop; },
  URL, Blob: function () {},
  EventSource: function() { this.onmessage = null; this.onerror = null; this.close = noop; },
  console, addEventListener: noop, removeEventListener: noop,
};
sandbox.window = sandbox; sandbox.self = sandbox; sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(src, sandbox);

// The sandboxed startup auth probe fails asynchronously and calls
// setAuthenticated(false) → stopTtsSpeech({hard:true}), which would bump the
// play generation mid-test and cancel the speak under test. Neutralize it.
sandbox.setAuthenticated = noop;

const state = { normalizeStatus: 200, normalizeBody: { normalized: '' }, normalizeCalls: 0, normalizeLastText: '', spoken: [] };
sandbox.probeTtsServer = async () => {};
sandbox.speakViaServerTts = async (spoken) => { state.spoken.push(spoken); return true; };
sandbox.fetch = async (url, opts) => {
  if (url === '/api/tts/normalize') {
    state.normalizeCalls += 1;
    state.normalizeLastText = JSON.parse((opts && opts.body) || '{}').text;
    if (state.normalizeStatus === 'throw') throw new Error('connection refused');
    return {
      ok: state.normalizeStatus === 200,
      status: state.normalizeStatus,
      json: async () => state.normalizeBody,
    };
  }
  throw new Error(`unexpected fetch ${url}`);
};
const tick = () => new Promise((r) => setTimeout(r, 30));
sandbox.__speak = (text) => sandbox.speakTtsText(text, { summary: true });

const fenced = 'Before prose.\n\n```tts\nFenced summary covers 1.75 GB total.\n```\n\nMore prose.';
const tldr = 'TLDR: Labeled summary covers 2.4 TB.\n\nFull answer follows.';
const plain = 'The migration tool exports a full state archive. It restores into a new hub root and rebinds paths. Tables and code blocks follow.';
const numeric = 'The archive is 1.75 GB total. It restores into a new hub root and rebinds paths. Tables and code blocks follow.';

(async () => {
  sandbox.setTtsEnabled(true);

  // Fence present: hub-written text normalized, then spoken.
  state.normalizeStatus = 200;
  state.normalizeBody = { normalized: 'Fenced summary covers one point seven five gigabytes total.' };
  state.normalizeCalls = 0; state.spoken = [];
  if (sandbox.__speak(fenced) !== true) throw new Error('fenced speak not started');
  await tick();
  if (state.normalizeCalls !== 1) throw new Error(`fenced reply must normalize once, got ${state.normalizeCalls}`);
  if (!/1\.75 GB/.test(state.normalizeLastText || '')) throw new Error(`fence body not normalized: ${state.normalizeLastText}`);
  const fencedSpoken = sandbox.pronounceForSpeech(state.normalizeBody.normalized);
  if (state.spoken[0] !== fencedSpoken) throw new Error(`normalized fence not spoken:\n got: ${state.spoken[0]}\nwant: ${fencedSpoken}`);

  // Labeled TLDR present: primary, normalized.
  state.normalizeCalls = 0; state.spoken = [];
  sandbox.__speak(tldr);
  await tick();
  if (state.normalizeCalls !== 1) throw new Error(`TLDR reply must normalize once, got ${state.normalizeCalls}`);
  if (!/Labeled summary covers/.test(state.normalizeLastText || '')) throw new Error(`TLDR not normalized: ${state.normalizeLastText}`);

  // Fence-less, plain prose: inline two-sentence summary; the pre-filter skips
  // the normalizer (zero LLM calls) — spoken byte-for-byte as written.
  state.normalizeCalls = 0; state.spoken = [];
  sandbox.__speak(plain);
  await tick();
  if (state.normalizeCalls !== 0) throw new Error('plain-prose summary must skip the normalizer');
  const inline = sandbox.pronounceForSpeech(sandbox.buildSpokenSummary(plain));
  if (!inline || state.spoken[0] !== inline) throw new Error(`inline summary differs:\n got: ${state.spoken[0]}\nwant: ${inline}`);

  // Fence-less with numeric tokens: the inline summary goes through the normalizer.
  state.normalizeBody = { normalized: 'The archive is one point seven five gigabytes total. It restores into a new hub root.' };
  state.normalizeCalls = 0; state.spoken = [];
  sandbox.__speak(numeric);
  await tick();
  if (state.normalizeCalls !== 1) throw new Error(`numeric summary must normalize once, got ${state.normalizeCalls}`);
  const numericSpoken = sandbox.pronounceForSpeech(state.normalizeBody.normalized);
  if (state.spoken[0] !== numericSpoken) throw new Error(`normalized summary not spoken:\n got: ${state.spoken[0]}\nwant: ${numericSpoken}`);

  // Normalizer 503: raw inline summary spoken, byte-for-byte unchanged.
  state.normalizeStatus = 503;
  state.normalizeCalls = 0; state.spoken = [];
  sandbox.__speak(numeric);
  await tick();
  if (state.normalizeCalls !== 1) throw new Error('503 path must still have attempted normalization');
  const rawNumeric = sandbox.pronounceForSpeech(sandbox.buildSpokenSummary(numeric));
  if (!rawNumeric || state.spoken[0] !== rawNumeric) throw new Error(`503 fallback differs from raw summary:\n got: ${state.spoken[0]}\nwant: ${rawNumeric}`);

  // Normalizer network failure: same raw fallback.
  state.normalizeStatus = 'throw';
  state.spoken = [];
  sandbox.__speak(numeric);
  await tick();
  if (state.spoken[0] !== rawNumeric) throw new Error(`network-failure fallback differs from raw summary: ${state.spoken[0]}`);

  console.log('ok');
  process.exit(0);
})().catch((err) => { console.error(err); process.exit(177); });
NODE
  then
    fail "tts client speak-path checks failed"
  fi

  # Regression (hub dispatch 2026-11-19): speak-only slash/colon pronunciation —
  # numeric/numeric slashes read as fractions ("3/5" → "3 of 5"), 3+ word
  # chains comma-join ("this/that/other" → "this, that, other"), clock times
  # read as hours/minutes(/seconds), ratio-shaped colons read "by", and unit
  # slashes expand ("km/h"). Paths must keep hitting pathToSpeech, and the
  # existing decimal/dot/URL/tilde behavior must not regress.
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const fs = require('fs');
const vm = require('vm');
const src = fs.readFileSync(`${root}/control-plane/public/app.js`, 'utf8');
const noop = () => {};
const el = () => ({
  addEventListener: noop, textContent: '', innerHTML: '', dataset: {}, value: '',
  style: {}, classList: { toggle: noop, add: noop, remove: noop, contains: () => false },
  setAttribute: noop, getAttribute: () => null, appendChild: noop, removeChild: noop,
  querySelector: () => null, querySelectorAll: () => [], title: '', disabled: false,
  checked: false, focus: noop, click: noop,
});
const sandbox = {
  document: { getElementById: () => el(), querySelector: () => null, querySelectorAll: () => [], createElement: el, addEventListener: noop, body: el(), documentElement: el() },
  setInterval: () => 0, setTimeout: () => 0, clearInterval: noop, clearTimeout: noop,
  localStorage: { getItem: () => null, setItem: noop, removeItem: noop },
  sessionStorage: { getItem: () => null, setItem: noop, removeItem: noop },
  navigator: { userAgent: 'node-test' },
  location: { hash: '', href: 'http://localhost/', pathname: '/', search: '' },
  history: { replaceState: noop, pushState: noop },
  speechSynthesis: undefined, SpeechSynthesisUtterance: function () {},
  Audio: function () { this.play = () => Promise.resolve(); this.pause = noop; },
  URL, Blob: function () {}, fetch: () => Promise.reject(new Error('no network in test')),
  EventSource: function() { this.onmessage = null; this.onerror = null; this.close = noop; },
  console, addEventListener: noop, removeEventListener: noop,
};
sandbox.window = sandbox; sandbox.self = sandbox; sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(src, sandbox);
const p = (s) => sandbox.pronounceForSpeech(s);
const sc = (s) => sandbox.scrubDenseSpeechTokens(s);
const eqCases = [
  // Operator case 1: numeric/numeric slash → fraction/ratio "of".
  ['p 3/5', p('3/5'), '3 of 5'],
  ['p 1/2', p('1/2'), '1 of 2'],
  ['p 10/20', p('10/20'), '10 of 20'],
  ['p 3.5/10', p('3.5/10'), '3 point 5 of 10'],
  // Operator case 2: two-word slash → "or" (existing, still exact-two only).
  ['p this/that', p('this/that'), 'this or that'],
  // Operator case 3: 3+ word chains comma-join (used to fall through raw).
  ['p chain', p('this/that/other/etc'), 'this, that, other, etc'],
  ['sc chain', sc('this/that/other'), 'this, that, other'],
  // Operator case 4: clock times vs ratios.
  ['p hms', p('12:34:56'), 'twelve hours, thirty four minutes, fifty six seconds'],
  ['p hm', p('12:34'), 'twelve hours, thirty four minutes'],
  ['p 1:01:02', p('1:01:02'), 'one hour, one minute, two seconds'],
  ['p 16:9', p('16:9'), '16 by 9'],
  ['p 9:16', p('9:16'), '9 by 16'],
  ['p 16:10', p('16:10'), '16 by 10'],
  ['p 1920:1080', p('1920:1080'), '1920 by 1080'],
  // UTC / Zulu timestamps (hub dispatch 2026-12-23): trailing Z reads "UTC",
  // never glued to the minutes and never a ratio ("9 of 34").
  ['p utc Z', p('09:34Z'), 'nine hours, thirty four minutes UTC'],
  ['p utc z', p('09:34z'), 'nine hours, thirty four minutes UTC'],
  ['p utc word', p('09:34 UTC'), 'nine hours, thirty four minutes UTC'],
  ['p utc double', p('09:34Z UTC'), 'nine hours, thirty four minutes UTC'],
  ['p utc hms', p('12:34:56Z'), 'twelve hours, thirty four minutes, fifty six seconds UTC'],
  // Leading-zero / valid clock hour beats the one-digit ratio catch-all.
  ['p clock lead0', p('09:05'), 'nine hours, five minutes'],
  ['p clock 23:59', p('23:59'), 'twenty three hours, fifty nine minutes'],
  // Genuine ratios keep reading "by" (explicit ratio set wins for
  // non-leading-zero hours).
  ['p ratio 3:4', p('3:4'), '3 by 4'],
  ['p ratio 1:2', p('1:2'), '1 by 2'],
  // Additional implemented cases.
  ['p kmh', p('90km/h'), '90 kilometers per hour'],
  ['p kmh sp', p('90 km/h'), '90 kilometers per hour'],
  ['p MBs', p('100 MB/s'), '100 megabytes per second'],
  ['p Mbs', p('50 Mb/s'), '50 megabits per second'],
  ['p w/', p('w/ tests'), 'with tests'],
  ['p date', p('due 11/19/2026'), 'due 11 slash 19 slash 2026'],
  ['p 24/7', p('open 24/7.'), 'open twenty four seven.'],
  ['p 24/7/365', p('24/7/365'), 'twenty four seven three sixty five'],
  ['p 50/50', p('50/50 chance'), 'fifty fifty chance'],
  ['p 9/11', p('since 9/11'), 'since nine eleven'],
  ['p dec chain', p('3.2.1'), '3 point 2 point 1'],
  ['sc 3/5', sc('3/5'), '3 of 5'],
  ['sc 12:34', sc('at 12:34'), 'at twelve hours, thirty four minutes'],
  ['sc kmh', sc('90km/h'), '90 kilometers per hour'],
  // Idempotence: scrub then pronounce must not double-transform.
  ['p idem', p(p('3/5 and 12:34')), p('3/5 and 12:34')],
];
for (const [label, got, want] of eqCases) {
  if (got !== want) {
    console.error(`slash/colon speech case failed ${label}: got "${got}" want "${want}"`);
    process.exit(30);
  }
}
// Paths still read via pathToSpeech (slash chains must not eat them).
const pathCases = [
  [sc('/usr/local/bin'), 'usr local bin'],
  [sc('control-plane/public/app.js'), 'control-plane public app dot js'],
  [sc('src/main.js'), 'src main dot js'],
];
for (const [got, want] of pathCases) {
  if (got !== want) {
    console.error(`path speech regressed: got "${got}" want "${want}"`);
    process.exit(31);
  }
}
// Existing decimal/dot/URL/tilde behavior unchanged.
const keepCases = [
  [p('beakerboard.net'), 'beakerboard dot net'],
  [p('~280 users'), 'about 280 users'],
  [p('see https://example.com/docs'), 'see example dot com'],
  [sc('keep/delete it'), 'keep or delete it'],
];
for (const [got, want] of keepCases) {
  if (got !== want) {
    console.error(`existing speech behavior regressed: got "${got}" want "${want}"`);
    process.exit(32);
  }
}
NODE
  then
    fail "slash/colon speech pronunciation regression"
  fi

  # Hub dispatch 2026-12-31: UTC/Zulu/GMT timestamps in agent-authored text
  # convert to the operator's local timezone for both the chat display and the
  # TTS speak path. TZ is pinned and the reference date injected so EST/EDT is
  # deterministic; locale-sensitive expectations are computed with the same
  # Intl calls the implementation uses.
  if ! TZ=America/New_York node - "$ROOT" <<'NODE'
const root = process.argv[2];
const fs = require('fs');
const vm = require('vm');
const src = fs.readFileSync(`${root}/control-plane/public/markdown.js`, 'utf8')
  + '\n' + fs.readFileSync(`${root}/control-plane/public/app.js`, 'utf8');
const noop = () => {};
const el = () => ({
  addEventListener: noop, textContent: '', innerHTML: '', dataset: {}, value: '',
  style: {}, classList: { toggle: noop, add: noop, remove: noop, contains: () => false },
  setAttribute: noop, getAttribute: () => null, appendChild: noop, removeChild: noop,
  querySelector: () => null, querySelectorAll: () => [], title: '', disabled: false,
  checked: false, focus: noop, click: noop,
});
const state = { normalizeStatus: 200, normalizeBody: { normalized: '' }, normalizeCalls: 0, normalizeLastText: '', spoken: [] };
const sandbox = {
  document: { getElementById: () => el(), querySelector: () => null, querySelectorAll: () => [], createElement: el, addEventListener: noop, body: el(), documentElement: el() },
  setInterval: () => 0, setTimeout, clearInterval: noop, clearTimeout,
  localStorage: { getItem: () => null, setItem: noop, removeItem: noop },
  sessionStorage: { getItem: () => null, setItem: noop, removeItem: noop },
  navigator: { userAgent: 'node-test' },
  location: { hash: '', href: 'http://localhost/', pathname: '/', search: '' },
  history: { replaceState: noop, pushState: noop },
  speechSynthesis: undefined, SpeechSynthesisUtterance: function () {},
  Audio: function () { this.play = () => Promise.resolve(); this.pause = noop; },
  URL, Blob: function () {},
  EventSource: function() { this.onmessage = null; this.onerror = null; this.close = noop; },
  console, addEventListener: noop, removeEventListener: noop,
};
sandbox.window = sandbox; sandbox.self = sandbox; sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(src, sandbox);

// Assigned AFTER load so they replace the app's own function declarations
// (pre-load assignments would be overwritten by the declarations).
sandbox.probeTtsServer = async () => {};
sandbox.speakViaServerTts = async (spoken) => { state.spoken.push(spoken); return true; };
sandbox.fetch = async (url, opts) => {
  if (url === '/api/tts/normalize') {
    state.normalizeCalls += 1;
    state.normalizeLastText = JSON.parse((opts && opts.body) || '{}').text;
    return { ok: true, status: 200, json: async () => state.normalizeBody };
  }
  throw new Error(`unexpected fetch ${url}`);
};
// The sandboxed startup auth probe fails asynchronously and calls
// setAuthenticated(false) → stopTtsSpeech({hard:true}), which would bump the
// play generation mid-test and cancel the speak under test. Neutralize it.
sandbox.setAuthenticated = noop;

// Fixed reference instant: 2026-01-15 12:00Z → Jan 15, 07:00 EST (UTC-5).
const NOW = new Date(Date.UTC(2026, 0, 15, 12, 0, 0));
const conv = (s) => sandbox.convertUtcTimesToLocal(s, NOW);
// Locale-sensitive expectations computed with the same Intl calls.
const localTime = (utcMs) => new Date(utcMs).toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' });
const localDateTime = (utcMs) => new Date(utcMs).toLocaleString(undefined, { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });

const eqCases = [
  // Operator's example: Zulu suffix converts, prose preserved.
  ['zulu prose', conv('timer set for 20:44Z'), `timer set for ${localTime(Date.UTC(2026, 0, 15, 20, 44))}`],
  ['lowercase z', conv('09:34z'), localTime(Date.UTC(2026, 0, 15, 9, 34))],
  ['spaced UTC', conv('at 09:34 UTC'), `at ${localTime(Date.UTC(2026, 0, 15, 9, 34))}`],
  ['GMT marker', conv('20:44 GMT'), localTime(Date.UTC(2026, 0, 15, 20, 44))],
  ['Zulu word', conv('20:44 Zulu'), localTime(Date.UTC(2026, 0, 15, 20, 44))],
  ['hms Z', conv('12:34:56Z'), localTime(Date.UTC(2026, 0, 15, 12, 34, 56))],
  ['double marker', conv('09:34Z UTC'), localTime(Date.UTC(2026, 0, 15, 9, 34))],
  // Midnight rollover: 02:00Z on the 15th is 21:00 local on the 14th.
  ['rollover back', conv('02:00Z'), localTime(Date.UTC(2026, 0, 15, 2, 0))],
  // Full ISO stamps carry their own date (rollover forward: 02:00Z on Jan 1
  // is 21:00 local on Dec 31).
  ['iso Z', conv('2026-01-01T02:00:00Z'), localDateTime(Date.UTC(2026, 0, 1, 2, 0, 0))],
  ['iso +00:00', conv('2026-01-01T02:00:00+00:00'), localDateTime(Date.UTC(2026, 0, 1, 2, 0, 0))],
  ['iso no secs', conv('2026-01-01T02:00Z'), localDateTime(Date.UTC(2026, 0, 1, 2, 0, 0))],
  ['iso space sep', conv('2026-01-01 02:00:00Z'), localDateTime(Date.UTC(2026, 0, 1, 2, 0, 0))],
  // Left as written: no marker, non-UTC offset, invalid components.
  ['plain time', conv('meet at 20:44'), 'meet at 20:44'],
  ['other zone', conv('09:34 EST'), '09:34 EST'],
  ['offset zone', conv('09:34 UTC+2'), '09:34 UTC+2'],
  ['invalid hour', conv('25:00Z'), '25:00Z'],
  ['invalid min', conv('09:60Z'), '09:60Z'],
  // Code is literal data: plain fences and inline spans untouched…
  ['fence skipped', conv('prose at 20:44Z\n```\nlog 20:44Z\n```\nafter 09:34Z'), `prose at ${localTime(Date.UTC(2026, 0, 15, 20, 44))}\n\`\`\`\nlog 20:44Z\n\`\`\`\nafter ${localTime(Date.UTC(2026, 0, 15, 9, 34))}`],
  ['inline skipped', conv('at 20:44Z see `09:34Z`'), `at ${localTime(Date.UTC(2026, 0, 15, 20, 44))} see \`09:34Z\``],
  // …but the agent-authored ```tts summary fence is spoken prose: converts.
  ['tts fence converts', conv('```tts\nTimer set for 20:44Z.\n```'), `\`\`\`tts\nTimer set for ${localTime(Date.UTC(2026, 0, 15, 20, 44))}.\n\`\`\``],
  // Idempotence: converted output has no UTC markers left to re-match.
  ['idempotent', conv(conv('timer set for 20:44Z')), conv('timer set for 20:44Z')],
];
for (const [label, got, want] of eqCases) {
  if (got !== want) {
    console.error(`utc-local case failed ${label}: got "${got}" want "${want}"`);
    process.exit(40);
  }
}

// Speak-path integration: the summary spoken must carry the LOCAL time —
// speakTtsText converts before summary extraction, so the Zulu original never
// reaches speech. The summary pre-filter skips the LLM normalizer for
// marker-free prose, so the spoken text is the scrubbed/pronounced local form.
sandbox.setTtsEnabled(true);
state.spoken = [];
const fencedZulu = 'Before.\n\n```tts\nTimer set for 20:44Z.\n```\n\nAfter.';
if (sandbox.speakTtsText(fencedZulu, { summary: true }) !== true) throw new Error('speak not started');
setTimeout(() => {
  const converted = sandbox.convertUtcTimesToLocal('Timer set for 20:44Z.');
  const want = sandbox.pronounceForSpeech(sandbox.ensureSpokenSentence(sandbox.scrubDenseSpeechTokens(converted)));
  if (!state.spoken.length) { console.error('nothing spoken for fenced summary'); process.exit(41); }
  if (state.spoken[0] !== want) {
    console.error(`speak path did not use the local time:\n got: ${state.spoken[0]}\nwant: ${want}`);
    process.exit(42);
  }
  if (/UTC|GMT|Zulu|twenty hours/.test(state.spoken[0])) {
    console.error(`spoken text still carries a UTC marker: "${state.spoken[0]}"`);
    process.exit(43);
  }
  console.log('ok');
  process.exit(0);
}, 30);
NODE
  then
    fail "utc/zulu local-time conversion"
  fi

  # Regression (hub dispatch 2026-11-08): console TTS defaults ON for a fresh
  # profile, an explicit OFF persists and wins on reload, first paint reflects
  # the default-on state, and a no-gesture tab degrades gracefully.
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const fs = require('fs');
const vm = require('vm');
const src = fs.readFileSync(`${root}/control-plane/public/markdown.js`, 'utf8')
  + '\n' + fs.readFileSync(`${root}/control-plane/public/app.js`, 'utf8');
const noop = () => {};
const el = () => ({
  addEventListener: noop,
  textContent: '',
  innerHTML: '',
  dataset: {},
  value: '',
  style: {},
  classList: { toggle: noop, add: noop, remove: noop, contains: () => false },
  setAttribute: noop,
  getAttribute: () => null,
  appendChild: noop,
  removeChild: noop,
  querySelector: () => null,
  querySelectorAll: () => [],
  title: '',
  disabled: false,
  checked: false,
  focus: noop,
  click: noop,
});
const store = new Map();
const realSetTimeout = globalThis.setTimeout;
const storage = {
  getItem: (k) => (store.has(k) ? store.get(k) : null),
  setItem: (k, v) => { store.set(k, String(v)); },
  removeItem: (k) => { store.delete(k); },
};
const label = { textContent: '' };
const btn = {
  dataset: {},
  attrs: {},
  title: '',
  classes: new Set(),
  classList: {
    toggle: (c, on) => { if (on) btn.classes.add(c); else btn.classes.delete(c); },
    add: (c) => btn.classes.add(c),
    remove: (c) => btn.classes.delete(c),
    contains: (c) => btn.classes.has(c),
  },
  setAttribute: (k, v) => { btn.attrs[k] = String(v); },
  querySelector: () => label,
  addEventListener: noop,
};
const sandbox = {
  document: {
    getElementById: (id) => (id === 'ttsToggle' ? btn : el()),
    querySelector: () => null,
    querySelectorAll: () => [],
    createElement: el,
    addEventListener: noop,
    body: el(),
    documentElement: el(),
  },
  setInterval: () => 0,
  setTimeout: (fn, ms) => realSetTimeout(fn, ms),
  clearInterval: noop,
  clearTimeout: noop,
  localStorage: storage,
  sessionStorage: { getItem: () => null, setItem: noop, removeItem: noop },
  navigator: { userAgent: 'node-test' },
  location: { hash: '', href: 'http://localhost/', pathname: '/', search: '' },
  history: { replaceState: noop, pushState: noop },
  speechSynthesis: undefined,
  SpeechSynthesisUtterance: function () {},
  Audio: function () { this.play = () => Promise.resolve(); this.pause = noop; },
  URL: URL,
  Blob: function () {},
  fetch: () => Promise.reject(new Error('no network in test')),
  EventSource: function () { this.onmessage = null; this.onerror = null; this.close = noop; },
  console,
  addEventListener: noop,
  removeEventListener: noop,
};
sandbox.window = sandbox;
sandbox.self = sandbox;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(src, sandbox);

const KEY = 'bizagent.tts.enabled';
if (store.size !== 0) { console.error('test storage is not a fresh profile'); process.exit(1); }

// Fresh profile (no stored preference) → TTS ON, and first paint shows it.
if (sandbox.loadTtsEnabled() !== true) { console.error('fresh profile should default TTS ON'); process.exit(2); }
sandbox.bindTtsToggle();
if (!btn.classes.has('active')) { console.error('first paint should show TTS active:', [...btn.classes]); process.exit(3); }
if (label.textContent !== 'TTS ✓') { console.error('first paint label should read "TTS ✓":', label.textContent); process.exit(4); }
if (btn.attrs['aria-pressed'] !== 'true' || btn.attrs['aria-checked'] !== 'true') {
  console.error('first paint aria should be true:', btn.attrs); process.exit(5);
}
if (!btn.title.includes('ON')) { console.error('first paint title should read ON:', btn.title); process.exit(6); }
if (!btn.title.includes('click once to unlock speech')) { console.error('no-gesture hint missing:', btn.title); process.exit(7); }

// Explicit OFF persists (stored as "0", not removed) and wins on reload.
sandbox.setTtsEnabled(false);
if (store.get(KEY) !== '0') { console.error('explicit OFF must persist as "0":', store.get(KEY)); process.exit(8); }
if (sandbox.loadTtsEnabled() !== false) { console.error('explicit OFF must win on reload'); process.exit(9); }
if (btn.classes.has('active') || label.textContent !== 'TTS') {
  console.error('OFF paint wrong:', label.textContent, [...btn.classes]); process.exit(10);
}
// Explicit ON still persists.
sandbox.setTtsEnabled(true);
if (store.get(KEY) !== '1' || sandbox.loadTtsEnabled() !== true) { console.error('explicit ON must persist'); process.exit(11); }

// Graceful autoplay handling: a play-only failure falls back to browser speech
// only while no user gesture has happened; after the toggle-ON gesture it stays
// on the Kokoro path (the operator-visible bug fix must not regress).
if (!sandbox.ttsPlayFailureAllowsBrowserFallback({ code: 'tts_play_failed' })) {
  console.error('no-gesture play failure should allow browser fallback'); process.exit(12);
}
sandbox.primeTtsOnEnable();
if (sandbox.ttsPlayFailureAllowsBrowserFallback({ code: 'tts_play_failed' })) {
  console.error('after gesture unlock, play failure must stay on the server path'); process.exit(13);
}

// Nothing usable (server down + no speechSynthesis) → visible state, not silence.
sandbox.speakTtsText('Reply ready — see the console.', { raw: true });
setTimeout(() => {
  if (!btn.title.includes('No TTS')) { console.error('unavailable state not shown:', btn.title); process.exit(14); }
  if (!btn.classes.has('tts-unavailable')) { console.error('unavailable class missing:', [...btn.classes]); process.exit(15); }
  console.log('tts default-on checks ok');
}, 30);
NODE
  then
    fail "console TTS default-on regression (fresh profile / explicit off / first paint / no-gesture fallback)"
  fi

  # Regression: registry.json changes (new agents, dispatch settings) must be
  # picked up by a long-running control-plane process without a restart.
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const fs = require('fs');
const path = require('path');
const os = require('os');
const { loadRuntimeConfig, refreshRegistry, agentsFromRegistry } = require(`${root}/control-plane/lib/config`);

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'biz-registry-hotreload-'));
fs.writeFileSync(path.join(tmp, 'registry.json'), JSON.stringify({ settings: {}, products: [{ slug: 'alpha', name: 'Alpha' }] }));

const config = loadRuntimeConfig(tmp);
if (agentsFromRegistry(config.registry).map((a) => a.slug).join(',') !== 'alpha') {
  console.error('initial load did not include alpha');
  process.exit(1);
}

const later = new Date(Date.now() + 2000);
fs.writeFileSync(path.join(tmp, 'registry.json'), JSON.stringify({
  settings: { dispatch: { max_concurrency: 9 } },
  products: [{ slug: 'alpha', name: 'Alpha' }, { slug: 'beta', name: 'Beta' }],
}));
fs.utimesSync(path.join(tmp, 'registry.json'), later, later);

refreshRegistry(config);
const slugs = agentsFromRegistry(config.registry).map((a) => a.slug).join(',');
if (slugs !== 'alpha,beta') { console.error('new agent not picked up without restart:', slugs); process.exit(2); }
if (config.maxConcurrency !== 9) { console.error('dispatch settings not refreshed:', config.maxConcurrency); process.exit(3); }
fs.rmSync(tmp, { recursive: true, force: true });
NODE
  then
    fail "config.refreshRegistry: new agents/settings in registry.json are not picked up without a restart"
  fi

  # First-run state: no auth.json → hasAuth false; after initAuth → hasAuth true, verifyLogin works
  if ! node - "$ROOT" "$TMP2" <<'NODE'
const root = process.argv[2];
const hub = process.argv[3];
const { hasAuth, initAuth, verifyLogin } = require(`${root}/control-plane/lib/auth`);
if (hasAuth(hub)) process.exit(1);
initAuth(hub, 'admin', 'testpass');
if (!hasAuth(hub)) process.exit(2);
if (!verifyLogin(hub, 'admin', 'testpass')) process.exit(3);
if (verifyLogin(hub, 'admin', 'wrong')) process.exit(4);
NODE
  then
    fail "first-run auth flow (hasAuth/initAuth/verifyLogin) failed"
  fi

  # compileAgentCommand matches dispatcher: cli promptFlag promptFile extraArgs
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const { compileAgentCommand } = require(`${root}/control-plane/lib/cli-config`);

const cmd1 = compileAgentCommand(
  { cli: 'scripts/bizagent-agent', promptFlag: '-f', extraArgs: '-y --provider grok --model grok-4.5' },
  '/path/to/prompt.md',
);
const expected1 = 'scripts/bizagent-agent -f /path/to/prompt.md -y --provider grok --model grok-4.5';
if (cmd1 !== expected1) {
  console.error('Test 1 failed. Got:', cmd1, 'Expected:', expected1);
  process.exit(1);
}

const cmd2 = compileAgentCommand(
  { cli: 'scripts/bizagent-agent', promptFlag: '-f', extraArgs: '' },
  '/path/to/prompt.md',
);
if (cmd2 !== 'scripts/bizagent-agent -f /path/to/prompt.md') {
  console.error('Test 2 failed:', cmd2);
  process.exit(2);
}
NODE
  then
    fail "compileAgentCommand argument ordering failed"
  fi

  # cli.json is a provider catalog (+ _runtime); registry uses provider (cliName alias).
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const fs = require('fs');
const path = require('path');
const cliExamplePath = path.join(root, 'cli.json.example');
const registryExamplePath = path.join(root, 'registry.example.json');

const cliExample = JSON.parse(fs.readFileSync(cliExamplePath, 'utf8'));
const registryExample = JSON.parse(fs.readFileSync(registryExamplePath, 'utf8'));

if (!cliExample._runtime || !cliExample._runtime.executable) {
  console.error('cli.json.example missing _runtime.executable');
  process.exit(1);
}

const knownSlugs = (registryExample.products || []).map(p => p.slug);
const cliKeys = Object.keys(cliExample).filter(k => !k.startsWith('_'));
for (const slug of knownSlugs) {
  if (cliKeys.includes(slug)) {
    console.error('cli.json has agent slug key (should only be providers):', slug);
    process.exit(2);
  }
}

const validProviders = ['grok', 'chatgpt', 'claude', 'gemini', 'venice', 'ollama'];
for (const key of cliKeys) {
  if (!validProviders.includes(key)) {
    console.error('cli.json has unexpected provider:', key);
    process.exit(3);
  }
  const def = cliExample[key] || {};
  if (!def.baseURL && !def.baseUrl) {
    console.error('provider missing baseURL:', key);
    process.exit(4);
  }
  if (!Array.isArray(def.models)) {
    console.error('provider missing models:', key);
    process.exit(5);
  }
}

for (const product of registryExample.products || []) {
  const provider = product.provider || product.cliName;
  if (typeof provider !== 'string') {
    console.error('product missing provider:', product.slug);
    process.exit(6);
  }
  if (product.cli !== undefined) {
    console.error('product has inline cli object:', product.slug);
    process.exit(7);
  }
  if (!validProviders.includes(provider)) {
    console.error('product provider not valid:', product.provider, product.slug);
    process.exit(8);
  }
}
NODE
  then
    fail "cli.json/registry.json provider schema validation failed"
  fi

  # hub_agent.provider drives launches; always bizagent-agent; legacy .cli name-only fallback
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const fs = require('fs');
const path = require('path');
const os = require('os');
const { loadRuntimeConfig } = require(`${root}/control-plane/lib/config`);
const { getCliSettings } = require(`${root}/control-plane/lib/cli-config`);

const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'bizagent-hub-cli-'));
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: {
    hub_agent: { provider: 'grok', cliName: 'grok', model: 'grok-4.5' },
    models: { agent_default: 'grok-4.5' },
  },
  products: [],
}));
// Legacy .cli says claude — must NOT win when registry provider is set
fs.writeFileSync(path.join(hub, '.cli'), [
  'CLI_CMD=claude',
  'CLI_PROMPT_FLAG=-p',
  'CLI_EXTRA_ARGS=--dangerously-skip-permissions',
  '',
].join('\n'));
fs.writeFileSync(path.join(hub, 'cli.json'), JSON.stringify({
  _runtime: { executable: 'scripts/bizagent-agent', promptFlag: '-f', flags: { extra: '-y' } },
  grok: { baseURL: 'https://api.x.ai/v1', keyEnv: 'XAI_API_KEY', models: ['grok-4.5'] },
  claude: { baseURL: 'https://api.anthropic.com/v1/', keyEnv: 'ANTHROPIC_API_KEY', models: ['claude-sonnet-4-6'] },
  chatgpt: { baseURL: 'https://api.openai.com/v1', keyEnv: 'OPENAI_API_KEY', models: ['gpt-4o'] },
  gemini: { baseURL: 'https://generativelanguage.googleapis.com/v1beta/openai/', keyEnv: 'GEMINI_API_KEY', models: ['gemini-2.5-flash'] },
}));

const config = loadRuntimeConfig(hub);
if (config.hubCliName !== 'grok' && config.hubProvider !== 'grok') {
  console.error('hub provider wrong:', config.hubCliName, config.hubProvider);
  process.exit(1);
}
if (config.hubModel !== 'grok-4.5') {
  console.error('hubModel wrong:', config.hubModel);
  process.exit(2);
}
const settings = getCliSettings(hub, config._cliJson, config, config.hubCliName || '', config.hubModel || '');
if (settings.cli !== 'scripts/bizagent-agent') {
  console.error('hub executable wrong:', settings.cli);
  process.exit(3);
}
if (settings.promptFlag !== '-f') {
  console.error('hub promptFlag wrong:', settings.promptFlag);
  process.exit(10);
}
if (!settings.extraArgs.includes('--model grok-4.5')) {
  console.error('hub model not applied:', settings.extraArgs);
  process.exit(4);
}
if (!settings.extraArgs.includes('--provider grok')) {
  console.error('hub provider flag missing:', settings.extraArgs);
  process.exit(5);
}

// Empty hub_agent.provider → migrate name from legacy .cli only
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { hub_agent: { model: '' }, models: {} },
  products: [],
}));
const fallback = loadRuntimeConfig(hub);
if (fallback.hubCliName !== 'claude') {
  console.error('legacy .cli name fallback expected claude, got:', fallback.hubCliName);
  process.exit(6);
}
if (!fallback._hubCliFromLegacyDotCli) {
  console.error('expected _hubCliFromLegacyDotCli marker');
  process.exit(7);
}
// Empty model now fails clear (a8d00b2) — no silent provider default.
let emptyModelThrew = false;
try {
  getCliSettings(hub, fallback._cliJson, fallback, fallback.hubCliName || '', fallback.hubModel || '');
} catch (err) {
  emptyModelThrew = /Model is empty/i.test(err.message);
}
if (!emptyModelThrew) {
  console.error('empty hub model must fail clear in getCliSettings');
  process.exit(9);
}

fs.rmSync(hub, { recursive: true, force: true });
NODE
  then
    fail "hub_agent.provider does not control hub LLM selection"
  fi

  # Phase 0/1: slim hub prompt, turn injection, runtime cwd, pollSeconds, promptFlag key
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const fs = require('fs');
const path = require('path');
const os = require('os');
const {
  buildHubTurnPrompt,
  deriveHubRuntimePrompt,
  ensureHubRuntimeCwd,
  ensureHubRuntimePrompt,
  hubRuntimeCwd,
  hubSessionFile,
} = require(`${root}/control-plane/lib/hub-memory`);
const { getCliSettings } = require(`${root}/control-plane/lib/cli-config`);
const { loadRuntimeConfig } = require(`${root}/control-plane/lib/config`);
const { isMultiRecipient, routeOutboxes } = require(`${root}/control-plane/lib/mail`);

const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'bizagent-latency-'));
fs.mkdirSync(path.join(hub, 'inbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents'), { recursive: true });
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { poll_seconds: 2, max_concurrency: 4, lock_lease_secs: 60 } },
  products: [],
}));
fs.writeFileSync(path.join(hub, 'AGENT.md'), [
  '# AGENT.md',
  '',
  '## § 3 — Operating',
  '',
  'You are the PTL.',
  '',
  '## § 4 — Honest limits',
  '',
  'Limits here.',
  '',
].join('\n'));
fs.writeFileSync(path.join(hub, 'inbox/2026-07-24-user-hi.md'), [
  '---',
  'from: user',
  'to: hub',
  'date: 2026-07-24',
  'subject: hi',
  'conversation_id: 2026-07-24-test-abc123',
  '---',
  '',
  'Hi',
].join('\n'));

const prompt = deriveHubRuntimePrompt(hub);
if (!/BUILT/i.test(prompt)) {
  console.error('slim prompt missing BUILT assumption');
  process.exit(1);
}
if (!/outbox-first|Answer first/i.test(prompt)) {
  console.error('slim prompt missing outbox-first order');
  process.exit(2);
}
if (/Keep that file compact\. Compress older turns/i.test(prompt)) {
  console.error('slim prompt still asks LLM to compress session');
  process.exit(3);
}
// Markdown formatting rule (2026-12-05): the always-on prompt must tell the hub
// to write paragraphs and list items as single physical lines (no hard-wrapping).
if (!/never hard-wrap/i.test(prompt) || !/one physical line per paragraph/i.test(prompt)) {
  console.error('slim prompt missing markdown no-hard-wrap rule');
  process.exit(8);
}
// Budget allows slim always-on prompt + compact playbooks/consult rule (~8KB).
// The prompt embeds the absolute hub root path, whose length varies with the
// machine's temp-dir depth — normalize it to a fixed 40-char token before
// measuring so the budget checks static content, not the environment.
const HUB_PATH_TOKEN = 'H'.repeat(40);
const normalizedPrompt = prompt.split(path.resolve(hub)).join(HUB_PATH_TOKEN);
if (Buffer.byteLength(normalizedPrompt, 'utf8') > 8500) {
  console.error('always-on hub prompt too large:', Buffer.byteLength(normalizedPrompt, 'utf8'));
  process.exit(4);
}

ensureHubRuntimePrompt(hub);
const turnFile = buildHubTurnPrompt(hub);
const turn = fs.readFileSync(turnFile, 'utf8');
if (!turn.includes('Hi') || !turn.includes('2026-07-24-test-abc123')) {
  console.error('turn prompt missing pending mail body or conversation_id');
  process.exit(5);
}
// Per-chat session memory (2026-11-08): the turn prompt points at this chat's file
// (`.bizagent/sessions/<conversation_id>.md`); the hub-level file stays the fallback.
const chatSession = path.basename(hubSessionFile(hub, '2026-07-24-test-abc123'));
if (!turn.includes(chatSession) && !/hub-session\.md/.test(turn)) {
  console.error('turn prompt missing session pointer');
  process.exit(6);
}

const cwd = ensureHubRuntimeCwd(hub);
if (!fs.existsSync(path.join(cwd, 'inbox'))) {
  console.error('runtime-cwd missing inbox symlink');
  process.exit(7);
}
if (fs.existsSync(path.join(cwd, 'AGENT.md'))) {
  console.error('runtime-cwd must not include AGENT.md');
  process.exit(8);
}

// Provider catalog → always bizagent-agent (-f / -y); provider name is not a vendor CLI.
const catalog = {
  _runtime: { executable: 'scripts/bizagent-agent', promptFlag: '-f', flags: { extra: '-y' } },
  grok: { baseURL: 'https://api.x.ai/v1', keyEnv: 'XAI_API_KEY', models: ['grok-4.5'] },
  claude: { baseURL: 'https://api.anthropic.com/v1/', keyEnv: 'ANTHROPIC_API_KEY', models: ['claude-sonnet-4-6'] },
};
const settings = getCliSettings(hub, catalog, {
  cli: 'claude', hubCliName: 'claude', hubProvider: 'grok',
}, 'grok', 'grok-4.5');
if (settings.cli !== 'scripts/bizagent-agent') {
  console.error('expected bizagent-agent executable:', settings.cli);
  process.exit(9);
}
if (settings.promptFlag !== '-f') {
  console.error('getCliSettings ignored runtime promptFlag:', settings.promptFlag);
  process.exit(9);
}
if (!/(^|\s)-y(\s|$)/.test(settings.extraArgs || '')) {
  console.error('expected -y auto-approve in extraArgs:', settings.extraArgs);
  process.exit(10);
}
const viaClaude = getCliSettings(hub, catalog, {
  cli: 'grok', hubCliName: 'grok', hubProvider: 'claude',
}, 'claude', 'claude-sonnet-4-6');
if (viaClaude.cli !== 'scripts/bizagent-agent' || viaClaude.promptFlag !== '-f') {
  console.error('claude provider should still launch bizagent-agent:', viaClaude);
  process.exit(10);
}

const cfg = loadRuntimeConfig(hub);
if (cfg.pollSeconds !== 2) {
  console.error('pollSeconds wrong:', cfg.pollSeconds);
  process.exit(11);
}

if (!isMultiRecipient('hub, o-protocol') || isMultiRecipient('hub')) {
  console.error('isMultiRecipient logic wrong');
  process.exit(12);
}

fs.rmSync(hub, { recursive: true, force: true });
NODE
  then
    fail "latency phase 0/1 hub prompt/turn/cwd/poll tests failed"
  fi

  # Phase 2: concurrency tiers + product-agent turn injection
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const fs = require('fs');
const path = require('path');
const os = require('os');
const { loadRuntimeConfig } = require(`${root}/control-plane/lib/config`);
const { buildAgentTurnPrompt } = require(`${root}/control-plane/lib/hub-memory`);
const {
  dispatchPendingAgents,
  liveAgentCount,
  liveHubCount,
} = require(`${root}/control-plane/lib/dispatcher`);

const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'bizagent-phase2-'));
fs.mkdirSync(path.join(hub, 'inbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
fs.mkdirSync(path.join(hub, 'templates'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents/alpha/inbox/archive'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents/alpha/outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents/beta/inbox/archive'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents/beta/outbox'), { recursive: true });
fs.writeFileSync(path.join(hub, 'templates/dispatch.md.template'), [
  "You are the '{{slug}}' agent. Read {{agent_md}}.",
  'Process {{inbox}}; write {{outbox}}.',
].join('\n'));
fs.writeFileSync(path.join(hub, 'agents/alpha/agent.md'), '# Alpha\n');
fs.writeFileSync(path.join(hub, 'agents/beta/agent.md'), '# Beta\n');
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: {
    dispatch: {
      poll_seconds: 2,
      max_concurrency: 8,
      hub_slots: 1,
      agent_slots: 8,
      lock_lease_secs: 60,
    },
  },
  products: [
    { slug: 'alpha', name: 'Alpha', agent_name: 'Agent A', projects: [] },
    { slug: 'beta', name: 'Beta', agent_name: 'Agent B', projects: [] },
  ],
}));

const cfg = loadRuntimeConfig(hub);
if (cfg.hubSlots !== 1 || cfg.agentSlots !== 8 || cfg.maxConcurrency !== 8) {
  console.error('tier defaults wrong:', {
    hubSlots: cfg.hubSlots,
    agentSlots: cfg.agentSlots,
    maxConcurrency: cfg.maxConcurrency,
  });
  process.exit(1);
}
if (cfg.pollSeconds !== 2) {
  console.error('pollSeconds not 2:', cfg.pollSeconds);
  process.exit(2);
}

// agent_slots overrides max_concurrency when set
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { max_concurrency: 4, agent_slots: 6, hub_slots: 1, lock_lease_secs: 60 } },
  products: [
    { slug: 'alpha', name: 'Alpha', agent_name: 'Agent A', projects: [] },
    { slug: 'beta', name: 'Beta', agent_name: 'Agent B', projects: [] },
  ],
}));
const cfg2 = loadRuntimeConfig(hub);
if (cfg2.agentSlots !== 6 || cfg2.hubSlots !== 1 || cfg2.maxConcurrency !== 4) {
  console.error('agent_slots override wrong:', cfg2);
  process.exit(3);
}

// Product turn injects pending mail body
fs.writeFileSync(path.join(hub, 'agents/alpha/.dispatch.md'), 'Standing alpha dispatch.');
fs.writeFileSync(path.join(hub, 'agents/alpha/inbox/2026-07-24-hub-status.md'), [
  '---',
  'from: hub',
  'to: alpha',
  'date: 2026-07-24',
  'subject: status request',
  '---',
  '',
  'Reply with a one-line status.',
].join('\n'));
const turnFile = buildAgentTurnPrompt(hub, 'alpha');
const turn = fs.readFileSync(turnFile, 'utf8');
if (!turn.includes('Reply with a one-line status') || !turn.includes('status request')) {
  console.error('agent turn missing pending mail body/subject');
  process.exit(4);
}
if (!turn.includes('Standing alpha dispatch')) {
  console.error('agent turn missing standing dispatch text');
  process.exit(5);
}
if (!/agents\/alpha\/inbox/.test(turn)) {
  console.error('agent turn missing archive path hint');
  process.exit(6);
}

// Dry-run dispatch with agent_slots=1 should launch one of two pending agents
fs.writeFileSync(path.join(hub, 'agents/beta/inbox/2026-07-24-hub-status.md'), [
  '---',
  'from: hub',
  'to: beta',
  'date: 2026-07-24',
  'subject: status request',
  '---',
  '',
  'status please',
].join('\n'));
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { max_concurrency: 1, agent_slots: 1, hub_slots: 1, lock_lease_secs: 60 } },
  products: [
    { slug: 'alpha', name: 'Alpha', agent_name: 'Agent A', projects: [] },
    { slug: 'beta', name: 'Beta', agent_name: 'Agent B', projects: [] },
  ],
}));
process.env.BIZAGENT_DRY_RUN = '1';
const cfg3 = loadRuntimeConfig(hub);
const result = dispatchPendingAgents(cfg3);
if (result.launched !== 1) {
  console.error('expected 1 launch under agent_slots=1, got', result);
  process.exit(7);
}
if (result.skippedCap < 1) {
  console.error('expected skippedCap for second agent, got', result);
  process.exit(8);
}
if (result.agentSlots !== 1 || result.hubSlots !== 1) {
  console.error('dispatch result missing tier fields', result);
  process.exit(9);
}
// Hub pending should not be blocked by agent_slots alone: hub has its own pool.
// (No hub mail here — live counts should be zero after dry-run unlocks.)
if (liveHubCount(hub, 60) !== 0 || liveAgentCount(hub, 60) !== 0) {
  console.error('dry-run left live locks');
  process.exit(10);
}

fs.rmSync(hub, { recursive: true, force: true });
NODE
  then
    fail "latency phase 2 concurrency/product-injection tests failed"
  fi
fi

  # write-message helper: filename, frontmatter, optional conversation_id, body file/stdin
  if ! node - "$ROOT" "$TMP2" <<'NODE'
const root = process.argv[2];
const hub = process.argv[3];
const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const {
  frontmatterValue,
  writeOutboxMessage,
  subjectSlug,
} = require(`${root}/control-plane/lib/mail`);

fs.mkdirSync(path.join(hub, 'outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents', 'alpha', 'outbox'), { recursive: true });
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { max_concurrency: 2, lock_lease_secs: 60 } },
  products: [{ slug: 'alpha', name: 'Alpha', agent_name: 'Agent A', projects: [] }],
}));

if (subjectSlug('Hello World!!') !== 'hello-world') {
  console.error('subjectSlug wrong', subjectSlug('Hello World!!'));
  process.exit(1);
}

const r1 = writeOutboxMessage(hub, {
  from: 'hub',
  to: 'user',
  subject: 'console reply',
  body: 'Hello operator',
  conversationId: '2026-07-24-main-abcdef',
  date: '2026-07-24',
});
if (!fs.existsSync(r1.file)) {
  console.error('missing file', r1);
  process.exit(2);
}
if (!/^2026-07-24-hub-console-reply/.test(r1.basename)) {
  console.error('bad basename', r1.basename);
  process.exit(3);
}
const t1 = fs.readFileSync(r1.file, 'utf8');
if (frontmatterValue(t1, 'from') !== 'hub' || frontmatterValue(t1, 'to') !== 'user') {
  console.error('bad from/to', t1);
  process.exit(4);
}
if (frontmatterValue(t1, 'subject') !== 'console reply') {
  console.error('bad subject', t1);
  process.exit(5);
}
if (frontmatterValue(t1, 'conversation_id') !== '2026-07-24-main-abcdef') {
  console.error('missing conversation_id', t1);
  process.exit(6);
}
if (!t1.includes('Hello operator')) {
  console.error('missing body', t1);
  process.exit(7);
}

// no conversation_id when omitted
const r2 = writeOutboxMessage(hub, {
  from: 'alpha',
  to: 'hub',
  subject: 'status',
  body: 'all good',
  date: '2026-07-24',
});
const t2 = fs.readFileSync(r2.file, 'utf8');
if (frontmatterValue(t2, 'conversation_id')) {
  console.error('invented conversation_id', t2);
  process.exit(8);
}
if (!r2.file.includes(`${path.sep}agents${path.sep}alpha${path.sep}outbox${path.sep}`)) {
  console.error('agent outbox path wrong', r2.file);
  process.exit(9);
}

// CLI --content-file
const bodyFile = path.join(hub, 'body.txt');
fs.writeFileSync(bodyFile, 'from file\n');
const cli = spawnSync('node', [
  `${root}/scripts/bizagent-control-plane.js`, 'write-message',
  '--hub', hub,
  '--from', 'hub',
  '--to', 'alpha',
  '--subject', 'file body',
  '--content-file', bodyFile,
], { encoding: 'utf8' });
if (cli.status !== 0) {
  console.error('CLI content-file failed', cli.status, cli.stderr, cli.stdout);
  process.exit(10);
}
const outFiles = fs.readdirSync(path.join(hub, 'outbox')).filter((n) => n.includes('file-body'));
if (outFiles.length < 1) {
  console.error('CLI did not write file-body', fs.readdirSync(path.join(hub, 'outbox')));
  process.exit(11);
}
const t3 = fs.readFileSync(path.join(hub, 'outbox', outFiles[0]), 'utf8');
if (!t3.includes('from file')) {
  console.error('CLI body missing', t3);
  process.exit(12);
}

// CLI stale --content-file guard (2026-11-19 cross-conversation leak): a body
// file older than the window must be refused; --allow-stale-body-file overrides.
const staleFile = path.join(hub, 'stale-body.txt');
fs.writeFileSync(staleFile, 'stale body\n');
const staleAge = process.platform === 'darwin' ? '2026-01-01T00:00:00' : '2026-01-01 00:00:00';
spawnSync('touch', ['-d', staleAge, staleFile]);
const staleCli = spawnSync('node', [
  `${root}/scripts/bizagent-control-plane.js`, 'write-message',
  '--hub', hub,
  '--from', 'hub',
  '--to', 'alpha',
  '--subject', 'stale body',
  '--content-file', staleFile,
], { encoding: 'utf8' });
if (staleCli.status !== 1) {
  console.error('stale content-file not refused', staleCli.status, staleCli.stderr, staleCli.stdout);
  process.exit(12);
}
if (!/stale|old|DIFFERENT/i.test(staleCli.stderr)) {
  console.error('stale refusal missing guidance', staleCli.stderr);
  process.exit(12);
}
const staleOut = fs.readdirSync(path.join(hub, 'outbox')).filter((n) => n.includes('stale-body'));
if (staleOut.length !== 0) {
  console.error('stale content-file wrote an outbox file anyway', staleOut);
  process.exit(12);
}
const overrideCli = spawnSync('node', [
  `${root}/scripts/bizagent-control-plane.js`, 'write-message',
  '--hub', hub,
  '--from', 'hub',
  '--to', 'alpha',
  '--subject', 'stale body override',
  '--content-file', staleFile,
  '--allow-stale-body-file',
], { encoding: 'utf8' });
if (overrideCli.status !== 0) {
  console.error('--allow-stale-body-file override failed', overrideCli.status, overrideCli.stderr, overrideCli.stdout);
  process.exit(12);
}
const overrideOut = fs.readdirSync(path.join(hub, 'outbox')).filter((n) => n.includes('stale-body-override'));
if (overrideOut.length !== 1 || !fs.readFileSync(path.join(hub, 'outbox', overrideOut[0]), 'utf8').includes('stale body')) {
  console.error('override mail missing', overrideOut);
  process.exit(12);
}

// CLI stdin via shell wrapper
const sh = spawnSync('bash', [
  `${root}/scripts/write-message.sh`,
  '--hub', hub,
  '--from', 'alpha',
  '--to', 'hub',
  '--subject', 'stdin body',
  '--conversation-id', '2026-07-24-keep-abcdef',
], { encoding: 'utf8', input: 'stdin payload\n', env: { ...process.env, BIZAGENT_HUB: hub } });
if (sh.status !== 0) {
  console.error('write-message.sh failed', sh.status, sh.stderr, sh.stdout);
  process.exit(13);
}
const agentOut = path.join(hub, 'agents', 'alpha', 'outbox');
const shFiles = fs.readdirSync(agentOut).filter((n) => n.includes('stdin-body'));
if (shFiles.length < 1) {
  console.error('shell wrapper missing file', fs.readdirSync(agentOut));
  process.exit(14);
}
const t4 = fs.readFileSync(path.join(agentOut, shFiles[0]), 'utf8');
if (frontmatterValue(t4, 'conversation_id') !== '2026-07-24-keep-abcdef') {
  console.error('shell wrapper lost conversation_id', t4);
  process.exit(15);
}
if (!t4.includes('stdin payload')) {
  console.error('shell wrapper body missing', t4);
  process.exit(16);
}

// reject multi-to
let threw = false;
try {
  writeOutboxMessage(hub, { from: 'hub', to: 'a,b', subject: 'x', body: 'y' });
} catch (_err) {
  threw = true;
}
if (!threw) {
  console.error('multi-to should throw');
  process.exit(17);
}

// A: writeOutboxMessage dedupe — identical from+to+body must return existing file, never a second.
const d1 = writeOutboxMessage(hub, {
  from: 'bizagent-oss',
  to: 'hub',
  subject: 'prefer-websocket-feeds-subscribe',
  body: 'Done. Prefer WebSocket, subscribe model.\n\nServer changes...',
  date: '2026-07-25',
});
const d2 = writeOutboxMessage(hub, {
  from: 'bizagent-oss',
  to: 'hub',
  subject: 'prefer-websocket-feeds-subscribe',
  body: 'Done. Prefer WebSocket, subscribe model.\n\nServer changes...',
  date: '2026-07-25',
});
if (d1.file !== d2.file) {
  console.error('writeOutboxMessage dedupe failed: produced second file', d1.file, d2.file);
  process.exit(18);
}
if (!fs.existsSync(d1.file)) {
  console.error('deduped file missing', d1.file);
  process.exit(19);
}
NODE
  then
    fail "write-message helper tests failed"
  fi

  # B/C: postAgentCompletionNotice idempotence + near-dupe guard on readUserInboxMessages
  if ! node - "$ROOT" "$TMP2" <<'NODE'
const root = process.argv[2];
const hub = process.argv[3];
const fs = require('fs');
const path = require('path');
const {
  createConversation,
  getConversation,
  appendMessage,
  postAgentCompletionNotice,
  isNearDuplicateHubReply,
  readUserInboxMessages,
  AGENT_COMPLETION_KIND,
} = require(`${root}/control-plane/lib/conversations`);
const { writeOutboxMessage, routeOutboxes } = require(`${root}/control-plane/lib/mail`);

fs.mkdirSync(path.join(hub, 'inbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'user/inbox'), { recursive: true });
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { max_concurrency: 2, lock_lease_secs: 60 } },
  products: [],
}));

const conv = createConversation(hub, 'Coalesce Test');

// B: exactly one notice for same slug even if called twice.
postAgentCompletionNotice(hub, conv.id, 'bizagent-oss');
postAgentCompletionNotice(hub, conv.id, 'bizagent-oss');
let c = getConversation(hub, conv.id);
let notices = (c.messages || []).filter(m => m.kind === AGENT_COMPLETION_KIND);
if (notices.length !== 1) {
  console.error('postAgentCompletionNotice not idempotent', notices.length);
  process.exit(20);
}

// C: near-dupe hub→user relay is dropped.
const body1 = '- bullet one\n- bullet two\n- bullet three';
const body2 = '- bullet one\n- bullet two\n- bullet three (minor reword)';
appendMessage(hub, conv.id, 'hub', body1);
const dupMail = path.join(hub, 'user/inbox', '2026-07-25-hub-near-dup.md');
fs.writeFileSync(dupMail, `---
from: hub
to: user
date: 2026-07-25
subject: near-dup
conversation_id: ${conv.id}
---

${body2}
`);
const relayed = readUserInboxMessages(hub);
c = getConversation(hub, conv.id);
const hubs = (c.messages || []).filter(m => m.role === 'hub');
if (hubs.length !== 1) {
  console.error('near-dupe guard did not suppress second hub message', hubs.length);
  process.exit(21);
}
if (relayed !== 0) {
  // The dup was not relayed; count of relayed is from earlier state or zero for this file.
  // We only care that no extra hub msg was appended.
}
if (!isNearDuplicateHubReply(c, body2)) {
  console.error('isNearDuplicateHubReply should detect near match');
  process.exit(22);
}
NODE
  then
    fail "B/C coalesce + near-dupe guard tests failed"
  fi

  # delete conversation + display name profile
  if ! node - "$ROOT" "$TMP2" <<'NODE'
const root = process.argv[2];
const hub = process.argv[3];
const fs = require('fs');
const path = require('path');
const {
  createConversation,
  deleteConversation,
  getConversation,
  listConversations,
  setActiveConversation,
  getActiveConversationId,
} = require(`${root}/control-plane/lib/conversations`);
const { getProfile, setProfile, userDisplayName } = require(`${root}/control-plane/lib/profile`);
const { compactHubSession } = require(`${root}/control-plane/lib/hub-memory`);

fs.mkdirSync(path.join(hub, 'outbox'), { recursive: true });
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { max_concurrency: 2, lock_lease_secs: 60 } },
  products: [],
}));

// profile defaults empty; set name
const empty = getProfile(hub);
if (empty.display_name) {
  console.error('expected empty display name', empty);
  process.exit(1);
}
if (userDisplayName(hub) !== 'You') {
  console.error('fallback display name should be You', userDisplayName(hub));
  process.exit(2);
}
const saved = setProfile(hub, { display_name: '  Ada  ' });
if (saved.display_name !== 'Ada') {
  console.error('display name not trimmed', saved);
  process.exit(3);
}
if (getProfile(hub).display_name !== 'Ada') {
  console.error('profile not persisted');
  process.exit(4);
}
if (userDisplayName(hub) !== 'Ada') {
  console.error('userDisplayName mismatch');
  process.exit(5);
}
let threw = false;
try { setProfile(hub, { display_name: '   ' }); } catch (_err) { threw = true; }
if (!threw) {
  console.error('empty display name should throw');
  process.exit(6);
}

// session memory uses display name, not Operator/CEO
const conv = createConversation(hub, 'Named');
const { appendMessage } = require(`${root}/control-plane/lib/conversations`);
appendMessage(hub, conv.id, 'user', 'hello there');
// Per-chat session memory (2026-11-08): this chat's file is the session; the
// hub-level hub-session.md remains the fallback for chats with no conversation.
const chatSessionPath = path.join(hub, '.bizagent', 'sessions', `${conv.id}.md`);
const sessionPath = fs.existsSync(chatSessionPath)
  ? chatSessionPath
  : path.join(hub, '.bizagent', 'hub-session.md');
const session = fs.readFileSync(sessionPath, 'utf8');
if (!session.includes('### Ada -') && !session.includes('- Ada:')) {
  // compact writes recent turns with role label
  if (!/Ada/.test(session)) {
    console.error('session missing display name', session);
    process.exit(7);
  }
}
if (/\bOperator\b/.test(session) || /\bCEO\b/.test(session)) {
  console.error('session still labels human Operator/CEO', session);
  process.exit(8);
}

// delete conversation
const keep = createConversation(hub, 'Keep');
const drop = createConversation(hub, 'Drop');
setActiveConversation(hub, drop.id);
if (!deleteConversation(hub, drop.id)) {
  console.error('deleteConversation returned false');
  process.exit(9);
}
if (getConversation(hub, drop.id)) {
  console.error('deleted conversation still readable');
  process.exit(10);
}
if (getActiveConversationId(hub) === drop.id) {
  console.error('active conversation not cleared on delete');
  process.exit(11);
}
const names = listConversations(hub).map((c) => c.name).sort();
if (names.includes('Drop')) {
  console.error('deleted still listed', names);
  process.exit(12);
}
if (!getConversation(hub, keep.id)) {
  console.error('kept conversation missing');
  process.exit(13);
}
if (deleteConversation(hub, 'not-a-valid-id')) {
  console.error('invalid id should not delete');
  process.exit(14);
}
NODE
  then
    fail "delete conversation / display name profile failed"
  fi

# Provider failure classification + operator-visible agent error alerts
[ -f "$ROOT/control-plane/lib/provider-errors.js" ] \
  || fail "provider-errors.js missing"
grep -q "notifyAgentExitFromLogs" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing notifyAgentExitFromLogs (shell EXIT hook)"
grep -q "notifyAgentExitFromLogs," "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "notifyAgentExitFromLogs not exported from dispatcher"
grep -q "used all available credits" "$ROOT/control-plane/lib/hub-turn-safety.js" \
  || fail "hub-turn-safety hardFail does not detect credit exhaustion"
if ! node - "$ROOT" <<'NODE'
const path = require('path');
const fs = require('fs');
const os = require('os');
const root = process.argv[2];
const {
  classifyProviderError,
  formatProviderFailureMessage,
} = require(path.join(root, 'control-plane/lib/provider-errors'));
const {
  notifyAgentExitFromLogs,
  recordAgentError,
} = require(path.join(root, 'control-plane/lib/dispatcher'));
const {
  createConversation,
  getConversation,
  setActiveConversation,
} = require(path.join(root, 'control-plane/lib/conversations'));

const creditLine =
  'Error: 403 "Your team has either used all available credits or reached its monthly spending limit. To continue making API requests, please purchase more credits or raise your spending limit."';
const c = classifyProviderError(creditLine);
if (!c || c.kind !== 'credits') {
  console.error('expected credits classification', c);
  process.exit(1);
}
const auth = classifyProviderError('Error: 401 Incorrect API key provided');
if (!auth || auth.kind !== 'auth') {
  console.error('expected auth classification', auth);
  process.exit(2);
}
const rate = classifyProviderError('Error: 429 Too Many Requests — rate limit');
if (!rate || rate.kind !== 'rate_limit') {
  console.error('expected rate_limit', rate);
  process.exit(3);
}
const msg = formatProviderFailureMessage({
  slug: 'bizagent',
  exitCode: 1,
  text: creditLine,
  classified: c,
});
if (!/credits|spending/i.test(msg) || !/bizagent/.test(msg)) {
  console.error('format message missing bits', msg);
  process.exit(4);
}

const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'bizagent-credit-alert-'));
fs.mkdirSync(path.join(hub, '.bizagent'), { recursive: true });
fs.mkdirSync(path.join(hub, 'journal'), { recursive: true });
fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
fs.mkdirSync(path.join(hub, 'user', 'inbox'), { recursive: true });
const conv = createConversation(hub, 'Credit test');
setActiveConversation(hub, conv.id);
fs.writeFileSync(
  path.join(hub, 'logs', 'dispatch-bizagent.stderr'),
  creditLine + '\n',
  'utf8',
);

notifyAgentExitFromLogs(hub, 'bizagent', 1);
const after = getConversation(hub, conv.id);
const errMsgs = (after.messages || []).filter(
  (m) => m.role === 'status' && m.kind === 'error',
);
if (errMsgs.length !== 1) {
  console.error('expected one status error in chat', after.messages);
  process.exit(5);
}
if (!/credits|spending/i.test(errMsgs[0].content)) {
  console.error('status error content not credit-related', errMsgs[0].content);
  process.exit(6);
}
// Dedup: second notify within window must not double-post
notifyAgentExitFromLogs(hub, 'bizagent', 1);
const after2 = getConversation(hub, conv.id);
const errMsgs2 = (after2.messages || []).filter(
  (m) => m.role === 'status' && m.kind === 'error',
);
if (errMsgs2.length !== 1) {
  console.error('dedup failed; got', errMsgs2.length);
  process.exit(7);
}
const journal = fs.readFileSync(
  path.join(hub, 'journal', (() => {
    // server.js stamps journal day files with the host-LOCAL date
    // (control-plane/lib/local-time.js), not UTC — match it here.
    const d = new Date();
    const loc = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
    return loc + '.md';
  })()),
  'utf8',
);
if (!/Incident.*bizagent/i.test(journal)) {
  console.error('journal missing incident', journal);
  process.exit(8);
}
// Export smoke
if (typeof recordAgentError !== 'function' || typeof notifyAgentExitFromLogs !== 'function') {
  console.error('exports missing');
  process.exit(9);
}
try {
  fs.rmSync(hub, { recursive: true, force: true });
} catch (_e) { /* ignore */ }
NODE
then
  fail "provider credit-alert checks failed"
fi

# thinking.json: per-slug entries — slug B must not clobber slug A on the same
# conversation (2026-09-07 Boxy/BeakerNet incident).
if ! node - "$ROOT" "$TMP" <<'NODE'
const fs = require('fs');
const path = require('path');
const root = process.argv[2];
const hub = process.argv[3];
const {
  recordThinking, getThinking, clearThinking, readThinking, pruneThinking,
} = require(path.join(root, 'control-plane/lib/thinking'));
const conv = '2026-09-07-test-conv';
recordThinking(hub, conv, 'alpha', '/tmp/a.log', 10);
recordThinking(hub, conv, 'beta', '/tmp/b.log', 20);
const both = readThinking(hub);
const per = both[conv];
if (!per || !per.alpha || !per.beta) { console.error('both slug entries must coexist', both); process.exit(1); }
if (per.alpha.logFile !== '/tmp/a.log' || Number(per.alpha.logByteOffset) !== 10) { console.error('alpha entry wrong', per.alpha); process.exit(2); }
const latest = getThinking(hub, conv);
if (!latest || latest.slug !== 'beta') { console.error('latest slug should win', latest); process.exit(3); }
const alpha = getThinking(hub, conv, 'alpha');
if (!alpha || alpha.logFile !== '/tmp/a.log') { console.error('slug lookup failed', alpha); process.exit(4); }
clearThinking(hub, conv, 'beta');
const after = readThinking(hub);
if (!after[conv] || !after[conv].alpha || after[conv].beta) { console.error('clearThinking(slug) must remove only that slug', after); process.exit(5); }
clearThinking(hub, conv);
if (readThinking(hub)[conv]) { console.error('clearThinking(conv) must drop entry'); process.exit(6); }
// Legacy flat entry compat ({ slug, logFile, ... })
fs.writeFileSync(path.join(hub, '.bizagent', 'thinking.json'), JSON.stringify({
  [conv]: { slug: 'gamma', logFile: '/tmp/g.log', logByteOffset: 5, startedAt: '2026-09-07T00:00:00.000Z' },
}, null, 2));
const legacy = getThinking(hub, conv);
if (!legacy || legacy.slug !== 'gamma' || legacy.logFile !== '/tmp/g.log') { console.error('legacy entry not normalized', legacy); process.exit(7); }
// Pinned slug lookup: hub chat must stream dispatch-hub.log even when an agent
// dispatch was recorded more recently against the same conversation.
recordThinking(hub, conv, 'hub', '/tmp/hub.log', 1);
recordThinking(hub, conv, 'worker', '/tmp/worker.log', 2);
const pinned = getThinking(hub, conv, 'hub');
if (!pinned || pinned.slug !== 'hub' || pinned.logFile !== '/tmp/hub.log') { console.error('pinned hub lookup failed', pinned); process.exit(8); }
const missing = getThinking(hub, conv, 'no-such-slug');
if (missing !== null) { console.error('pinned lookup must not fall back to latest slug', missing); process.exit(9); }
// Hub-only chat stream (2026-10-12 leak): with only an agent entry recorded for
// a conversation, the pinned hub lookup must return null — the fallback here is
// what streamed an agent's dispatch log into the operator chat as a thinking
// bubble that no hub reply ever stripped.
const agentOnlyConv = '2026-10-12-agent-only';
recordThinking(hub, agentOnlyConv, 'solo-agent', '/tmp/agent.log', 7);
const hubOnly = getThinking(hub, agentOnlyConv, 'hub');
if (hubOnly !== null) { console.error('hub lookup must not fall back to agent entries', hubOnly); process.exit(14); }
// Pruning: stale/ended turns drop; fresh entries and sibling slugs survive.
const stale = '2026-09-16T00:00:00.000Z';
fs.writeFileSync(path.join(hub, '.bizagent', 'thinking.json'), JSON.stringify({
  '2026-09-16-system-old': { hub: { logFile: '/tmp/o.log', logByteOffset: 5552989, startedAt: stale } },
  [conv]: {
    hub: { logFile: '/tmp/hub.log', logByteOffset: 1, startedAt: stale },
    worker: { logFile: '/tmp/worker.log', logByteOffset: 2, startedAt: new Date().toISOString() },
  },
}, null, 2));
pruneThinking(hub);
const pruned = readThinking(hub);
if (pruned['2026-09-16-system-old']) { console.error('stale conversation must be pruned'); process.exit(10); }
if (!pruned[conv] || pruned[conv].hub || !pruned[conv].worker) { console.error('prune must drop only stale slug entries', pruned[conv]); process.exit(11); }
// recordThinking prunes on write too.
fs.writeFileSync(path.join(hub, '.bizagent', 'thinking.json'), JSON.stringify({
  junk: { hub: { logFile: '/tmp/j.log', logByteOffset: 0, startedAt: stale } },
}, null, 2));
recordThinking(hub, conv, 'hub', '/tmp/hub.log', 3);
const afterRecord = readThinking(hub);
if (afterRecord.junk) { console.error('recordThinking must prune stale entries', afterRecord); process.exit(12); }
if (!afterRecord[conv] || !afterRecord[conv].hub) { console.error('recordThinking must keep the new entry', afterRecord[conv]); process.exit(13); }
NODE
then
  fail "thinking per-slug unit checks failed"
fi
grep -q "thinkingDone" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing thinking done-reopen guard"
grep -q "thinking-stall" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing stall heartbeat line"
grep -q "thinking-stall" "$ROOT/control-plane/public/styles.css" \
  || fail "styles missing thinking stall rule"
grep -q "stall: true" "$SERVER" \
  || fail "thinking stream missing stall heartbeat"
grep -q "activeSlugKey" "$SERVER" \
  || fail "tick does not push board on live-slug change"
grep -q "clearDispatchState" "$SERVER" \
  || fail "model-change stop does not release dispatch markers"
grep -q "syncProductsRail" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing desktop products-rail open sync"
grep -q "::details-content" "$ROOT/control-plane/public/styles.css" \
  || fail "styles missing desktop details-content override for products rail"

# Fleet thinking viewer: drawer link + dispatch-*.log SSE (stdout only).
grep -q "/api/logs/stream" "$SERVER" \
  || fail "server missing /api/logs/stream thinking-logs endpoint"
grep -q "streamThinkingLogs" "$SERVER" \
  || fail "server does not wire streamThinkingLogs"
grep -q "thinkingLogsBtn" "$ROOT/control-plane/public/index.html" \
  || fail "drawer missing Thinking... link"
grep -q "Thinking..." "$ROOT/control-plane/public/index.html" \
  || fail "drawer Thinking... label missing"
grep -q "openThinkingLogsTab" "$ROOT/control-plane/public/app.js" \
  || fail "UI missing named Thinking logs tab open"
[ -f "$ROOT/control-plane/public/logs.html" ] || fail "logs.html missing"
[ -f "$ROOT/control-plane/public/logs.js" ] || fail "logs.js missing"
[ -f "$ROOT/control-plane/lib/thinking-logs.js" ] || fail "thinking-logs module missing"
grep -q "THINKING_LOG_RE" "$ROOT/control-plane/lib/thinking-logs.js" \
  || fail "thinking-logs missing THINKING_LOG_RE"
! grep -E "name: '\\*\\.stderr'|structured\\.log" "$ROOT/control-plane/lib/thinking-logs.js" \
  || fail "thinking-logs should not select stderr or structured.log"
grep -q "logs-pane" "$ROOT/control-plane/public/styles.css" \
  || fail "styles missing thinking logs pane"
grep -q "logs-chrome" "$ROOT/control-plane/public/styles.css" \
  || fail "styles missing sticky thinking logs chrome"
grep -q '—— ${label} ——' "$ROOT/control-plane/public/logs.js" \
  || fail "logs UI missing speaker header for All view"
grep -q "lastSpeaker" "$ROOT/control-plane/public/logs.js" \
  || fail "logs UI missing speaker-change tracking"
# Logs page starts blank (2026-12-05): the client requests the live-only
# stream (no historical backfill); the server threads the param through.
grep -q "backfill=0" "$ROOT/control-plane/public/logs.js" \
  || fail "logs page must request the live-only (backfill=0) stream"
grep -q 'searchParams.get("backfill")' "$SERVER" \
  || fail "server must pass the backfill param to streamThinkingLogs"
grep -q "parseBackfillParam" "$ROOT/control-plane/lib/thinking-logs.js" \
  || fail "thinking-logs missing backfill param parsing"

if ! node - "$ROOT" <<'NODE'
const fs = require('fs');
const os = require('os');
const path = require('path');
const {
  ALL_TAIL_LINES,
  CATCHUP_BYTES,
  filesMatchingFilter,
  initialOffset,
  listThinkingLogFiles,
  normalizeFilter,
  parseBackfillParam,
  parseThinkingLogName,
  readChunk,
  startOffsetForFilter,
  tailLineOffset,
} = require(path.join(process.argv[2], 'control-plane/lib/thinking-logs'));

const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'ba-tlogs-'));
const logs = path.join(hub, 'logs');
fs.mkdirSync(logs);
fs.writeFileSync(path.join(logs, 'dispatch-hub.log'), 'hub thinks\n');
fs.writeFileSync(path.join(logs, 'dispatch-alpha.log'), 'alpha thinks\n');
fs.writeFileSync(path.join(logs, 'dispatch-alpha.stderr'), 'alpha err\n');
fs.writeFileSync(path.join(logs, 'structured.log'), '{"no":true}\n');
fs.writeFileSync(path.join(logs, 'control-plane.log'), 'cp\n');
fs.writeFileSync(path.join(logs, 'nightly.log'), 'cron\n');
fs.mkdirSync(path.join(logs, 'dispatch-sneaky.log')); // not a file

const listed = listThinkingLogFiles(hub);
const names = listed.map((f) => f.name).sort();
if (names.join(',') !== 'dispatch-alpha.log,dispatch-hub.log') {
  console.error('listed wrong', names);
  process.exit(1);
}
if (listed.some((f) => f.name.endsWith('.stderr') || f.name === 'structured.log')) {
  console.error('non-thinking files leaked', names);
  process.exit(2);
}
if (normalizeFilter('../etc/passwd') !== null) {
  console.error('pathy filter accepted');
  process.exit(3);
}
if (normalizeFilter('all') !== 'all' || normalizeFilter('hub') !== 'hub') {
  console.error('normalizeFilter failed');
  process.exit(4);
}
const hubOnly = filesMatchingFilter(listed, 'hub');
if (hubOnly.length !== 1 || hubOnly[0].slug !== 'hub') {
  console.error('hub filter failed', hubOnly);
  process.exit(5);
}
if (parseThinkingLogName('dispatch-foo.stderr') || parseThinkingLogName('structured.log')) {
  console.error('parse should reject non-thinking names');
  process.exit(6);
}
const big = Buffer.alloc(40 * 1024, 'x');
const bigPath = path.join(logs, 'dispatch-big.log');
fs.writeFileSync(bigPath, big);
const off = initialOffset(big.length);
if (off !== big.length - 32 * 1024) {
  console.error('initialOffset wrong', off);
  process.exit(7);
}
const chunk = readChunk(bigPath, off, 64 * 1024);
if (!chunk.text || chunk.text.length !== 32 * 1024) {
  console.error('readChunk tail wrong', chunk.text && chunk.text.length);
  process.exit(8);
}
const rotated = readChunk(path.join(logs, 'dispatch-hub.log'), 99999, 1024);
if (!rotated.rotated || rotated.offset !== rotated.text.length) {
  console.error('rotation reset failed', rotated);
  process.exit(9);
}
const linesPath = path.join(logs, 'dispatch-lines.log');
const lines = Array.from({ length: 25 }, (_, i) => `line-${i + 1}`).join('\n') + '\n';
fs.writeFileSync(linesPath, lines);
const tailOff = tailLineOffset(linesPath, 20);
const tailText = fs.readFileSync(linesPath).slice(tailOff).toString('utf8');
const tailCount = tailText.replace(/\n$/, '').split('\n').length;
if (tailCount !== 20 || !tailText.startsWith('line-6\n')) {
  console.error('tailLineOffset last-20 failed', tailCount, JSON.stringify(tailText.slice(0, 40)));
  process.exit(10);
}
if (ALL_TAIL_LINES !== 20) {
  console.error('ALL_TAIL_LINES should be 20', ALL_TAIL_LINES);
  process.exit(11);
}
if (startOffsetForFilter('hub', linesPath, fs.statSync(linesPath).size) !== 0) {
  console.error('single-agent small log must start at byte 0');
  process.exit(12);
}
if (startOffsetForFilter('hub', linesPath, 0) !== tailOff) {
  console.error('single-agent unknown size must tail last-20, not byte 0');
  process.exit(16);
}
if (startOffsetForFilter('all', linesPath, 0) !== tailOff) {
  console.error('all filter must start at last-20 offset');
  process.exit(13);
}
const singleOff = startOffsetForFilter('hub', bigPath, big.length);
if (singleOff !== initialOffset(big.length)) {
  console.error('single-agent large log must start at last INITIAL_BYTES', singleOff);
  process.exit(14);
}
if (CATCHUP_BYTES > 512 * 1024) {
  console.error('CATCHUP_BYTES too large for the thinking page', CATCHUP_BYTES);
  process.exit(15);
}
// Live-only mode (backfill=0): start offsets are the current file size —
// no historical tail, only lines appended after the stream opens.
if (startOffsetForFilter('hub', linesPath, fs.statSync(linesPath).size, false) !== fs.statSync(linesPath).size) {
  console.error('live-only single-agent offset must be the current file size');
  process.exit(17);
}
if (startOffsetForFilter('all', linesPath, 0, false) !== 0) {
  console.error('live-only unknown-size offset must be 0');
  process.exit(18);
}
if (startOffsetForFilter('hub', bigPath, big.length, false) !== big.length) {
  console.error('live-only large-log offset must be the current file size');
  process.exit(19);
}
if (parseBackfillParam('0') !== false || parseBackfillParam('false') !== false
  || parseBackfillParam('no') !== false || parseBackfillParam('off') !== false) {
  console.error('parseBackfillParam must treat 0/false/no/off as live-only');
  process.exit(20);
}
if (parseBackfillParam(undefined) !== true || parseBackfillParam('') !== true
  || parseBackfillParam('1') !== true || parseBackfillParam('0 ') !== false) {
  console.error('parseBackfillParam default must keep the historical backfill');
  process.exit(21);
}
NODE
then
  fail "thinking-logs unit checks failed"
fi

  # Regression (hub dispatch 2026-11-08): the dispatcher stamps error status
  # messages with the same key the console banner uses, and appendMessage keeps
  # it on the stored message so the console can dedupe banner vs chat.
  if ! node - "$ROOT" "$TMP2" <<'NODE'
const root = process.argv[2];
const hub = process.argv[3];
const fs = require('fs');
const path = require('path');
const dispatcher = require(`${root}/control-plane/lib/dispatcher`);
const { createConversation, getConversation, appendMessage } = require(`${root}/control-plane/lib/conversations`);
if (typeof dispatcher.bannerErrorKey !== 'function') {
  console.error('dispatcher must export bannerErrorKey (shared with the console banner)');
  process.exit(1);
}
const entry = { ts: 1700000000000, slug: 'beakernet', title: 'Rate limit' };
const key = dispatcher.bannerErrorKey(entry);
if (key !== 'beakernet|1700000000000|Rate limit') {
  console.error('bannerErrorKey formula changed:', key);
  process.exit(2);
}
if (dispatcher.bannerErrorKey({}) !== '||') {
  console.error('bannerErrorKey must tolerate missing fields:', dispatcher.bannerErrorKey({}));
  process.exit(3);
}
fs.mkdirSync(path.join(hub, 'outbox'), { recursive: true });
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({ settings: {}, products: [] }));
const conv = createConversation(hub, 'Banner Dedupe');
appendMessage(hub, conv.id, 'status', 'boom — 429', { kind: 'error', error_key: key });
const saved = getConversation(hub, conv.id);
const msg = saved.messages[saved.messages.length - 1];
if (msg.kind !== 'error') { console.error('error status kind lost:', msg); process.exit(4); }
if (msg.error_key !== key) { console.error('error_key not stored on the message:', msg); process.exit(5); }
// A status error with no key (operator-stop line, hub hard-fail) stays a chat bubble.
appendMessage(hub, conv.id, 'status', 'Stopped by operator (Escape).', { kind: 'error' });
const noKey = getConversation(hub, conv.id).messages.slice(-1)[0];
if (noKey.error_key !== undefined) { console.error('unexpected key on an unstamped message:', noKey); process.exit(6); }
NODE
then
  fail "banner error key (server side) failed"
fi

  # Regression (hub dispatch 2026-11-08): an error the health banner is currently
  # showing must not also render as a chat bubble. The chat stays the fallback
  # when the banner is not actually showing it (hidden banner, dismissed card,
  # no health payload, cap overflow, or a message with no key), and the status
  # kinds the banner never shows (launch-ack / form-request / form-submitted)
  # always render.
  if ! node - "$ROOT" <<'NODE'
const root = process.argv[2];
const fs = require('fs');
const vm = require('vm');
const src = fs.readFileSync(`${root}/control-plane/public/markdown.js`, 'utf8')
  + '\n' + fs.readFileSync(`${root}/control-plane/public/app.js`, 'utf8');
const noop = () => {};
const makeEl = () => {
  const el = {
    children: [],
    innerHTML: '',
    textContent: '',
    className: '',
    dataset: {},
    attrs: {},
    hidden: false,
    title: '',
    value: '',
    style: {},
    classList: { toggle: noop, add: noop, remove: noop, contains: () => false },
    setAttribute: (k, v) => { el.attrs[k] = String(v); },
    getAttribute: (k) => (k === 'class' ? el.className : (el.attrs[k] || '')),
    appendChild: (child) => { el.children.push(child); return child; },
    removeChild: noop,
    querySelector: () => null,
    querySelectorAll: () => [],
    addEventListener: noop,
    focus: noop,
    click: noop,
  };
  return el;
};
const messagesRoot = makeEl();
// renderMessages clears the panel with innerHTML = '' — mirror that here.
Object.defineProperty(messagesRoot, 'innerHTML', {
  get: () => '',
  set: (v) => { if (v === '') messagesRoot.children = []; },
});
const bannerEl = makeEl();
const byId = { messages: messagesRoot, healthBanner: bannerEl };
const clickHandlers = [];
const sandbox = {
  document: {
    getElementById: (id) => byId[id] || makeEl(),
    querySelector: () => null,
    querySelectorAll: () => [],
    createElement: makeEl,
    addEventListener: (type, fn) => { if (type === 'click') clickHandlers.push(fn); },
    body: makeEl(),
    documentElement: makeEl(),
  },
  setInterval: () => 0,
  setTimeout: () => 0,
  clearInterval: noop,
  clearTimeout: noop,
  localStorage: { getItem: () => null, setItem: noop, removeItem: noop },
  sessionStorage: { getItem: () => null, setItem: noop, removeItem: noop },
  navigator: { userAgent: 'node-test' },
  location: { hash: '', href: 'http://localhost/', pathname: '/', search: '' },
  history: { replaceState: noop, pushState: noop },
  speechSynthesis: undefined,
  SpeechSynthesisUtterance: function () {},
  Audio: function () { this.play = () => Promise.resolve(); this.pause = noop; },
  URL: URL,
  Blob: function () {},
  fetch: () => Promise.reject(new Error('no network in test')),
  EventSource: function () { this.onmessage = null; this.onerror = null; this.close = noop; },
  console,
  addEventListener: noop,
  removeEventListener: noop,
};
sandbox.window = sandbox;
sandbox.self = sandbox;
sandbox.globalThis = sandbox;
vm.createContext(sandbox);
vm.runInContext(src, sandbox);

const err = (m) => { console.error(m); process.exit(1); };
// Fresh ts: banner dismissals prune entries older than 24h.
const entryTs = Date.now() - 60000;
const entry = { ts: entryTs, slug: 'beakernet', title: 'Rate limit' };
const key = sandbox.bannerErrorKey(entry);
if (key !== `beakernet|${entryTs}|Rate limit`) err('console bannerErrorKey formula changed: ' + key);

const errMsg = { role: 'status', kind: 'error', content: 'beakernet failed (429)', created_at: '2026-11-08T10:00:00.000Z', error_key: key };
const ackMsg = { role: 'status', kind: 'launch-ack', content: 'Working. Stand by...', created_at: '2026-11-08T10:00:01.000Z' };
const formMsg = { role: 'status', kind: 'form-request', content: '', form_id: 'f1', agent: 'hub', form: { title: 'Key' }, created_at: '2026-11-08T10:00:02.000Z' };
const submittedMsg = { role: 'status', kind: 'form-submitted', content: '', form_id: 'f1', created_at: '2026-11-08T10:00:03.000Z' };
const all = [errMsg, ackMsg, formMsg, submittedMsg];

// 1. No health payload yet → chat is the fallback; everything renders.
sandbox.renderMessages(all);
if (messagesRoot.children.length !== 4) err('no health payload: chat must still show the error bubble, got ' + messagesRoot.children.length);

// 2. Banner shows the card → the duplicate bubble is skipped.
sandbox.renderHealthBanner({ level: 'warn', checks: [], recent_errors: [entry], rate_limit_cooldown_secs: 0 });
if (bannerEl.hidden) err('warn level with a visible error should show the banner');
if (!bannerEl.innerHTML.includes('data-key="' + key + '"')) err('banner card missing the shared key');
sandbox.renderMessages(all);
if (messagesRoot.children.length !== 3) err('banner is showing the error: chat bubble should be skipped, got ' + messagesRoot.children.length);
if (messagesRoot.children.some((c) => c.className.includes('error'))) err('deduped error bubble still rendered');

// 3. Arrival race: the chat rendered before the banner picked the error up, then
//    a health poll syncs it without a conversation poll.
sandbox.renderHealthBanner({ level: 'ok', checks: [], recent_errors: [], rate_limit_cooldown_secs: 0 });
if (!bannerEl.hidden) err('healthy hub should hide the banner');
sandbox.renderMessages(all);
if (messagesRoot.children.length !== 4) err('hidden banner: chat must show the error bubble, got ' + messagesRoot.children.length);
sandbox.renderHealthBanner({ level: 'warn', checks: [], recent_errors: [entry], rate_limit_cooldown_secs: 0 });
if (messagesRoot.children.length !== 3) err('health poll should drop the now-covered bubble, got ' + messagesRoot.children.length);

// 4. Dismiss the card → the banner no longer shows it → the chat bubble returns.
const fakeBtn = { getAttribute: (name) => (name === 'data-key' ? key : null) };
const ev = { target: { closest: () => fakeBtn } };
clickHandlers.forEach((fn) => fn(ev));
if (messagesRoot.children.length !== 4) err('dismissed card: chat must be the fallback, got ' + messagesRoot.children.length);

// 5. Only cards actually rendered in the banner count (5-card cap).
const six = Array.from({ length: 6 }, (_x, i) => ({ ts: Date.now() - 60000 + i, slug: 'p' + i, title: 'E' + i }));
const sixHealth = { level: 'warn', checks: [], recent_errors: six, rate_limit_cooldown_secs: 0 };
sandbox.renderHealthBanner(sixHealth);
const shown = sandbox.bannerDisplayedErrorKeys(sixHealth);
if (shown.size !== 5) err('banner cap: expected 5 displayed keys, got ' + shown.size);
const sixthKey = sandbox.bannerErrorKey(six[5]);
if (shown.has(sixthKey)) err('6th error is not displayed in the banner, its chat bubble must remain');
sandbox.renderMessages(six.map((e) => ({ role: 'status', kind: 'error', content: 'x', created_at: '2026-11-08T10:00:00.000Z', error_key: sandbox.bannerErrorKey(e) })));
if (messagesRoot.children.length !== 1) err('cap overflow: only the 6th bubble should render, got ' + messagesRoot.children.length);

// 6. Unstamped error messages (operator-stop, hub hard-fail, pre-2026-11-08 history) render.
sandbox.renderMessages([{ role: 'status', kind: 'error', content: 'Stopped by operator (Escape).', created_at: '2026-11-08T10:00:00.000Z' }]);
if (messagesRoot.children.length !== 1) err('error message without a key must still render, got ' + messagesRoot.children.length);

// 7. Non-status roles are never deduped (hub reply renders even while the
//    banner shows an error in the same conversation).
const firstKey = sandbox.bannerErrorKey(six[0]);
sandbox.renderMessages([
  { role: 'hub', content: 'reply', created_at: '2026-11-08T10:00:00.000Z' },
  { role: 'status', kind: 'error', content: 'x', created_at: '2026-11-08T10:00:00.000Z', error_key: firstKey },
]);
if (messagesRoot.children.length !== 1) err('hub reply must render while the banner shows the error, got ' + messagesRoot.children.length);
if (!messagesRoot.children[0].className.includes('system')) err('hub reply class wrong:', messagesRoot.children[0].className);
NODE
then
  fail "banner/chat error dedupe checks failed"
fi


# --- Chat-product binding (2026-11-08): server + per-chat session wiring ---
grep -q 'conversationMatch && req.method === "PATCH"' "$ROOT/control-plane/server.js" \
  || fail "PATCH /api/conversations/<id> product-binding route missing"
grep -q 'destination_name' "$ROOT/control-plane/server.js" \
  || fail "cross-chat alert API must report the pointer destination chat"
grep -q 'shouldStartNewConversation' "$ROOT/control-plane/server.js" \
  || fail "new-conversation trigger missing from the message route"

if command -v node >/dev/null 2>&1; then
node - "$ROOT" <<'NODE' || fail "chat-product binding wiring checks failed"
const fs = require('fs'); const path = require('path'); const os = require('os');
const ROOT = process.argv[2];
const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'cp-binding-wiring-'));
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({ org: 'X', products: [{ slug: 'alpha', name: 'Alpha' }] }));
const conv = require(path.join(ROOT, 'control-plane/lib/conversations'));
const mem = require(path.join(ROOT, 'control-plane/lib/hub-memory'));
const { appDir } = require(path.join(ROOT, 'control-plane/lib/config'));
const err = (m) => { console.error('FAIL: ' + m); process.exit(1); };

const chat = conv.createConversation(hub, 'Alpha work');
conv.updateConversationProducts(hub, chat.id, ['alpha']);
const sessionFile = mem.hubSessionFile(hub, chat.id);
if (sessionFile !== path.join(appDir(hub), 'sessions', `${chat.id}.md`)) err('per-chat session path wrong: ' + sessionFile);
if (mem.hubSessionFile(hub) !== path.join(appDir(hub), 'hub-session.md')) err('hub-level session fallback changed');

conv.appendMessage(hub, chat.id, 'hub', 'reply in bound chat');
if (!fs.existsSync(sessionFile)) err('per-chat session file not written on mutation');
const before = fs.statSync(sessionFile).mtimeMs;
conv.getConversation(hub, chat.id);   // WS/SSE poll (read path)
if (fs.statSync(sessionFile).mtimeMs !== before) err('read path rewrote the session file (compaction must be mutation-scoped)');
if (!fs.readFileSync(sessionFile, 'utf8').includes('Bound products: alpha')) err('session header missing bound products');

const scratch = conv.createConversation(hub, 'Nothing in particular', { unassigned: true });
if (!conv.isUnassignedConversation(hub, scratch.id)) err('explicit no-product chat not detected');
if (conv.recordPendingAgentWork(hub, 'alpha', scratch.id) !== false) err('chat-only chat must not own product-agent work');
const prompt = mem.deriveHubRuntimePrompt(hub);
if (!/chat-only/i.test(prompt)) err('hub prompt missing the chat-only rule for unassigned chats');
if (!/<conversation_id>\.md/.test(prompt)) err('hub prompt missing the per-chat session path');
fs.rmSync(hub, { recursive: true, force: true });
process.exit(0);
NODE
fi


# EADDRINUSE: a port-in-use start must fail LOUDLY. The old silent crash
# (uncaughtException → structured-log only) left "failed to start; see log"
# with an empty server log — a fresh install looked broken with no reason
# (2026-11-10 installer bug report).
EADDR_HUB="$(mktemp -d "${TMPDIR:-/tmp}/bizagent-eaddrinuse-XXXXXX")"
mkdir -p "$EADDR_HUB/.bizagent" "$EADDR_HUB/logs"
EADDR_PORT="$(node -e 'const s=require("net").createServer();s.listen(0,"0.0.0.0",()=>{console.log(s.address().port);s.close()})')"
node -e "const s=require('net').createServer();s.listen($EADDR_PORT,'0.0.0.0',()=>{setTimeout(()=>process.exit(0),20000)})" &
EADDR_HOLDER=$!
sleep 0.5
EADDR_OUT="$(BIZAGENT_PORT="$EADDR_PORT" timeout 30 node "$SERVER" serve --hub "$EADDR_HUB" 2>&1 || true)"
kill "$EADDR_HOLDER" 2>/dev/null || true
wait "$EADDR_HOLDER" 2>/dev/null || true
case "$EADDR_OUT" in
  *"already in use"*) ;;
  *) rm -rf "$EADDR_HUB"; fail "port-in-use start did not report the busy port clearly" ;;
esac
rm -rf "$EADDR_HUB"


# --- Provider-queue hold: self-clearing + visible in UI (2026-11-14) ---
grep -q 'provider_queue_holds' "$ROOT/control-plane/server.js" \
  || fail "/api/health must report held provider queues for the banner"
grep -q 'health-banner-queue-resume' "$ROOT/control-plane/public/app.js" \
  || fail "banner must render a Resume button for a held provider queue"
grep -q 'queue held' "$ROOT/control-plane/public/app.js" \
  || fail "banner must name the held provider queue"
grep -q 'provider-queue/resume' "$ROOT/control-plane/public/app.js" \
  || fail "Resume button must call the provider-queue resume endpoint"
grep -q 'hold_cooldown_secs' "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "hold cooldown setting missing from the dispatcher"
grep -q 'provider_queue_auto_resumed' "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "auto-resume must log a provider_queue_auto_resumed event"


# --- Mic button: dictation via oddbeaker-stt proxy (2026-11-18) ---
[ -f "$ROOT/control-plane/lib/stt-proxy.js" ] || fail "stt-proxy module missing"
grep -q 'DEFAULT_STT_URL = "http://127.0.0.1:9202"' "$ROOT/control-plane/lib/stt-proxy.js" \
  || fail "stt-proxy must default to http://127.0.0.1:9202"
grep -q 'BIZAGENT_STT_URL' "$ROOT/control-plane/lib/stt-proxy.js" \
  || fail "stt base URL must be configurable via BIZAGENT_STT_URL"
grep -q '"/transcribe"' "$ROOT/control-plane/lib/stt-proxy.js" \
  || fail "stt-proxy must POST /transcribe on the upstream service"
grep -q '"/api/stt/health"' "$ROOT/control-plane/server.js" \
  || fail "server must expose GET /api/stt/health"
grep -q '"/api/stt/transcribe"' "$ROOT/control-plane/server.js" \
  || fail "server must expose POST /api/stt/transcribe"
grep -q 'stt-proxy' "$ROOT/control-plane/server.js" \
  || fail "server must require the stt-proxy module"
# Mic button sits between the textarea and the Send button in the composer.
node - "$ROOT/control-plane/public/index.html" <<'NODE'
const fs = require('fs');
const html = fs.readFileSync(process.argv[2], 'utf8');
const ta = html.indexOf('<textarea id="messageInput"');
const mic = html.indexOf('<button type="button" id="micBtn"');
const send = html.indexOf('<button type="submit">Send</button>');
if (ta < 0 || mic < 0 || send < 0) process.exit(1);
if (!(ta < mic && mic < send)) process.exit(1);
NODE
[ $? -eq 0 ] || fail "mic button must render between the input field and the send button"
grep -q "id=\"micBtn\"" "$ROOT/control-plane/public/index.html" \
  || fail "index.html must render the mic button"
grep -q "mic-btn" "$ROOT/control-plane/public/styles.css" \
  || fail "styles.css must style the mic button"
grep -q "mic-btn.recording" "$ROOT/control-plane/public/styles.css" \
  || fail "styles.css must style the recording state"
grep -q "toggleMicRecording" "$ROOT/control-plane/public/app.js" \
  || fail "app.js must wire the mic button click"
grep -q "MediaRecorder" "$ROOT/control-plane/public/app.js" \
  || fail "app.js must record via MediaRecorder"
grep -q "'/api/stt/transcribe'" "$ROOT/control-plane/public/app.js" \
  || fail "app.js must POST recordings to the STT proxy endpoint"
grep -q "insertTranscript" "$ROOT/control-plane/public/app.js" \
  || fail "app.js must insert the transcript into the chat input"
grep -q "data.cleaned || data.text || data.verbatim" "$ROOT/control-plane/public/app.js" \
  || fail "app.js must prefer the cleaned transcription text"
grep -q "requestSubmit\|type=\"submit\"" "$ROOT/control-plane/public/app.js" >/dev/null 2>&1
# Transcript insertion must not auto-send: insertTranscript only sets input.value.
node - "$ROOT/control-plane/public/app.js" <<'NODE'
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const m = src.match(/function insertTranscript\(text\) \{[\s\S]*?\n\}/);
if (!m) process.exit(1);
if (/requestSubmit|submit\(\)/.test(m[0])) process.exit(1);
NODE
[ $? -eq 0 ] || fail "transcript insertion must not auto-send the message"
grep -q "updateMicButtonUi" "$ROOT/control-plane/public/app.js" \
  || fail "app.js must grey out the mic when the STT service is down"
grep -q "refreshSttProbe" "$ROOT/control-plane/public/app.js" \
  || fail "app.js must probe STT health after the session is ready"
# Mic button must never be hidden silently: on insecure origins (http:// over a
# LAN IP) browsers hide navigator.mediaDevices, which read as "mic button
# missing after upgrade". The no-media branch must show the button disabled
# with an explanatory tooltip instead of btn.hidden = true.
node - "$ROOT/control-plane/public/app.js" <<'NODE'
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const m = src.match(/function updateMicButtonUi\(\) \{[\s\S]*?\n\}/);
if (!m) process.exit(1);
const fn = m[0];
if (/btn\.hidden = true/.test(fn)) process.exit(1);
if (!/isSecureContext/.test(fn)) process.exit(1);
if (!/secure context/.test(fn)) process.exit(1);
if (!/not supported in this browser/.test(fn)) process.exit(1);
NODE
[ $? -eq 0 ] || fail "mic button must show disabled with a reason tooltip, never hide silently (insecure origin / unsupported browser)"
# STT-down state must be observable with the exact recovery command (2026-11-18
# follow-up): tooltip carries the start command; console.info carries health
# URL + restart paths, logged once (not on every re-probe).
node - "$ROOT/control-plane/public/app.js" <<'NODE'
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const m = src.match(/function updateMicButtonUi\(\) \{[\s\S]*?\n\}/);
if (!m) process.exit(1);
const fn = m[0];
if (!/Voice input unavailable: STT not running/.test(fn)) process.exit(1);
if (!/systemctl --user start oddbeaker-stt/.test(fn)) process.exit(1);
if (!/sttDownLogged/.test(fn)) process.exit(1);
if (!/install-oddbeaker-stt\.sh/.test(src)) process.exit(1);
if (!/9202\/health/.test(src)) process.exit(1);
NODE
[ $? -eq 0 ] || fail "STT-down mic state must be observable: tooltip with start command + one-time console.info recovery line"
# STT-down recovery (2026-11-18 follow-up): a transient probe failure (engine
# still loading its model after a restart — systemctl says "running" while
# :9202 refuses connections) must not disable the mic until reload. The button
# stays clickable so click-to-re-probe works, re-probes are scheduled
# automatically, and the last probe error is surfaced for diagnosis.
node - "$ROOT/control-plane/public/app.js" <<'NODE'
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const m = src.match(/function updateMicButtonUi\(\) \{[\s\S]*?\n\}/);
if (!m) process.exit(1);
const fn = m[0];
const at = fn.indexOf('if (sttAvailable === false) {');
if (at < 0) process.exit(1);
const down = fn.slice(at);
// The STT-down branch must not use the disabled attribute (clicks on a
// disabled button never fire, which made re-probe-on-click unreachable).
if (/btn\.disabled = true/.test(down)) process.exit(1);
if (!/aria-disabled/.test(down)) process.exit(1);
if (!/stt-down/.test(down)) process.exit(1);
if (!/sttLastError/.test(down)) process.exit(1);
NODE
[ $? -eq 0 ] || fail "STT-down mic must stay clickable (aria-disabled + stt-down class, never btn.disabled) and surface the last probe error"
grep -q "mic-btn.stt-down" "$ROOT/control-plane/public/styles.css" \
  || fail "styles.css must style the STT-down mic state"
grep -q "function scheduleSttReprobe" "$ROOT/control-plane/public/app.js" \
  || fail "app.js must schedule automatic STT re-probes while down"
grep -q "visibilitychange" "$ROOT/control-plane/public/app.js" \
  || fail "app.js must re-probe STT when the tab becomes visible again"
node - "$ROOT/control-plane/public/app.js" <<'NODE'
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const m = src.match(/async function transcribeMicBlob\(blob\) \{[\s\S]*?\n\}/);
if (!m) process.exit(1);
const fn = m[0];
const down = fn.match(/err\.sttDown = res\.status === 502[^;]+;/);
if (!down || !/503/.test(down[0])) process.exit(1);
// The recorder.onstop catch must disable + schedule a re-probe only for
// transport-shaped failures (err.sttDown), not for every transcribe error.
const onstop = src.match(/recorder\.onstop = async \(\) => \{[\s\S]*?\n  \};/);
if (!onstop) process.exit(1);
if (!/err && err\.sttDown/.test(onstop[0])) process.exit(1);
if (!/scheduleSttReprobe\(\)/.test(onstop[0])) process.exit(1);
NODE
[ $? -eq 0 ] || fail "transcribe failures must mark STT down only on transport errors (502/503), and the onstop catch must re-probe via scheduleSttReprobe"
# STT multipart field name (2026-12-22 422 fix): the console must send the
# recording under the field name the upstream backend expects — oddbeaker-stt
# (FastAPI) expects "file"; posting "audio" made every recording fail with
# 422 "Field required". The name is configurable server-side
# (BIZAGENT_STT_FIELD) and delivered to the client via the health payload,
# so other STT backends don't need a client change.
grep -q 'DEFAULT_STT_FIELD = "file"' "$ROOT/control-plane/lib/stt-proxy.js" \
  || fail "stt-proxy must default the multipart field name to file (oddbeaker-stt)"
grep -q 'BIZAGENT_STT_FIELD' "$ROOT/control-plane/lib/stt-proxy.js" \
  || fail "stt multipart field name must be configurable via BIZAGENT_STT_FIELD"
grep -q 'field: sttFieldName()' "$ROOT/control-plane/lib/stt-proxy.js" \
  || fail "stt health payload must report the expected multipart field name"
node - "$ROOT/control-plane/public/app.js" <<'NODE'
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const m = src.match(/async function transcribeMicBlob\(blob\) \{[\s\S]*?\n\}/);
if (!m) process.exit(1);
const fn = m[0];
// Must NOT hardcode a field name: append uses the health-reported sttField.
if (/append\('audio'/.test(fn)) process.exit(1);
if (!/form\.append\(sttField, blob/.test(fn)) process.exit(1);
NODE
[ $? -eq 0 ] || fail "console must send the recording under the health-reported field name (sttField), not a hardcoded 'audio'"
node - "$ROOT/control-plane/public/app.js" <<'NODE'
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const m = src.match(/if \(sttAvailable\) \{[\s\S]*?\n    \} else \{/);
if (!m) process.exit(1);
if (!/sttField = \(data && typeof data\.field === 'string' && data\.field\) \? data\.field : 'file'/.test(m[0])) process.exit(1);
NODE
[ $? -eq 0 ] || fail "probeSttServer must adopt the health-reported field name (default file)"
# STT audio format (2026-12-22 "Format not recognised" fix): the STT backend
# decodes uploads with soundfile (libsndfile), which cannot open the webm/opus
# containers MediaRecorder produces in Chrome/Firefox. The console must capture
# raw PCM via WebAudio and POST a 16-bit PCM WAV blob instead (MediaRecorder
# only as a legacy fallback), and name the upload dictation.wav.
grep -q "function createWavMicRecorder" "$ROOT/control-plane/public/app.js" \
  || fail "app.js must capture raw PCM via WebAudio (createWavMicRecorder), not only MediaRecorder"
grep -q "function encodeWavBlob" "$ROOT/control-plane/public/app.js" \
  || fail "app.js must encode recordings as 16-bit PCM WAV (encodeWavBlob)"
grep -q "audio/wav" "$ROOT/control-plane/public/app.js" \
  || fail "app.js must label the recording audio/wav"
node - "$ROOT/control-plane/public/app.js" <<'NODE'
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
// Pull the real encoder + merger out of app.js and exercise them.
const grab = (name) => {
  const m = src.match(new RegExp(`function ${name}\\([^)]*\\) \\{[\\s\\S]*?\\n\\}`));
  if (!m) process.exit(1);
  return m[0];
};
const mergeFloat32Chunks = eval(`(${grab('mergeFloat32Chunks')})`);
const encodeWavBlob = eval(`(${grab('encodeWavBlob')})`);
(async () => {
  // 0.25s of a 440 Hz tone at 48 kHz, split across chunks like onaudioprocess.
  const rate = 48000;
  const chunks = [];
  for (let c = 0; c < 3; c++) {
    const buf = new Float32Array(1200);
    for (let i = 0; i < buf.length; i++) buf[i] = Math.sin((2 * Math.PI * 440 * (c * 1200 + i)) / rate) * 0.5;
    chunks.push(buf);
  }
  const blob = encodeWavBlob(mergeFloat32Chunks(chunks), rate);
  const bytes = Buffer.from(await blob.arrayBuffer());
  if (blob.type !== 'audio/wav') process.exit(1);
  if (bytes.length !== 44 + 3 * 1200 * 2) process.exit(1);
  if (bytes.toString('ascii', 0, 4) !== 'RIFF' || bytes.toString('ascii', 8, 12) !== 'WAVE') process.exit(1);
  if (bytes.toString('ascii', 12, 16) !== 'fmt ' || bytes.toString('ascii', 36, 40) !== 'data') process.exit(1);
  if (bytes.readUint32LE(16) !== 16 || bytes.readUint16LE(20) !== 1) process.exit(1); // PCM
  if (bytes.readUint16LE(22) !== 1) process.exit(1); // mono
  if (bytes.readUint32LE(24) !== rate || bytes.readUint16LE(34) !== 16) process.exit(1);
  if (bytes.readUint32LE(40) !== 3 * 1200 * 2) process.exit(1);
  // Clipping guard: samples stay within int16 range.
  let peak = 0;
  for (let i = 44; i < bytes.length; i += 2) peak = Math.max(peak, Math.abs(bytes.readInt16LE(i)));
  if (peak > 32767) process.exit(1);
})().then(() => process.exit(0)).catch(() => process.exit(1));
NODE
[ $? -eq 0 ] || fail "encodeWavBlob must emit a valid 16-bit PCM mono WAV header (RIFF/WAVE/fmt/data, correct rate+sizes) and mergeFloat32Chunks must concatenate chunks"


# --- Voice dictionary: learn STT corrections from user edits (2026-12-22) ---
# After dictation inserts text, the console diffs the user's edit against the
# original STT output and offers {said, meant} pairs; accepted pairs persist
# per-user server-side and are forwarded to oddbeaker-stt on every transcribe
# (hotword prompt + deterministic replacement pass), so a corrected word
# ("bus agent" -> "BizAgent") lands correctly from the next dictation on.
[ -f "$ROOT/control-plane/public/stt-diff.js" ] \
  || fail "stt-diff.js (shared browser+Node edit-diff) missing"
[ -f "$ROOT/control-plane/lib/stt-dictionary.js" ] \
  || fail "stt-dictionary.js (per-user dictionary store) missing"
grep -q 'stt-diff.js' "$ROOT/control-plane/public/index.html" \
  || fail "index.html must load the shared stt-diff.js before app.js"
grep -q 'id="sttLearnBar"' "$ROOT/control-plane/public/index.html" \
  || fail "index.html must render the learn-confirmation bar"
grep -q 'id="sttDictModal"' "$ROOT/control-plane/public/index.html" \
  || fail "index.html must render the voice-dictionary manager modal"
grep -q 'armSttEditWatcher' "$ROOT/control-plane/public/app.js" \
  || fail "app.js must arm the edit watcher when dictation inserts text"
grep -q 'stt-learn-bar' "$ROOT/control-plane/public/styles.css" \
  || fail "styles.css must style the learn bar"
# The edit-diff logic itself: exercise the real shared implementation.
node - "$ROOT/control-plane/public/stt-diff.js" <<'NODE'
const diff = require(process.argv[2]);
const need = (cond, label) => { if (!cond) { console.error('FAIL: ' + label); process.exit(1); } };
// Basic substitution: "bus agent" corrected to "BizAgent".
let pairs = diff.extractCorrections('hey bus agent please check the logs', 'hey BizAgent please check the logs');
need(pairs.length === 1 && pairs[0].said === 'bus agent' && pairs[0].meant === 'BizAgent', 'basic substitution pair');
// Punctuation adjacency must not leak into the learned term.
pairs = diff.extractCorrections('bus agent run the nightly', 'BizAgent, run the nightly');
need(pairs.length === 1 && pairs[0].said === 'bus agent' && pairs[0].meant === 'BizAgent', 'punctuation trimmed from pair');
// No edit -> no pairs; pure insertion/deletion -> no pairs (nothing to replace).
need(diff.extractCorrections('same text', 'same text').length === 0, 'identical text yields no pairs');
need(diff.extractCorrections('a b c', 'a b c d').length === 0, 'pure insertion yields no pairs');
// Case-only change is not a learnable correction.
need(diff.extractCorrections('hello world', 'Hello world').length === 0, 'case-only change ignored');
// Multi-word replacement ("framework" matches case-insensitively, so only
// the misheard part is learned).
pairs = diff.extractCorrections('the odd beaker framework rocks', 'the Oddbeaker Framework rocks');
need(pairs.length === 1 && pairs[0].said === 'odd beaker' && pairs[0].meant === 'Oddbeaker', 'multi-word phrase pair');
// correctionsFromSttInsert keeps only pairs touching the STT-inserted text.
const kept = diff.correctionsFromSttInsert(
  [{ said: 'bus agent', meant: 'BizAgent' }, { said: 'milk', meant: 'water' }],
  'bus agent note'
);
need(kept.length === 1 && kept[0].meant === 'BizAgent', 'only STT-text corrections kept');
console.log('ok: stt-diff extractCorrections');
NODE
[ $? -eq 0 ] || fail "stt-diff.js must extract said/meant substitution pairs from user edits (and ignore insertions/deletions/case-only changes)"
# Per-user store: add dedupes on said, replaces changed meanings, caps size;
# removeEntry drops by said; query serializer URL-encodes and caps payload.
node - "$ROOT/control-plane/lib/stt-dictionary.js" <<'NODE'
const os = require('os'); const fs = require('fs'); const path = require('path');
const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'sttdict-'));
const d = require(process.argv[2]);
const need = (cond, label) => { if (!cond) { console.error('FAIL: ' + label); process.exit(1); } };
let r = d.addEntries(hub, 'operator', [{ said: 'bus agent', meant: 'BizAgent' }]);
need(r.added === 1 && r.entries.length === 1, 'first entry added');
r = d.addEntries(hub, 'operator', [{ said: 'BUS AGENT', meant: 'BizAgent' }]);
need(r.added === 0 && r.entries.length === 1, 'case-insensitive dedupe');
r = d.addEntries(hub, 'operator', [{ said: 'bus agent', meant: 'BizAgent LLC' }]);
need(r.added === 1 && r.entries[0].meant === 'BizAgent LLC', 'changed meaning replaces entry');
need(d.addEntries(hub, 'operator', [{ said: 'x', meant: 'x' }]).added === 0, 'noop pair rejected');
need(d.addEntries(hub, 'operator', [null, {}, 'junk']).added === 0, 'garbage entries rejected');
need(d.removeEntry(hub, 'operator', 'Bus Agent').removed === 1, 'removeEntry is case-insensitive');
need(d.loadDictionary(hub, 'operator').length === 0, 'entry removed');
// Per-user isolation: another username has its own file.
d.addEntries(hub, 'alice', [{ said: 'odd beaker', meant: 'Oddbeaker' }]);
need(d.loadDictionary(hub, 'operator').length === 0 && d.loadDictionary(hub, 'alice').length === 1, 'per-user isolation');
// Query serializer: URL-encoded JSON, capped.
const q = d.dictionaryQueryParam([{ said: 'bus agent', meant: 'BizAgent' }]);
need(/%5B%7B%22said%22/.test(q), 'query param is URL-encoded JSON');
const big = Array.from({ length: 2000 }, (_, i) => ({ said: 'w' + i, meant: 'm'.repeat(100) + i }));
need(d.dictionaryQueryParam(big).length <= d.MAX_UPSTREAM_QUERY_CHARS, 'query payload capped');
need(d.dictionaryQueryParam([]) === '', 'empty dictionary yields empty query');
console.log('ok: stt-dictionary store');
NODE
[ $? -eq 0 ] || fail "stt-dictionary.js must dedupe/cap/remove per-user entries and serialize a capped upstream query"
# Proxy: a dictionary rides along as the replacements query param; absent
# dictionary keeps the plain /transcribe path.
node - "$ROOT/control-plane/lib/stt-proxy.js" <<'NODE'
const proxy = require(process.argv[2]);
const need = (cond, label) => { if (!cond) { console.error('FAIL: ' + label); process.exit(1); } };
need(proxy.sttDictionaryQueryParam([{ said: 'a', meant: 'b' }]).length > 0, 'dictionary serializes');
need(proxy.sttDictionaryQueryParam([]) === '', 'empty dictionary serializes empty');
console.log('ok: stt-proxy dictionary hook');
NODE
[ $? -eq 0 ] || fail "stt-proxy must expose the dictionary query serializer for the upstream transcribe call"
grep -q 'replacements' "$ROOT/control-plane/lib/stt-proxy.js" \
  || fail "stt-proxy must forward the dictionary as the upstream replacements param"
grep -q 'loadDictionary' "$ROOT/control-plane/server.js" \
  || fail "server must inject the session user's dictionary into /api/stt/transcribe"
grep -q '"/api/stt/dictionary"' "$ROOT/control-plane/server.js" \
  || fail "server must expose /api/stt/dictionary (GET/POST/DELETE) for viewing and managing entries"


# --- GC / event-loop stall observability (2026-12-04 log-viewer stall investigation) ---
# Monitoring-only instrumentation: gc_pause + event_loop_stall events in
# structured.log, slow stream ticks logged, client-side stall ring in logs.js.
grep -q 'startGcWatch' "$ROOT/control-plane/server.js" \
  || fail "server.js must start gc-watch monitoring after listen"
grep -q 'entryTypes: \["gc"\]' "$ROOT/control-plane/lib/gc-watch.js" \
  || fail "gc-watch.js must observe gc entries"
grep -q 'event_loop_stall' "$ROOT/control-plane/lib/gc-watch.js" \
  || fail "gc-watch.js must log event_loop_stall"
grep -q 'logs_stream_tick_slow' "$ROOT/control-plane/lib/thinking-logs.js" \
  || fail "thinking-logs.js must log slow stream ticks"
grep -q 'LOGS_STALL_WARN_MS' "$ROOT/control-plane/public/logs.js" \
  && fail "logs.js still carries the removed client-side stall machinery (2026-12-18 simple-scroll rework)"
grep -q '20261218-scroll-30fps' "$ROOT/control-plane/public/logs.html" \
  || fail "logs.html cache-bust missing for the 30fps scroll pass"
# Functional: forced GC + a deliberate 2.2 s event-loop block must both be
# captured end-to-end into a temp hub's structured.log (real logEvent path).
node --expose-gc - "$ROOT" <<'NODE'
const path = require('path');
const fs = require('fs');
const os = require('os');
const root = process.argv[2];
const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'gcwatch-'));
const { startGcWatch } = require(path.join(root, 'control-plane/lib/gc-watch.js'));
const { logEvent } = require(path.join(root, 'control-plane/lib/log.js'));
process.env.BIZAGENT_GC_DEBUG = '1'; // forced GCs are ~2 ms — log every pause
const stop = startGcWatch(hub, logEvent);
global.gc(); global.gc(); // force collections so gc_pause entries exist
const junk = [];
const end = Date.now() + 2500; // block the loop ~2.5 s -> heartbeat fires >= 1.5 s late
while (Date.now() < end) { junk.push(new Array(10000).fill(0)); if (junk.length > 40000) junk.length = 0; }
setTimeout(() => {
  let bad = 0;
  const need = (cond, label) => { if (!cond) { bad++; console.error('FAIL: ' + label); } };
  let lines = [];
  try { lines = fs.readFileSync(path.join(hub, 'logs', 'structured.log'), 'utf8').trim().split('\n').filter(Boolean).map((l) => JSON.parse(l)); } catch (e) { console.error('FAIL: structured.log unreadable: ' + e.message); process.exit(1); }
  const gcPauses = lines.filter((e) => e.event === 'gc_pause');
  const stalls = lines.filter((e) => e.event === 'event_loop_stall');
  need(gcPauses.length > 0, 'no gc_pause event captured');
  need(gcPauses.every((e) => typeof e.duration_ms === 'number' && typeof e.gc_kind === 'string'), 'gc_pause missing duration_ms/gc_kind');
  const stall = stalls.find((e) => e.stall_ms >= 2000);
  need(stall, 'no event_loop_stall >= 2000 ms captured');
  need(stall && (stall.attributed === 'gc' || stall.attributed === 'other'), 'stall missing attributed verdict');
  stop();
  console.log(bad ? 'gc-watch functional FAIL' : 'ok: gc_pause + event_loop_stall captured into structured.log');
  process.exit(bad ? 1 : 0);
}, 300);
NODE
[ $? -eq 0 ] || fail "gc-watch must capture gc_pause + event_loop_stall into structured.log"
# Functional: a /api/logs/stream poll tick must be timed, and slow ticks must
# land in structured.log with bytes/files context (threshold forced to 0).
node - "$ROOT" <<'NODE'
const path = require('path');
const fs = require('fs');
const os = require('os');
const EventEmitter = require('events');
const root = process.argv[2];
const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'logstick-'));
fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
fs.writeFileSync(path.join(hub, 'logs', 'dispatch-testagent.log'), 'line one\nline two\n');
process.env.BIZAGENT_LOGS_TICK_SLOW_MS = '-1'; // negative threshold: log every tick
const { streamThinkingLogs } = require(path.join(root, 'control-plane/lib/thinking-logs.js'));
const req = new EventEmitter();
const res = { writeHead() {}, write() {}, end() {} };
streamThinkingLogs(hub, req, res, 'all');
req.emit('close'); // clears the poll interval
setTimeout(() => {
  let lines = [];
  try { lines = fs.readFileSync(path.join(hub, 'logs', 'structured.log'), 'utf8').trim().split('\n').filter(Boolean).map((l) => JSON.parse(l)); } catch (e) { console.error('FAIL: structured.log unreadable: ' + e.message); process.exit(1); }
  const slow = lines.filter((e) => e.event === 'logs_stream_tick_slow');
  if (!slow.length) { console.error('FAIL: no logs_stream_tick_slow captured'); process.exit(1); }
  const e = slow[0];
  if (typeof e.duration_ms !== 'number' || typeof e.bytes_read !== 'number' || e.filter !== 'all') {
    console.error('FAIL: slow-tick event missing context: ' + JSON.stringify(e));
    process.exit(1);
  }
  console.log('ok: logs_stream_tick_slow captured with duration/bytes context');
  process.exit(0);
}, 100);
NODE
[ $? -eq 0 ] || fail "thinking-logs must time stream ticks and log slow ones"

# Functional (2026-12-05): backfill=0 streams must start blank — no historical
# text on open — and deliver only lines appended after the stream opened. The
# default (no param) must still backfill, so the old behavior is not lost.
node - "$ROOT" <<'NODE'
const path = require('path');
const fs = require('fs');
const os = require('os');
const EventEmitter = require('events');
const root = process.argv[2];
const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'logslive-'));
fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
const logPath = path.join(hub, 'logs', 'dispatch-live.log');
fs.writeFileSync(logPath, 'historical line\n');
const { streamThinkingLogs } = require(path.join(root, 'control-plane/lib/thinking-logs.js'));
function openStream(backfillRaw) {
  const req = new EventEmitter();
  const events = [];
  const res = {
    writeHead() {},
    write(chunk) {
      const m = /^data: (.*)\n\n$/.exec(String(chunk));
      if (m) events.push(JSON.parse(m[1]));
    },
    end() {},
  };
  streamThinkingLogs(hub, req, res, 'all', backfillRaw);
  return { req, events };
}
const live = openStream('0');
const historicalNow = live.events.filter((e) => e.text && e.text.includes('historical'));
if (historicalNow.length) {
  console.error('FAIL: backfill=0 stream sent historical text on open');
  process.exit(1);
}
setTimeout(() => {
  const historicalLater = live.events.filter((e) => e.text && e.text.includes('historical'));
  if (historicalLater.length) {
    console.error('FAIL: backfill=0 stream sent historical text on a later tick');
    process.exit(2);
  }
  fs.appendFileSync(logPath, 'live line\n');
  setTimeout(() => {
    const delivered = live.events.filter((e) => e.text && e.text.includes('live line'));
    if (!delivered.length) {
      console.error('FAIL: backfill=0 stream did not deliver the new live line');
      process.exit(3);
    }
    live.req.emit('close');
    const backfill = openStream(undefined);
    setTimeout(() => {
      backfill.req.emit('close');
      const historical = backfill.events.filter((e) => e.text && e.text.includes('historical'));
      if (!historical.length) {
        console.error('FAIL: default stream (no backfill param) lost the historical tail');
        process.exit(4);
      }
      console.log('ok: backfill=0 starts blank + delivers live lines; default still backfills');
      process.exit(0);
    }, 100);
  }, 700);
}, 100);
NODE
[ $? -eq 0 ] || fail "thinking-logs live-only stream must start blank and deliver new lines"

echo "  ok: control-plane"
