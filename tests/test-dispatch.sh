#!/usr/bin/env bash
# test-dispatch.sh
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fail() { echo "  FAIL: $1"; exit 1; }

grep -q "bizagent-control-plane.js.*dispatch-once" "$ROOT/scripts/bizagent-dispatch.sh" \
  || fail "bizagent-dispatch.sh does not delegate to the Node control plane"
grep -q "install-control-plane.sh" "$ROOT/scripts/install-dispatch.sh" \
  || fail "install-dispatch.sh does not delegate to install-control-plane.sh"
grep -q "resolveHubCliName\|hub_agent" "$ROOT/control-plane/lib/config.js" \
  || fail "control plane does not resolve hub CLI name from registry"
grep -q "BIZAGENT_CLI_EXTRA_ARGS" "$ROOT/control-plane/lib/cli-config.js" \
  || fail "cli-config does not honor BIZAGENT_CLI_EXTRA_ARGS env override"
grep -q "maxConcurrency\|agentSlots\|agent_slots" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher does not enforce concurrency tiers"
grep -q "hubSlots\|hub_slots\|liveHubCount" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing hub/agent slot tiers"
grep -q "allowConcurrency\|serialBusy" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing allow_concurrency serial gate"
grep -q "tryLock" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing per-agent lock"
grep -q "buildAgentTurnPrompt" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing product-agent turn injection"
# Markdown no-hard-wrap rule must also be in the turn-prompt fallback standing
# text (used when an agent's .dispatch.md is missing).
grep -q "never hard-wrap text at a column width" "$ROOT/control-plane/lib/hub-memory.js" \
  || fail "hub-memory.js turn-prompt fallback missing markdown no-hard-wrap rule"

if ! command -v node >/dev/null 2>&1; then
  echo "  ok: bizagent-dispatch.sh wrapper (live dispatch skipped; node not installed)"
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/agents/alpha/inbox/archive" "$TMP/agents/alpha/outbox" "$TMP/outbox" "$TMP/inbox" "$TMP/logs" "$TMP/templates"
cat > "$TMP/registry.json" <<'JSON'
{
  "settings": {
    "dispatch": { "max_concurrency": 1, "lock_lease_secs": 60 },
    "hub_agent": { "provider": "grok", "cliName": "grok", "model": "grok-4.5" }
  },
  "products": [{ "slug": "alpha", "name": "Alpha", "agent_name": "Agent A", "provider": "grok", "cliName": "grok", "projects": [] }]
}
JSON
cat > "$TMP/cli.json" <<'JSON'
{
  "_runtime": {
    "executable": "scripts/bizagent-agent",
    "promptFlag": "-f",
    "flags": { "extra": "-y" }
  },
  "grok": {
    "baseURL": "https://api.x.ai/v1",
    "keyEnv": "XAI_API_KEY",
    "models": ["grok-4.5"]
  }
}
JSON
cp "$ROOT/templates/dispatch.md.template" "$TMP/templates/dispatch.md.template"
cat > "$TMP/agents/alpha/inbox/2026-07-09-test.md" <<'MSG'
---
from: hub
to: alpha
date: 2026-07-09
subject: test
---
body
MSG
BIZAGENT_DRY_RUN=1 node "$ROOT/scripts/bizagent-control-plane.js" dispatch-once --hub "$TMP" >/dev/null
[ -f "$TMP/agents/alpha/.dispatch.md" ] || fail "dispatch prompt not generated"
[ ! -d "$TMP/agents/alpha/.lock" ] || fail "dry-run dispatch left a lock"
# H6 (2026-11-15 review): the rendered dispatch prompt must never ship a
# literal {{PRODUCT_SLUG}} — agents copying the form-request example would
# mail the hub from a bogus sender.
if grep -q "{{PRODUCT_SLUG}}" "$TMP/agents/alpha/.dispatch.md"; then
  fail "dispatch prompt contains unsubstituted {{PRODUCT_SLUG}}"
fi
grep -q -- "--from alpha" "$TMP/agents/alpha/.dispatch.md" \
  || fail "dispatch prompt form-request example not bound to the agent slug"
# 2026-11-19 cross-conversation leak: the dispatch prompt must carry the
# stale-body-file rule (never send a --body-file you did not just write).
grep -q "did not just write" "$TMP/agents/alpha/.dispatch.md" \
  || fail "dispatch prompt missing stale-body-file rule"

# --- Small-model dispatch profile (2026-12-06 ternary navigability, iter 1) ---
# Registry products with "small_model": true render the minimal standing block
# (~2 KB) instead of the full dispatch template; agents without the flag are
# unaffected. ensureDispatchPrompt must also work without an explicit registry
# arg (loads registry.json itself).
TMP2="$(mktemp -d)"
trap 'rm -rf "$TMP" "$TMP2"' EXIT
mkdir -p "$TMP2/agents/beta/inbox" "$TMP2/agents/gamma" "$TMP2/templates" "$TMP2/logs"
cp "$ROOT/templates/dispatch.md.template" "$TMP2/templates/"
cp "$ROOT/templates/dispatch.small-model.md.template" "$TMP2/templates/"
cat > "$TMP2/registry.json" <<'JSON'
{ "products": [
  { "slug": "beta", "name": "Beta", "provider": "grok", "small_model": true,
    "projects": [{ "name": "beta-proj", "path": "../dev/beta-proj" }, { "name": "ghost-proj", "path": "missing-proj" }] },
  { "slug": "gamma", "name": "Gamma", "provider": "grok", "projects": [] }
] }
JSON
node -e "
const d = require('$ROOT/control-plane/lib/dispatcher');
d.ensureDispatchPrompt('$TMP2', 'beta');
d.ensureDispatchPrompt('$TMP2', 'gamma');
" || fail "ensureDispatchPrompt threw"
[ -f "$TMP2/agents/beta/.dispatch.md" ] || fail "small-model dispatch prompt not generated"
grep -q "## Your projects" "$TMP2/agents/beta/.dispatch.md" || fail "small-model prompt missing projects section"
# Path anchoring (2026-12-14, corrected per hub mail 2026-12-14T040812Z): project
# paths render as RESOLVED ABSOLUTE paths (registry paths are hub-root-relative,
# so path.resolve normalizes the ..). Deliberately NO existence check / MISSING
# flag: a path that "looks wrong" is not evidence the directory is missing, and
# flagging registry projects as absent false-positives exactly when the path is
# misread (the original TT failure mode).
expected_proj="$(dirname "$TMP2")/dev/beta-proj"  # path.resolve(hub, '../dev/beta-proj') normalizes the ..
grep -q -- "- beta-proj — $expected_proj" "$TMP2/agents/beta/.dispatch.md" || fail "small-model prompt missing resolved absolute project line"
if grep -q -- "— ../dev/beta-proj" "$TMP2/agents/beta/.dispatch.md"; then
  fail "small-model prompt leaked a hub-relative project path (must be resolved absolute)"
fi
grep -q -- "- ghost-proj — $TMP2/missing-proj" "$TMP2/agents/beta/.dispatch.md" || fail "small-model prompt missing absolute path for absent project"
if grep -q -- "(MISSING" "$TMP2/agents/beta/.dispatch.md"; then
  fail "small-model prompt flags a project MISSING (existence checks were deliberately dropped — hub correction 2026-12-14T040812Z)"
fi
grep -q "directory_path" "$TMP2/agents/beta/.dispatch.md" || fail "small-model prompt missing directory_path resolve rule"
if grep -q "{{projects}}\|{{slug}}" "$TMP2/agents/beta/.dispatch.md"; then
  fail "small-model prompt contains unsubstituted placeholders"
fi
if grep -q "kind: defer-wake" "$TMP2/agents/beta/.dispatch.md"; then
  fail "small-model prompt leaked full-template ops content"
fi
size=$(wc -c < "$TMP2/agents/beta/.dispatch.md")
[ "$size" -le 2800 ] || fail "small-model standing block too large: $size bytes (cap 2800; raised from the ternary-era 2500 by the 2026-12-14 path-anchoring lines — ternary effort closed 2026-12-08)"
grep -q "kind: defer-wake" "$TMP2/agents/gamma/.dispatch.md" || fail "standard agent lost the full dispatch template"
if grep -q "## Your projects" "$TMP2/agents/gamma/.dispatch.md"; then
  fail "standard agent wrongly rendered the small-model template"
fi
# Missing small template falls back to the standard template (no launch break).
rm "$TMP2/templates/dispatch.small-model.md.template"
node -e "
const d = require('$ROOT/control-plane/lib/dispatcher');
d.ensureDispatchPrompt('$TMP2', 'beta');
" || fail "ensureDispatchPrompt threw with small template missing"
grep -q "kind: defer-wake" "$TMP2/agents/beta/.dispatch.md" || fail "missing small template did not fall back to standard"
rm -rf "$TMP2"

# --- 30-min lock-lease double-dispatch fix (2026-09-07) ---
# (a) live lock pid + age>lease must NOT steal; (b) dead pid may reclaim;
# (c) same mail not re-dispatched while running; (d) stop kills without lock;
# (e) 2026-12-08: isAgentActive is purely PID-derived — a live
#     `src/index.js -f <turnfile>` CLI process lights the slug; a lock pid
#     alone (recycled pid / CP placeholder) must NOT, and process death turns
#     the light off even though a stale lock dir is still on disk.
if ! node - "$ROOT" "$TMP" <<'NODE'
const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');
const root = process.argv[2];
const tmp = process.argv[3];
const {
  tryLock,
  isAgentActive,
  pendingUndispatchedMail,
  markMailDispatched,
  clearDispatchState,
  findAgentCliPid,
  stopAgentTurn,
} = require(path.join(root, 'control-plane/lib/dispatcher'));

const hub = path.join(tmp, 'lockhub');
fs.mkdirSync(path.join(hub, 'agents', 'alpha', 'inbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents', 'alpha', 'outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { max_concurrency: 1, lock_lease_secs: 60 } },
  products: [{ slug: 'alpha', name: 'Alpha', agent_name: 'Agent A', provider: 'grok', cliName: 'grok', projects: [] }],
}));

const lock = path.join(hub, 'agents', 'alpha', '.lock');
fs.mkdirSync(path.join(hub, '.bizagent', 'prompts', 'turns'), { recursive: true });
const fail = (code, msg) => { console.error(msg); process.exit(code); };
// Real turn-file shape: agent-<slug>-<epoch-ms>-<hex>.md (the `-f` argument),
// under this hub's .bizagent/prompts/turns/ — the /proc scan is hub-scoped to
// that dir (2026-12-30), so fake CLI turn files must live at the real path.
const turnFile = (slug, id) => path.join(hub, '.bizagent', 'prompts', 'turns', `agent-${slug}-${id}-feed01.md`);
const fakeCliArgs = (slug, id) => [
  '-e', 'setTimeout(()=>{},60000)', 'src/index.js', '-f', turnFile(slug, id),
];
// The /proc scan caches ~1s; poll until the scanner sees the new reality.
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitUntil(fn, what) {
  const deadline = Date.now() + 4000;
  for (;;) {
    let v;
    try { v = fn(); } catch (_e) { v = null; }
    if (v) return v;
    if (Date.now() > deadline) fail(98, `timed out waiting for ${what}`);
    await sleep(100);
  }
}

(async () => {
  // (e) PID-derived lights, negative half: a lock pid that is alive but is
  // NOT an agent CLI process (recycled pid / CP placeholder) must not light
  // the slug — this is the stuck-lights root cause class.
  const sleeper = spawn(process.execPath, ['-e', 'setTimeout(()=>{},60000)'], { stdio: 'ignore' });
  fs.mkdirSync(lock, { recursive: true });
  fs.writeFileSync(path.join(lock, 'pid'), String(sleeper.pid));
  fs.writeFileSync(path.join(lock, 'start'), String(Math.floor(Date.now() / 1000) - 99999)); // age >> lease
  await waitUntil(() => {
    try { process.kill(sleeper.pid, 0); return true; } catch (_e) { return false; }
  }, 'sleeper visible');
  await sleep(1100); // let the scan cache expire
  if (isAgentActive(hub, 'alpha', 60)) fail(1, 'isAgentActive must be false: lock pid alive but no agent CLI process');
  if (findAgentCliPid(hub, 'alpha')) fail(11, 'findAgentCliPid must not match a non-CLI lock pid');

  // (a) live pid + age>lease must NOT steal (lock exclusion unchanged).
  if (tryLock(hub, 'alpha', 60)) fail(2, 'tryLock stole a live lock past lease');
  const kept = fs.readFileSync(path.join(lock, 'pid'), 'utf8').trim();
  if (kept !== String(sleeper.pid)) fail(3, 'tryLock clobbered the live lock');

  // (e) positive half: a live CLI process for the slug lights it — lock or no lock.
  const fake = spawn(
    process.execPath,
    fakeCliArgs('alpha', '1730000000001'),
    { stdio: 'ignore', detached: true },
  );
  await waitUntil(() => findAgentCliPid(hub, 'alpha') === String(fake.pid), 'fake cli visible in /proc');
  if (!isAgentActive(hub, 'alpha', 60)) fail(12, 'isAgentActive must be true while the CLI process is alive');

  // (c) same mail not re-dispatched while running (marker holds past retry window).
  const inbox = path.join(hub, 'agents', 'alpha', 'inbox');
  const mail = path.join(inbox, '2026-09-07-same-mail.md');
  fs.writeFileSync(mail, '---\nfrom: hub\nto: alpha\ndate: 2026-09-07\nsubject: same\n---\nbody\n');
  markMailDispatched(hub, 'alpha', [mail], 60);
  const stateFile = path.join(hub, '.bizagent', 'dispatch-state', 'alpha.json');
  const st = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
  st.handled.forEach((h) => { h.dispatchedAt = Math.floor(Date.now() / 1000) - 99999; });
  fs.writeFileSync(stateFile, JSON.stringify(st, null, 2));
  const fresh = pendingUndispatchedMail(hub, 'alpha', 60, 60);
  if (fresh.some((f) => path.basename(f) === path.basename(mail))) {
    fail(4, 'marked mail must not be pending again while slug is running');
  }

  // (d) stop kills without lock: leftover bizagent-agent child scan + kill.
  fs.rmSync(lock, { recursive: true, force: true }); // simulate stolen/expired lock
  const killed = await stopAgentTurn(hub, 'alpha');
  if (!killed) fail(6, 'stopAgentTurn must kill leftover child without lock');
  const t0 = Date.now();
  let alive = true;
  while (Date.now() - t0 < 5000) {
    try { process.kill(fake.pid, 0); alive = true; } catch (_e) { alive = false; break; }
    await new Promise((r) => setTimeout(r, 50));
  }
  if (alive) fail(7, 'leftover child still alive after stop');
  // Abnormal ending (SIGKILL): the light must go off even though a stale
  // lock dir with the dead turn's pid would still be on disk.
  fs.mkdirSync(lock, { recursive: true });
  fs.writeFileSync(path.join(lock, 'pid'), String(fake.pid));
  fs.writeFileSync(path.join(lock, 'start'), String(Math.floor(Date.now() / 1000)));
  await waitUntil(() => !isAgentActive(hub, 'alpha', 60), 'light off after process death');
  if (!fs.existsSync(lock)) fail(13, 'stale lock should still exist here (recovery sweep owns the cleanup)');

  // (b) dead pid may reclaim.
  const dead = spawn(process.execPath, ['-e', 'process.exit(0)'], { stdio: 'ignore' });
  await new Promise((r) => dead.on('exit', r));
  fs.rmSync(lock, { recursive: true, force: true });
  fs.mkdirSync(lock, { recursive: true });
  fs.writeFileSync(path.join(lock, 'pid'), String(dead.pid));
  fs.writeFileSync(path.join(lock, 'start'), String(Math.floor(Date.now() / 1000) - 99999));
  if (!tryLock(hub, 'alpha', 60)) fail(9, 'dead lock must be reclaimed');
  const newPid = fs.readFileSync(path.join(lock, 'pid'), 'utf8').trim();
  if (newPid !== String(process.pid)) fail(10, `reclaimed lock must hold CP pid (${newPid})`);

  // Cleanup
  try { process.kill(sleeper.pid, 'SIGKILL'); } catch (_e) { /* gone */ }
  try { fs.rmSync(lock, { recursive: true, force: true }); } catch (_e) { /* ignore */ }
  clearDispatchState(hub, 'alpha');
})().catch((err) => { console.error('unexpected throw:', err); process.exit(99); });
NODE
then
  fail "lock-lease live-owner / leftover-kill unit checks failed"
fi

# --- Operator stop quarantines inbox mail (2026-11-20) ---
# Light click / Escape: pending inbox mail moves to <inbox>/quarantine/ (full
# file preserved), inbox ends empty, dispatch cannot re-pick it, and the hub
# PTL gets a review notice (product agents only). The roster provider-change
# stop path (no opts) must NOT quarantine — its pending mail is re-dispatched.
if ! node - "$ROOT" "$TMP" <<'NODE'
const fs = require('fs');
const path = require('path');
const root = process.argv[2];
const tmp = process.argv[3];
const { stopAgentTurn, quarantineInboxAfterOperatorStop } = require(path.join(root, 'control-plane/lib/dispatcher'));
const { pendingMail, inboxQuarantineDir } = require(path.join(root, 'control-plane/lib/mail'));

const fail = (code, msg) => { console.error(msg); process.exit(code); };

function makeHub(name) {
  const hub = path.join(tmp, name);
  for (const dir of [
    path.join(hub, 'agents', 'alpha', 'inbox'),
    path.join(hub, 'agents', 'alpha', 'outbox'),
    path.join(hub, 'inbox'),
    path.join(hub, 'outbox'),
    path.join(hub, 'logs'),
  ]) fs.mkdirSync(dir, { recursive: true });
  return hub;
}

function writeMail(inbox, name, to) {
  const file = path.join(inbox, name);
  fs.writeFileSync(file, `---\nfrom: hub\nto: ${to}\ndate: 2026-11-20\nsubject: quarantine-test\n---\nbody-${name}\n`);
  return file;
}

(async () => {
  // (1) Product agent stop: inbox emptied into quarantine, notice mailed to hub.
  const hub = makeHub('quarantine-hub');
  const inbox = path.join(hub, 'agents', 'alpha', 'inbox');
  writeMail(inbox, '2026-11-20-task.md', 'alpha');
  await stopAgentTurn(hub, 'alpha', { quarantineInbox: true });
  const qdir = inboxQuarantineDir(hub, 'alpha');
  const qfiles = fs.existsSync(qdir) ? fs.readdirSync(qdir).filter((f) => f.endsWith('.md')) : [];
  if (qfiles.length !== 1 || qfiles[0] !== '2026-11-20-task.md') fail(1, `quarantine must hold the original file (got: ${qfiles.join(',')})`);
  const qcontent = fs.readFileSync(path.join(qdir, '2026-11-20-task.md'), 'utf8');
  if (!qcontent.startsWith('---\nfrom: hub') || !qcontent.includes('body-2026-11-20-task.md')) fail(2, 'quarantined file must keep full frontmatter + body');
  if (pendingMail(hub, 'alpha').length !== 0) fail(3, 'inbox must be empty after operator stop');
  const noticeDir = path.join(hub, 'agents', 'alpha', 'outbox');
  const notices = fs.readdirSync(noticeDir).filter((f) => f.endsWith('.md'));
  if (notices.length !== 1) fail(4, `hub PTL must get exactly one quarantine notice (got ${notices.length})`);
  const notice = fs.readFileSync(path.join(noticeDir, notices[0]), 'utf8');
  if (!notice.includes('agents/alpha/inbox/quarantine/2026-11-20-task.md')) fail(5, 'notice must list the quarantined path');
  if (!notice.includes('Do not re-dispatch')) fail(6, 'notice must tell the PTL not to re-dispatch');

  // (2) Quarantined mail is invisible to the dispatcher/pendingMail scan.
  if (pendingMail(hub, 'alpha').some((f) => f.includes('quarantine'))) fail(7, 'pendingMail must not see quarantine subdir');

  // (3) Hub Escape stop: hub inbox mail quarantined, no self-addressed notice.
  writeMail(path.join(hub, 'inbox'), '2026-11-20-hub-task.md', 'hub');
  await stopAgentTurn(hub, 'hub', { quarantineInbox: true });
  const hubQ = path.join(hub, 'inbox', 'quarantine');
  if (!fs.existsSync(path.join(hubQ, '2026-11-20-hub-task.md'))) fail(8, 'hub inbox mail must be quarantined on Escape stop');
  if (pendingMail(hub, 'hub').length !== 0) fail(9, 'hub inbox must be empty after Escape stop');
  const hubOutboxNotices = fs.readdirSync(path.join(hub, 'outbox')).filter((f) => f.endsWith('.md'));
  if (hubOutboxNotices.length !== 0) fail(10, 'hub stop must not write a self-addressed notice');

  // (4) Default stop (roster provider-change path) must NOT quarantine.
  const hub2 = makeHub('roster-stop-hub');
  const inbox2 = path.join(hub2, 'agents', 'alpha', 'inbox');
  writeMail(inbox2, '2026-11-20-keep.md', 'alpha');
  await stopAgentTurn(hub2, 'alpha');
  if (pendingMail(hub2, 'alpha').length !== 1) fail(11, 'stop without quarantineInbox must leave pending mail in place');
  if (fs.existsSync(inboxQuarantineDir(hub2, 'alpha'))) fail(12, 'stop without quarantineInbox must not create quarantine dir');

  // (5) Empty inbox: no quarantine dir churn, no notice.
  const hub3 = makeHub('empty-stop-hub');
  const moved = quarantineInboxAfterOperatorStop(hub3, 'alpha');
  if (moved.length !== 0) fail(13, 'empty inbox must quarantine nothing');
  if (fs.readdirSync(path.join(hub3, 'agents', 'alpha', 'outbox')).length !== 0) fail(14, 'empty inbox must not mail a notice');
})().catch((err) => { console.error('unexpected throw:', err); process.exit(99); });
NODE
then
  fail "operator-stop inbox quarantine checks failed"
fi

# allow_concurrency=false serializes hub + product agents (at most one live turn).
if ! node - "$ROOT" <<'NODE'
const fs = require('fs');
const os = require('os');
const path = require('path');
const root = process.argv[2];
const { loadRuntimeConfig } = require(path.join(root, 'control-plane/lib/config'));
const { dispatchPendingAgents } = require(path.join(root, 'control-plane/lib/dispatcher'));

const prevEnv = process.env.BIZAGENT_ALLOW_CONCURRENCY;
delete process.env.BIZAGENT_ALLOW_CONCURRENCY;
const prevDry = process.env.BIZAGENT_DRY_RUN;
process.env.BIZAGENT_DRY_RUN = '1';

function writeMail(dir, name, to, body) {
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, name), [
    '---',
    'from: hub',
    `to: ${to}`,
    'date: 2026-10-20',
    'subject: status',
    '---',
    '',
    body,
  ].join('\n'));
}

function fail(code, msg) {
  console.error(msg);
  process.exit(code);
}

const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'bizagent-serial-dispatch-'));
fs.mkdirSync(path.join(hub, 'inbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
fs.mkdirSync(path.join(hub, 'templates'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents/alpha/inbox/archive'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents/alpha/outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents/beta/inbox/archive'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents/beta/outbox'), { recursive: true });
fs.writeFileSync(path.join(hub, 'templates/dispatch.md.template'), "You are '{{slug}}'.\n");
fs.writeFileSync(path.join(hub, 'agents/alpha/agent.md'), '# Alpha\n');
fs.writeFileSync(path.join(hub, 'agents/beta/agent.md'), '# Beta\n');
fs.writeFileSync(path.join(hub, 'cli.json'), JSON.stringify({
  _runtime: { executable: 'scripts/bizagent-agent', promptFlag: '-f', flags: { extra: '-y' } },
  grok: { baseURL: 'https://api.x.ai/v1', keyEnv: 'XAI_API_KEY', models: ['grok-4.5'] },
}));
writeMail(path.join(hub, 'agents/alpha/inbox'), '2026-10-20-alpha.md', 'alpha', 'alpha please');
writeMail(path.join(hub, 'agents/beta/inbox'), '2026-10-20-beta.md', 'beta', 'beta please');
writeMail(path.join(hub, 'inbox'), '2026-10-20-hub.md', 'hub', 'hub please');

fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: {
    dispatch: {
      max_concurrency: 8,
      agent_slots: 8,
      hub_slots: 1,
      lock_lease_secs: 60,
      allow_concurrency: false,
    },
    hub_agent: { provider: 'grok', cliName: 'grok', model: 'grok-4.5' },
  },
  products: [
    { slug: 'alpha', name: 'Alpha', agent_name: 'Agent A', provider: 'grok', cliName: 'grok', projects: [] },
    { slug: 'beta', name: 'Beta', agent_name: 'Agent B', provider: 'grok', cliName: 'grok', projects: [] },
  ],
}));

const serial = dispatchPendingAgents(loadRuntimeConfig(hub));
if (serial.launched !== 1) fail(1, `serial flag should launch 1, got ${JSON.stringify(serial)}`);
if (serial.skippedCap < 1) fail(2, `serial flag should skip remaining, got ${JSON.stringify(serial)}`);
if (serial.allowConcurrency !== false) fail(3, `result.allowConcurrency should be false, got ${JSON.stringify(serial)}`);

// Env=0 forces serial even when registry allows concurrency.
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: {
    dispatch: {
      max_concurrency: 8,
      agent_slots: 8,
      hub_slots: 1,
      lock_lease_secs: 60,
      allow_concurrency: true,
    },
    hub_agent: { provider: 'grok', cliName: 'grok', model: 'grok-4.5' },
  },
  products: [
    { slug: 'alpha', name: 'Alpha', agent_name: 'Agent A', provider: 'grok', cliName: 'grok', projects: [] },
    { slug: 'beta', name: 'Beta', agent_name: 'Agent B', provider: 'grok', cliName: 'grok', projects: [] },
  ],
}));
process.env.BIZAGENT_ALLOW_CONCURRENCY = '0';
const forced = dispatchPendingAgents(loadRuntimeConfig(hub));
if (forced.allowConcurrency !== false) fail(4, `env=0 should force allowConcurrency false, got ${JSON.stringify(forced)}`);
if (forced.launched !== 1) fail(5, `env=0 should still serialize, got ${JSON.stringify(forced)}`);

delete process.env.BIZAGENT_ALLOW_CONCURRENCY;
fs.rmSync(hub, { recursive: true, force: true });
if (prevEnv === undefined) delete process.env.BIZAGENT_ALLOW_CONCURRENCY;
else process.env.BIZAGENT_ALLOW_CONCURRENCY = prevEnv;
if (prevDry === undefined) delete process.env.BIZAGENT_DRY_RUN;
else process.env.BIZAGENT_DRY_RUN = prevDry;
NODE
then
  fail "allow_concurrency serial dispatch checks failed"
fi

# Fleet-wide rate-limit cooldown (operator request 2026-10-21): a 429 pauses
# every launch until the window expires; each new 429 extends it.
if ! node - "$ROOT" <<'NODE'
const fs = require('fs');
const os = require('os');
const path = require('path');
const root = process.argv[2];
const { loadRuntimeConfig } = require(path.join(root, 'control-plane/lib/config'));
const dispatcher = require(path.join(root, 'control-plane/lib/dispatcher'));

function fail(code, msg) {
  console.error(msg);
  process.exit(code);
}

const prevDry = process.env.BIZAGENT_DRY_RUN;
process.env.BIZAGENT_DRY_RUN = '1';

const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'bizagent-rate-limit-cooldown-'));
fs.mkdirSync(path.join(hub, 'inbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
fs.mkdirSync(path.join(hub, 'templates'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents/alpha/inbox/archive'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents/alpha/outbox'), { recursive: true });
fs.writeFileSync(path.join(hub, 'templates/dispatch.md.template'), "You are '{{slug}}'.\n");
fs.writeFileSync(path.join(hub, 'agents/alpha/agent.md'), '# Alpha\n');
fs.writeFileSync(path.join(hub, 'cli.json'), JSON.stringify({
  _runtime: { executable: 'scripts/bizagent-agent', promptFlag: '-f', flags: { extra: '-y' } },
  grok: { baseURL: 'https://api.x.ai/v1', keyEnv: 'XAI_API_KEY', models: ['grok-4.5'] },
}));
fs.writeFileSync(path.join(hub, 'agents/alpha/inbox/2026-10-21-alpha.md'), [
  '---', 'from: hub', 'to: alpha', 'date: 2026-10-21', 'subject: status', '---', '', 'alpha please', '',
].join('\n'));
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: {
    dispatch: { max_concurrency: 8, agent_slots: 8, hub_slots: 1, lock_lease_secs: 60 },
    hub_agent: { provider: 'grok', cliName: 'grok', model: 'grok-4.5' },
  },
  products: [{ slug: 'alpha', name: 'Alpha', agent_name: 'Agent A', provider: 'grok', cliName: 'grok', projects: [] }],
}));

// Cooldown secs: default 120, clamped to [30, 3600].
if (dispatcher.rateLimitCooldownSecs(undefined) !== 120) fail(1, 'cooldown secs default must be 120');
if (dispatcher.rateLimitCooldownSecs({ settings: { dispatch: { rate_limit_cooldown_secs: 5 } } }) !== 30) fail(2, 'cooldown secs must clamp to min 30');
if (dispatcher.rateLimitCooldownSecs({ settings: { dispatch: { rate_limit_cooldown_secs: 99999 } } }) !== 3600) fail(3, 'cooldown secs must clamp to max 3600');

// No cooldown file -> remaining 0, dispatch proceeds.
if (dispatcher.rateLimitCooldownRemaining(hub) !== 0) fail(4, 'remaining must be 0 with no cooldown file');
const before = dispatcher.dispatchPendingAgents(loadRuntimeConfig(hub));
if (before.launched !== 1) fail(5, `dispatch should launch without cooldown, got ${JSON.stringify(before)}`);

// Marking a cooldown gates every launch and reports the window.
const waited = dispatcher.markRateLimitCooldown(hub, 120);
if (waited !== 120) fail(6, `markRateLimitCooldown should wait 120s, got ${waited}`);
if (dispatcher.rateLimitCooldownRemaining(hub) <= 0) fail(7, 'remaining must be > 0 during cooldown');
const gated = dispatcher.dispatchPendingAgents(loadRuntimeConfig(hub));
if (gated.launched !== 0) fail(8, `cooldown must gate launches, got ${JSON.stringify(gated)}`);
if (!gated.rateLimitCooldownSecs) fail(9, `cooldown result should report the window, got ${JSON.stringify(gated)}`);

// A new 429 extends (never shortens) the window.
const extended = dispatcher.markRateLimitCooldown(hub, 120);
if (extended < 120) fail(10, `new 429 must extend the window, got ${extended}`);

// Expired window clears the gate.
const file = path.join(hub, '.bizagent', 'rate-limit-cooldown.json');
const data = JSON.parse(fs.readFileSync(file, 'utf8'));
data.until = Math.floor(Date.now() / 1000) - 1;
fs.writeFileSync(file, JSON.stringify(data));
if (dispatcher.rateLimitCooldownRemaining(hub) !== 0) fail(11, 'expired cooldown must report 0 remaining');

fs.rmSync(hub, { recursive: true, force: true });
if (prevDry === undefined) delete process.env.BIZAGENT_DRY_RUN;
else process.env.BIZAGENT_DRY_RUN = prevDry;
NODE
then
  fail "rate-limit cooldown dispatch checks failed"
fi

# Per-provider rate-limit cooldowns + slot buckets (2026-10-22): a 429 on one
# provider freezes only that provider's bucket; other providers keep running.
if ! node - "$ROOT" <<'NODE'
const fs = require('fs');
const os = require('os');
const path = require('path');
const root = process.argv[2];
const { loadRuntimeConfig } = require(path.join(root, 'control-plane/lib/config'));
const dispatcher = require(path.join(root, 'control-plane/lib/dispatcher'));

function fail(code, msg) {
  console.error(msg);
  process.exit(code);
}

const prevDry = process.env.BIZAGENT_DRY_RUN;
process.env.BIZAGENT_DRY_RUN = '1';

const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'bizagent-provider-buckets-'));
fs.mkdirSync(path.join(hub, 'inbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
fs.mkdirSync(path.join(hub, 'templates'), { recursive: true });
for (const slug of ['alpha', 'beta', 'gamma']) {
  fs.mkdirSync(path.join(hub, `agents/${slug}/inbox/archive`), { recursive: true });
  fs.mkdirSync(path.join(hub, `agents/${slug}/outbox`), { recursive: true });
  fs.writeFileSync(path.join(hub, `agents/${slug}/agent.md`), `# ${slug}\n`);
  fs.writeFileSync(path.join(hub, `agents/${slug}/inbox/2026-10-22-${slug}.md`), [
    '---', 'from: hub', 'to: ' + slug, 'date: 2026-10-22', 'subject: status', '---', '', slug + ' please', '',
  ].join('\n'));
}
fs.writeFileSync(path.join(hub, 'templates/dispatch.md.template'), "You are '{{slug}}'.\n");
fs.writeFileSync(path.join(hub, 'cli.json'), JSON.stringify({
  _runtime: { executable: 'scripts/bizagent-agent', promptFlag: '-f', flags: { extra: '-y' } },
  venice: { baseURL: 'https://api.venice.ai/api/v1', keyEnv: 'VENICE_API_KEY', models: ['venice-model'] },
  grok: { baseURL: 'https://api.x.ai/v1', keyEnv: 'XAI_API_KEY', models: ['grok-4.5'] },
}));
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: {
    dispatch: { agent_slots: { venice: 2, grok: 1 }, hub_slots: 1, lock_lease_secs: 60 },
    hub_agent: { provider: 'venice', model: 'venice-model' },
  },
  products: [
    { slug: 'alpha', name: 'Alpha', provider: 'venice', projects: [] },
    { slug: 'beta', name: 'Beta', provider: 'venice', projects: [] },
    { slug: 'gamma', name: 'Gamma', provider: 'grok', projects: [] },
  ],
}));

// Provider resolution from registry fields.
const registry = JSON.parse(fs.readFileSync(path.join(hub, 'registry.json'), 'utf8'));
if (dispatcher.agentProvider(registry, 'alpha') !== 'venice') fail(1, 'alpha provider must resolve to venice');
if (dispatcher.agentProvider(registry, 'gamma') !== 'grok') fail(1, 'gamma provider must resolve to grok');
if (dispatcher.agentProvider(registry, 'hub') !== 'venice') fail(2, 'hub provider must resolve from hub_agent');
if (dispatcher.agentProvider(registry, 'ghost') !== '') fail(3, 'unknown slug provider must be empty');

// Per-provider slot caps from the agent_slots map + API-queue serialization
// (2026-10-23): venice launches alpha; beta (same provider) is deferred to a
// later tick by the 0.5s same-provider spacing; grok launches gamma.
const first = dispatcher.dispatchPendingAgents(loadRuntimeConfig(hub));
if (first.launched !== 2) fail(4, `per-provider caps + spacing should launch alpha+gamma, got ${JSON.stringify(first)}`);
if (first.skippedSpacing !== 1) fail(4, `beta must wait for the same-provider API-queue spacing, got ${JSON.stringify(first)}`);
if (first.runningByProvider.venice !== 1 || first.runningByProvider.grok !== 1) {
  fail(5, `running counts must be per provider, got ${JSON.stringify(first.runningByProvider)}`);
}
// Next tick: beta's deferred venice launch goes out (spacing is per tick).
const firstB = dispatcher.dispatchPendingAgents(loadRuntimeConfig(hub));
if (firstB.launched !== 1) fail(4, `deferred beta must launch on the next tick, got ${JSON.stringify(firstB)}`);
if (firstB.runningByProvider.venice !== 1) {
  fail(5, `beta must count under venice on the next tick, got ${JSON.stringify(firstB.runningByProvider)}`);
}

// A Venice 429 freezes only the venice bucket: hub (venice) and alpha/beta
// are gated, gamma (grok) still launches.
const waited = dispatcher.markRateLimitCooldown(hub, 120, 'venice');
if (waited !== 120) fail(6, `venice cooldown should wait 120s, got ${waited}`);
if (dispatcher.rateLimitCooldownRemaining(hub, 'venice') <= 0) fail(7, 'venice remaining must be > 0');
if (dispatcher.rateLimitCooldownRemaining(hub, 'grok') !== 0) fail(8, 'grok must be unaffected');
// Fresh pending mail for the next round.
for (const slug of ['alpha', 'beta', 'gamma']) {
  fs.writeFileSync(path.join(hub, `agents/${slug}/inbox/2026-10-22-${slug}-2.md`), [
    '---', 'from: hub', 'to: ' + slug, 'date: 2026-10-22', 'subject: retry', '---', '', slug + ' again', '',
  ].join('\n'));
}
const gated = dispatcher.dispatchPendingAgents(loadRuntimeConfig(hub));
if (gated.launched !== 1) fail(9, `only grok should launch during venice cooldown, got ${JSON.stringify(gated)}`);
if (!gated.rateLimitCooldownSecs) fail(10, 'result should report the max cooldown window');
if (gated.rateLimitCooldownSecs !== dispatcher.maxRateLimitCooldownRemaining(hub)) {
  fail(11, 'reported window must match max across provider files');
}

// Fleet-wide fallback (unnamed provider) gates every bucket.
dispatcher.markRateLimitCooldown(hub, 60, '');
fs.writeFileSync(path.join(hub, 'agents/gamma/inbox/2026-10-22-gamma-3.md'), [
  '---', 'from: hub', 'to: gamma', 'date: 2026-10-22', 'subject: retry', '---', '', 'gamma again', '',
].join('\n'));
const fleetGated = dispatcher.dispatchPendingAgents(loadRuntimeConfig(hub));
if (fleetGated.launched !== 0) fail(12, `fleet-wide cooldown must gate all launches, got ${JSON.stringify(fleetGated)}`);

// Expire both windows; everything dispatches again.
for (const name of ['rate-limit-cooldown-venice.json', 'rate-limit-cooldown.json']) {
  const file = path.join(hub, '.bizagent', name);
  const data = JSON.parse(fs.readFileSync(file, 'utf8'));
  data.until = Math.floor(Date.now() / 1000) - 1;
  fs.writeFileSync(file, JSON.stringify(data));
}
if (dispatcher.maxRateLimitCooldownRemaining(hub) !== 0) fail(13, 'all cooldowns expired must report 0');

fs.rmSync(hub, { recursive: true, force: true });
if (prevDry === undefined) delete process.env.BIZAGENT_DRY_RUN;
else process.env.BIZAGENT_DRY_RUN = prevDry;
NODE
then
  fail "per-provider cooldown/slot bucket checks failed"
fi

echo "  ok: bizagent-dispatch.sh"

# Provider dispatch queue (2026-10-23): exponential backoff on consecutive
# failures (60s -> 120s -> 300s -> 900s cap), a max-retry hold that stops
# auto-retries and notifies once, success clears, and the hub can resume.
# Also: error-classifier tightening + configurable recent-error banner TTL.
if ! node - "$ROOT" <<'NODE'
const fs = require('fs');
const os = require('os');
const path = require('path');
const root = process.argv[2];
const { loadRuntimeConfig } = require(path.join(root, 'control-plane/lib/config'));
const dispatcher = require(path.join(root, 'control-plane/lib/dispatcher'));
const { classifyProviderError } = require(path.join(root, 'control-plane/lib/provider-errors'));

function fail(code, msg) {
  console.error(msg);
  process.exit(code);
}

const prevDry = process.env.BIZAGENT_DRY_RUN;
process.env.BIZAGENT_DRY_RUN = '1';

// --- Error classifier tightening (operator report 2026-10-23) ---
const rl = classifyProviderError('request failed with status 429: too many requests');
if (!rl || rl.kind !== 'rate_limit') fail(1, 'standalone 429 must classify as rate_limit');
const notRl = classifyProviderError('fetched 1429 records from the export path');
if (notRl && notRl.kind === 'rate_limit') fail(2, 'embedded 429 substring must NOT classify as rate_limit');
const conn = classifyProviderError('Connection error while reaching the provider endpoint');
if (!conn || conn.kind !== 'network') fail(3, '"Connection error" must classify as network');

// --- Recent-error banner TTL (settings.dispatch.recent_error_ttl_secs) ---
if (dispatcher.recentErrorTtlSecs(undefined) !== 300) fail(4, 'recent-error TTL default must be 300');
if (dispatcher.recentErrorTtlSecs({ settings: { dispatch: { recent_error_ttl_secs: 5 } } }) !== 30) {
  fail(5, 'recent-error TTL must clamp to min 30');
}
if (dispatcher.recentErrorTtlSecs({ settings: { dispatch: { recent_error_ttl_secs: 999999 } } }) !== 24 * 3600) {
  fail(6, 'recent-error TTL must clamp to max 24h');
}

// --- API queue spacing setting ---
if (dispatcher.apiMinIntervalMs(undefined) !== 500) fail(7, 'api_min_interval_ms default must be 500');
if (dispatcher.apiMinIntervalMs({ settings: { dispatch: { api_min_interval_ms: -3 } } }) !== 0) {
  fail(8, 'api_min_interval_ms must clamp to min 0');
}

// --- Provider queue state machine ---
const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'bizagent-provider-queue-'));
fs.mkdirSync(path.join(hub, 'inbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'outbox'), { recursive: true });
fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
fs.mkdirSync(path.join(hub, 'templates'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents/alpha/inbox/archive'), { recursive: true });
fs.mkdirSync(path.join(hub, 'agents/alpha/outbox'), { recursive: true });
fs.writeFileSync(path.join(hub, 'agents/alpha/agent.md'), '# alpha\n');
fs.writeFileSync(path.join(hub, 'agents/alpha/inbox/2026-10-23-alpha.md'), [
  '---', 'from: hub', 'to: alpha', 'date: 2026-10-23', 'subject: status', '---', '', 'alpha please', '',
].join('\n'));
fs.writeFileSync(path.join(hub, 'templates/dispatch.md.template'), "You are '{{slug}}'.\n");
fs.writeFileSync(path.join(hub, 'cli.json'), JSON.stringify({
  _runtime: { executable: 'scripts/bizagent-agent', promptFlag: '-f', flags: { extra: '-y' } },
  grok: { baseURL: 'https://api.x.ai/v1', keyEnv: 'XAI_API_KEY', models: ['grok-4.5'] },
}));
const registry = {
  settings: {
    dispatch: { agent_slots: 2, lock_lease_secs: 60 },
    hub_agent: { provider: 'grok', model: 'grok-4.5' },
  },
  products: [{ slug: 'alpha', name: 'Alpha', agent_name: 'Agent A', provider: 'grok', projects: [] }],
};
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify(registry));

// Ladder: 60 -> 120 -> 300 -> 900 (cap), hold at the 5th consecutive failure.
const ladder = dispatcher.failureBackoffLadder(registry);
if (ladder.join(',') !== '60,120,300,900') fail(9, `backoff ladder must be 60,120,300,900, got ${ladder.join(',')}`);
if (dispatcher.maxProviderFailures(registry) !== 5) fail(10, 'max_provider_failures default must be 5');
let held = null;
for (let i = 1; i <= 5; i += 1) {
  const q = dispatcher.recordProviderFailure(hub, registry, 'grok', 'rate_limit');
  if (q.consecutive !== i) fail(11, `consecutive must be ${i}, got ${q.consecutive}`);
  if (q.held !== (i >= 5)) fail(11, `held must be ${i >= 5} at ${i} consecutive failures`);
  if (i === 5) held = q;
}
if (!held || !held.justHeld) fail(12, 'queue must report justHeld on the transition into hold');
const gateHeld = dispatcher.providerQueueGate(hub, 'grok');
if (!gateHeld.held) fail(13, 'gate must report held after max consecutive failures');
if (dispatcher.providerQueueGate(hub, 'venice').held) fail(13, 'other providers must be unaffected');

// Held provider gates launches; resume clears the hold and mail dispatches.
const gated = dispatcher.dispatchPendingAgents(loadRuntimeConfig(hub));
if (gated.launched !== 0) fail(14, `held provider must gate launches, got ${JSON.stringify(gated)}`);
if (gated.skippedQueue !== 1) fail(14, `held provider must count a skippedQueue, got ${JSON.stringify(gated)}`);
dispatcher.resumeProviderQueue(hub, 'grok');
if (dispatcher.providerQueueGate(hub, 'grok').held) fail(15, 'resume must clear the hold');
const resumed = dispatcher.dispatchPendingAgents(loadRuntimeConfig(hub));
if (resumed.launched !== 1) fail(16, `resumed provider must launch again, got ${JSON.stringify(resumed)}`);

// Success clears backoff (no hold left, counter reset).
dispatcher.recordProviderFailure(hub, registry, 'grok', 'network');
if (dispatcher.providerQueueGate(hub, 'grok').backoffRemaining <= 0) {
  fail(17, 'failure must set a backoff window');
}
dispatcher.recordProviderSuccess(hub, 'grok');
const cleared = dispatcher.providerQueueGate(hub, 'grok');
if (cleared.held || cleared.backoffRemaining > 0 || cleared.consecutive !== 0) {
  fail(18, `success must clear backoff + hold, got ${JSON.stringify(cleared)}`);
}

// --- Self-clearing hold + skipped counter + held-queue listing (2026-11-14) ---
if (dispatcher.holdCooldownSecs(registry) !== 900) fail(19, 'hold_cooldown_secs default must be 900');
if (dispatcher.holdCooldownSecs({ settings: { dispatch: { hold_cooldown_secs: 5 } } }) !== 60) {
  fail(19, 'hold_cooldown_secs must clamp to a 60s floor');
}
if (dispatcher.holdCooldownSecs({ settings: { dispatch: { hold_cooldown_secs: 999999 } } }) !== 86400) {
  fail(19, 'hold_cooldown_secs must clamp to a 24h ceiling');
}
// Hold the queue again; a held provider counts skipped launches. Fresh
// pending mail first (the earlier resume run marked the original mail
// dispatched, so a new message is needed to exercise the gate).
fs.writeFileSync(path.join(hub, 'agents/alpha/inbox/2026-11-14-alpha-2.md'), [
  '---', 'from: hub', 'to: alpha', 'date: 2026-11-14', 'subject: retry', '---', '', 'alpha again', '',
].join('\n'));
for (let i = 0; i < 5; i += 1) dispatcher.recordProviderFailure(hub, registry, 'grok', 'network');
const qfile = path.join(hub, '.bizagent/provider-queue/grok.json');
const heldState = JSON.parse(fs.readFileSync(qfile, 'utf8'));
if (!heldState.held) fail(19, 'queue must be held before the auto-resume checks');
const skippedRun = dispatcher.dispatchPendingAgents(loadRuntimeConfig(hub));
if (skippedRun.skippedQueue !== 1) fail(19, `held provider must count a skippedQueue, got ${JSON.stringify(skippedRun)}`);
const afterSkip = JSON.parse(fs.readFileSync(qfile, 'utf8'));
if (afterSkip.skipped !== 1) fail(19, `held skip must be counted in the queue state, got ${JSON.stringify(afterSkip)}`);
const holds = dispatcher.listHeldProviderQueues(hub, registry);
if (holds.length !== 1 || holds[0].provider !== 'grok' || holds[0].skipped !== 1 || holds[0].cooldown_remaining_secs <= 0) {
  fail(19, `listHeldProviderQueues must report the held grok queue, got ${JSON.stringify(holds)}`);
}
// Age the hold past the cooldown: the gate auto-resumes it and clears state.
heldState.heldAt = Math.floor(Date.now() / 1000) - 901; // past the 900s default cooldown
fs.writeFileSync(qfile, JSON.stringify(heldState));
const expiredGate = dispatcher.providerQueueGate(hub, 'grok');
if (expiredGate.held) fail(19, 'an expired hold must auto-resume in the gate');
const afterAuto = JSON.parse(fs.readFileSync(qfile, 'utf8'));
if (afterAuto.held || afterAuto.consecutive !== 0 || !afterAuto.auto_resumed) {
  fail(19, `expired hold must be cleared with auto_resumed, got ${JSON.stringify(afterAuto)}`);
}
if (dispatcher.listHeldProviderQueues(hub, registry).length !== 0) {
  fail(19, 'no held queues may remain after the cooldown auto-resume');
}
const autoResumed = dispatcher.dispatchPendingAgents(loadRuntimeConfig(hub));
if (autoResumed.launched !== 1) fail(19, `auto-resumed provider must launch again, got ${JSON.stringify(autoResumed)}`);

fs.rmSync(hub, { recursive: true, force: true });
if (prevDry === undefined) delete process.env.BIZAGENT_DRY_RUN;
else process.env.BIZAGENT_DRY_RUN = prevDry;
NODE
then
  fail "provider queue / classifier / banner TTL checks failed"
fi

# --- Safe mode suspends only product agents; hub PTL keeps turning (2026-11-01) ---
if ! node - "$ROOT" <<'NODE'
const fs = require('fs');
const os = require('os');
const path = require('path');
const root = process.argv[2];
const { loadRuntimeConfig } = require(path.join(root, 'control-plane/lib/config'));
const dispatcher = require(path.join(root, 'control-plane/lib/dispatcher'));
const safeMode = require(path.join(root, 'control-plane/lib/safe-mode'));

function fail(code, msg) {
  console.error(msg);
  process.exit(code);
}

const prevDry = process.env.BIZAGENT_DRY_RUN;
process.env.BIZAGENT_DRY_RUN = '1';

const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'bizagent-safe-mode-dispatch-'));
for (const dir of ['inbox', 'outbox', 'logs', 'templates', 'agents/alpha/inbox/archive', 'agents/alpha/outbox']) {
  fs.mkdirSync(path.join(hub, dir), { recursive: true });
}
fs.writeFileSync(path.join(hub, 'agents/alpha/agent.md'), '# alpha\n');
fs.writeFileSync(path.join(hub, 'templates/dispatch.md.template'), "You are '{{slug}}'.\n");
fs.writeFileSync(path.join(hub, 'cli.json'), JSON.stringify({
  _runtime: { executable: 'scripts/bizagent-agent', promptFlag: '-f', flags: { extra: '-y' } },
  grok: { baseURL: 'https://api.x.ai/v1', keyEnv: 'XAI_API_KEY', models: ['grok-4.5'] },
}));
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { agent_slots: 2, lock_lease_secs: 60 }, hub_agent: { provider: 'grok', model: 'grok-4.5' } },
  products: [{ slug: 'alpha', name: 'Alpha', agent_name: 'Agent A', provider: 'grok', projects: [] }],
}));
const mail = (dir, name) => fs.writeFileSync(path.join(hub, dir, name), [
  '---', 'from: hub', 'to: x', 'date: 2026-11-01', 'subject: t', '---', '', 'body', '',
].join('\n'));
mail('agents/alpha/inbox', '2026-11-01-alpha.md');
mail('inbox', '2026-11-01-hub.md');

const stateFile = (slug) => path.join(hub, '.bizagent', 'dispatch-state', `${slug}.json`);

// 1) Safe-mode flag active: product agent suspended, hub still dispatched.
fs.mkdirSync(path.join(hub, '.bizagent'), { recursive: true });
if (!safeMode.enterSafeMode(hub, 'health emergency: test')) fail(1, 'enterSafeMode must write the flag');
const suspended = dispatcher.dispatchPendingAgents(loadRuntimeConfig(hub));
if (suspended.suspendProductAgents !== true) fail(2, `safe mode must suspend product agents, got ${JSON.stringify(suspended)}`);
if ((suspended.skippedSuspended || 0) !== 1) fail(3, `safe mode must count the suspended agent, got ${JSON.stringify(suspended)}`);
if (fs.existsSync(stateFile('alpha'))) fail(4, 'safe mode must NOT mark product-agent mail dispatched');
if (!fs.existsSync(stateFile('hub'))) fail(5, 'safe mode must still dispatch the hub PTL (markers missing)');

// 2) Explicit config override suspends even without the flag file.
safeMode.exitSafeMode(hub);
fs.rmSync(stateFile('hub'), { force: true });
const forced = dispatcher.dispatchPendingAgents({ ...loadRuntimeConfig(hub), suspendProductAgents: true });
if (forced.suspendProductAgents !== true || (forced.skippedSuspended || 0) !== 1) {
  fail(7, `explicit suspendProductAgents must suspend, got ${JSON.stringify(forced)}`);
}
if (fs.existsSync(stateFile('alpha'))) fail(8, 'explicit suspension must not dispatch product agents');

// 3) Flag cleared (health recovered): product agents dispatch again.
const resumed = dispatcher.dispatchPendingAgents(loadRuntimeConfig(hub));
if (resumed.suspendProductAgents === true) fail(9, 'clearing the flag must resume product agents');
if (!fs.existsSync(stateFile('alpha'))) fail(10, 'product-agent mail must dispatch once safe mode clears');

fs.rmSync(hub, { recursive: true, force: true });
if (prevDry === undefined) delete process.env.BIZAGENT_DRY_RUN;
else process.env.BIZAGENT_DRY_RUN = prevDry;
NODE
then
  fail "safe-mode product-agent suspension checks failed"
fi

# --- Mid-turn mail must survive pending and get its own dispatch (2026-12-24) ---
# Operator-reported bug: mail arriving while a turn is in flight was archived
# unread (agent bulk-archive encouraged by vague prompt wording) and never
# answered. Regression covers the framework side:
# (a) dispatcher: mail that arrives after markMailDispatched is NOT swallowed —
#     it stays pending-undispatched and gets its own turn;
# (b) turn prompts carry explicit by-filename archive guidance (no globs, no
#     whole-inbox mv; mid-turn arrivals stay pending).
if ! node - "$ROOT" <<'NODE'
const fs = require('fs');
const os = require('os');
const path = require('path');
const root = process.argv[2];
const dispatcher = require(path.join(root, 'control-plane/lib/dispatcher'));
const { buildAgentTurnPrompt } = require(path.join(root, 'control-plane/lib/hub-memory'));

function fail(code, msg) {
  console.error(msg);
  process.exit(code);
}

const prevDry = process.env.BIZAGENT_DRY_RUN;
process.env.BIZAGENT_DRY_RUN = '1';

const hub = fs.mkdtempSync(path.join(os.tmpdir(), 'bizagent-midturn-mail-'));
for (const dir of ['agents/alpha/inbox/archive', 'agents/alpha/outbox', 'logs']) {
  fs.mkdirSync(path.join(hub, dir), { recursive: true });
}
fs.writeFileSync(path.join(hub, 'agents/alpha/agent.md'), '# alpha\n');
fs.writeFileSync(path.join(hub, 'registry.json'), JSON.stringify({
  settings: { dispatch: { agent_slots: 2, lock_lease_secs: 60 } },
  products: [{ slug: 'alpha', name: 'Alpha', agent_name: 'Agent A', provider: 'grok', projects: [] }],
}));
const writeMail = (name) => fs.writeFileSync(path.join(hub, 'agents/alpha/inbox', name), [
  '---', 'from: hub', 'to: alpha', 'date: 2026-12-24', 'subject: t', '---', '', 'body', '',
].join('\n'));

const RETRY = 60, LEASE = 60;
const inbox = path.join(hub, 'agents/alpha/inbox');

// (a) Launch-time snapshot: only mail A is pending and gets marked dispatched.
writeMail('2026-12-24T160000Z--hub--alpha.md');
const mailA = path.join(inbox, '2026-12-24T160000Z--hub--alpha.md');
dispatcher.markMailDispatched(hub, 'alpha', [mailA], RETRY, LEASE);

// Mid-turn arrival: mail B lands while the turn is in flight.
writeMail('2026-12-24T160100Z--hub--alpha.md');
const mailB = path.join(inbox, '2026-12-24T160100Z--hub--alpha.md');

// B must still be pending-undispatched: it was never part of the launch
// snapshot, so the next tick must give it its own turn and reply.
let fresh = dispatcher.pendingUndispatchedMail(hub, 'alpha', RETRY, LEASE);
if (!fresh.some((f) => path.basename(f) === path.basename(mailB))) {
  fail(1, 'mid-turn mail must stay pending-undispatched (get its own dispatch)');
}
if (fresh.some((f) => path.basename(f) === path.basename(mailA))) {
  fail(2, 'launch-dispatched mail must stay marker-held while the lease runs');
}

// A re-mark of the launch set (idempotent path) must not swallow B either.
dispatcher.markMailDispatched(hub, 'alpha', [mailA], RETRY, LEASE);
fresh = dispatcher.pendingUndispatchedMail(hub, 'alpha', RETRY, LEASE);
if (!fresh.some((f) => path.basename(f) === path.basename(mailB))) {
  fail(3, 're-marking the launch set must not mark mid-turn mail dispatched');
}

// (b) Turn prompt must forbid bulk archiving and demand by-filename archives.
const turnFile = buildAgentTurnPrompt(hub, 'alpha');
const turnText = fs.readFileSync(turnFile, 'utf8');
for (const [needle, why] of [
  ['by its exact filename', 'prompt must demand by-filename archiving'],
  ['Never bulk-archive', 'prompt must forbid bulk archiving'],
  ['arrived while this turn was running', 'prompt must explain the mid-turn race'],
]) {
  if (!turnText.includes(needle)) fail(4, `agent turn prompt: ${why}`);
}
// The upstream hub turn prompt carries the same discipline (static check —
// building a full hub turn prompt needs a conversations/session sandbox).
// 2026-12-30: the hub archive is CP-owned (ensureHubUserReply archives the
// turn's inlined pending mail on reply delivery) — the prompt must say so and
// must not send the model hand-archiving inbox files.
const hubMemorySrc = fs.readFileSync(path.join(root, 'control-plane/lib/hub-memory.js'), 'utf8');
if (!hubMemorySrc.includes('The control plane archives the pending inbox files')) {
  fail(5, 'hub turn prompt builder missing the CP-archive instruction');
}
if (hubMemorySrc.includes('e.g. `mv inbox/')) {
  fail(5, 'hub turn prompt builder still instructs a hand mv archive');
}
if (!hubMemorySrc.includes('by its exact filename')) {
  fail(6, 'hub turn prompt builder missing by-filename guidance');
}

fs.rmSync(hub, { recursive: true, force: true });
if (prevDry === undefined) delete process.env.BIZAGENT_DRY_RUN;
else process.env.BIZAGENT_DRY_RUN = prevDry;
NODE
then
  fail "mid-turn mail survival / archive-guidance checks failed"
fi
