#!/usr/bin/env bash
# test-watchdog-recovery.sh — 2026-11-28 hub freeze review:
# scoped EADDRINUSE auto-recovery (yield / verified-stale takeover / foreign),
# bind-before-mutate boot ordering, freeze-detection health checks, provider
# backoff visibility, and the hub-daemon auto-restart escalation.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
export ROOT
fail() { echo "  FAIL: $1"; exit 1; }

# --- Static wiring -----------------------------------------------------------

grep -q "function resolvePortConflict" "$ROOT/control-plane/server.js" \
  || fail "server missing resolvePortConflict"
grep -q "function portConflictDecision" "$ROOT/control-plane/server.js" \
  || fail "server missing portConflictDecision"
grep -q "control_plane_port_takeover" "$ROOT/control-plane/server.js" \
  || fail "server does not log the takeover remediation"
grep -q "control_plane_start_yielded" "$ROOT/control-plane/server.js" \
  || fail "server does not log the yield remediation"
grep -q "BIZAGENT_CP_TAKEOVER_STALE_SECS" "$ROOT/control-plane/server.js" \
  || fail "takeover stale threshold not configurable"
# Boot ordering: recovery/pidfile/tick must run from the listen callback, not
# before listen. The listen callback must call bootAfterListen.
grep -q "const bootAfterListen" "$ROOT/control-plane/server.js" \
  || fail "server missing bootAfterListen gate"
grep -q "bootAfterListen();" "$ROOT/control-plane/server.js" \
  || fail "listen callback does not boot the tick loop"
node - "$ROOT/control-plane/server.js" <<'EOF' || fail "boot ordering: runStartupRecovery must run inside bootAfterListen (after listen)"
const fs = require('fs');
const src = fs.readFileSync(process.argv[2], 'utf8');
const bootIdx = src.indexOf('const bootAfterListen');
const listenIdx = src.indexOf('beginListen();');
const bootBody = src.slice(bootIdx, listenIdx);
if (!bootBody.includes('runStartupRecovery(config')) process.exit(1);
// There must be no runStartupRecovery call before the bootAfterListen definition.
if (src.slice(0, bootIdx).includes('runStartupRecovery(config')) process.exit(1);
EOF
# Health detection checks
for check in start_retry_storm hub_dispatch_gated provider_backoff hub_daemon_socket health_writer_stale; do
  grep -q "'$check'" "$ROOT/control-plane/lib/health.js" \
    || fail "health.js missing check $check"
done
grep -q "function startRetryCount" "$ROOT/control-plane/lib/health.js" \
  || fail "health.js missing startRetryCount sampler"
grep -q "function providerQueueBackoffs" "$ROOT/control-plane/lib/health.js" \
  || fail "health.js missing providerQueueBackoffs sampler"
grep -q "function hubDaemonSocket" "$ROOT/control-plane/lib/health.js" \
  || fail "health.js missing hubDaemonSocket sampler"
grep -q "function healthWriterAgeMs" "$ROOT/control-plane/lib/health.js" \
  || fail "health.js missing healthWriterAgeMs sampler"
# Dispatcher visibility + daemon escalation
grep -q "dispatch_skipped_provider_backoff" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing throttled backoff-skip event"
grep -q "function listProviderQueueBackoffs" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing listProviderQueueBackoffs"
grep -q "function ensureHubDaemon" "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher missing ensureHubDaemon"
grep -q "ensureHubDaemon(config)" "$ROOT/control-plane/server.js" \
  || fail "server tick does not run the hub-daemon escalation"
grep -q "provider_queue_backoffs" "$ROOT/control-plane/server.js" \
  || fail "health payload missing provider_queue_backoffs"
grep -q "provider_queue_backoffs" "$ROOT/control-plane/public/app.js" \
  || fail "banner missing provider_queue_backoffs rendering"
# Explicit provider HTTP timeout in the agent runtime direct path
grep -q "BIZAGENT_AGENT_HTTP_TIMEOUT_MS" "$ROOT/agent-runtime/src/client.js" \
  || fail "agent runtime missing explicit provider HTTP timeout"
# Docs exist
grep -q "Root cause" "$ROOT/docs/HUB-FREEZE-2026-11-28.md" \
  || fail "incident doc missing root-cause section"

# --- Functional: port-conflict decision matrix --------------------------------

node - <<'EOF' || fail "portConflictDecision matrix failed"
const assert = require('assert');
const { portConflictDecision } = require(process.env.ROOT + '/control-plane/server.js');
const staleMs = 180000;
// Foreign process → never touch.
assert.strictEqual(portConflictDecision({ isBizagentCp: false, hubMatch: false, heartbeatAgeMs: 999999999, staleMs }), 'foreign');
// Another hub's control plane → never touch.
assert.strictEqual(portConflictDecision({ isBizagentCp: true, hubMatch: false, heartbeatAgeMs: 999999999, staleMs }), 'foreign_hub');
// Our hub, fresh heartbeat → yield (healthy CP owns the port).
assert.strictEqual(portConflictDecision({ isBizagentCp: true, hubMatch: true, heartbeatAgeMs: 5000, staleMs }), 'yield');
// Our hub, stale heartbeat → takeover.
assert.strictEqual(portConflictDecision({ isBizagentCp: true, hubMatch: true, heartbeatAgeMs: staleMs + 1, staleMs }), 'takeover');
// No heartbeat evidence → never kill (conservative).
assert.strictEqual(portConflictDecision({ isBizagentCp: true, hubMatch: true, heartbeatAgeMs: null, staleMs }), 'yield');
// Young holder with an inherited stale heartbeat (dead predecessor's file) →
// yield: a just-started process cannot be proven stale.
assert.strictEqual(portConflictDecision({ isBizagentCp: true, hubMatch: true, heartbeatAgeMs: staleMs + 1, holderAgeMs: 2000, staleMs }), 'yield');
// Old holder + stale heartbeat → takeover still fires.
assert.strictEqual(portConflictDecision({ isBizagentCp: true, hubMatch: true, heartbeatAgeMs: staleMs + 1, holderAgeMs: staleMs + 1, staleMs }), 'takeover');
// Unknown holder age (non-Linux) → falls back to heartbeat evidence only.
assert.strictEqual(portConflictDecision({ isBizagentCp: true, hubMatch: true, heartbeatAgeMs: staleMs + 1, holderAgeMs: null, staleMs }), 'takeover');
console.log('portConflictDecision matrix OK');
EOF

# --- Functional: port-holder identity classification --------------------------

node - <<'EOF' || fail "portHolderIdentity classification failed"
const assert = require('assert');
const { portHolderIdentity } = require(process.env.ROOT + '/control-plane/server.js');
const hub = '/tmp/fake-hub';
// A bizagent CP for this hub (via --hub).
const ours = portHolderIdentity(101, hub, {
  readArgs: () => ['node', '/x/scripts/bizagent-control-plane.js', 'serve', '--hub', hub],
  readEnv: () => '',
  heartbeatAgeMs: () => 42000,
});
assert.strictEqual(ours.isBizagentCp, true);
assert.strictEqual(ours.hubMatch, true);
assert.strictEqual(ours.heartbeatAgeMs, 42000);
// A bizagent CP for another hub.
const other = portHolderIdentity(102, hub, {
  readArgs: () => ['node', '/x/scripts/bizagent-control-plane.js', 'serve', '--hub', '/other/hub'],
  readEnv: () => '',
  heartbeatAgeMs: () => 42000,
});
assert.strictEqual(other.hubMatch, false);
assert.strictEqual(other.heartbeatAgeMs, null); // no heartbeat read for foreign hubs
// Hub via env fallback.
const envHub = portHolderIdentity(103, hub, {
  readArgs: () => ['node', '/x/scripts/bizagent-control-plane.js', 'serve'],
  readEnv: (_pid, name) => (name === 'BIZAGENT_HUB' ? hub : ''),
  heartbeatAgeMs: () => 1000,
});
assert.strictEqual(envHub.hubMatch, true);
// Holder process age is surfaced for same-hub holders (injected sampler).
const aged = portHolderIdentity(105, hub, {
  readArgs: () => ['node', '/x/scripts/bizagent-control-plane.js', 'serve', '--hub', hub],
  readEnv: () => '',
  heartbeatAgeMs: () => 1000,
  holderAgeMs: () => 12345,
});
assert.strictEqual(aged.holderAgeMs, 12345);
// Not a control plane at all.
const foreign = portHolderIdentity(104, hub, {
  readArgs: () => ['nginx', '-g', 'daemon off;'],
  readEnv: () => '',
  heartbeatAgeMs: () => 0,
});
assert.strictEqual(foreign.isBizagentCp, false);
console.log('portHolderIdentity OK');
EOF

# --- Functional: resolvePortConflict end-to-end with injected io ---------------

node - <<'EOF' || fail "resolvePortConflict behavior failed"
const assert = require('assert');
const { resolvePortConflict } = require(process.env.ROOT + '/control-plane/server.js');
let killed = [];
const baseIo = {
  findPortHolderPid: () => 4242,
  portHolderIdentity: () => ({ isBizagentCp: true, hubMatch: true, heartbeatAgeMs: 10 * 60 * 1000 }),
  portConflictDecision: require(process.env.ROOT + '/control-plane/server.js').portConflictDecision,
  killStaleHolder: (pid) => { killed.push(pid); },
  staleMs: 180000,
};
const config = { hub: '/tmp/fake-hub', port: 8787 };
// Stale same-hub holder → takeover + kill + structured log (logEvent writes to
// the fake hub's logs dir; /tmp is writable).
const r1 = resolvePortConflict(config, baseIo);
assert.strictEqual(r1.action, 'takeover');
assert.deepStrictEqual(killed, [4242]);
// Fresh same-hub holder → yield, no kill.
killed = [];
const r2 = resolvePortConflict(config, { ...baseIo, portHolderIdentity: () => ({ isBizagentCp: true, hubMatch: true, heartbeatAgeMs: 2000 }) });
assert.strictEqual(r2.action, 'yield');
assert.deepStrictEqual(killed, []);
// Foreign holder → foreign, no kill.
const r3 = resolvePortConflict(config, { ...baseIo, portHolderIdentity: () => ({ isBizagentCp: false, hubMatch: false, heartbeatAgeMs: null }) });
assert.strictEqual(r3.action, 'foreign');
assert.deepStrictEqual(killed, []);
// No holder found → foreign (nothing to do).
const r4 = resolvePortConflict(config, { ...baseIo, findPortHolderPid: () => 0 });
assert.strictEqual(r4.action, 'foreign');
// Young holder process with an inherited stale heartbeat → yield, no kill
// (the takeover decision requires the holder itself to be old).
killed = [];
const r5 = resolvePortConflict(config, {
  ...baseIo,
  portHolderIdentity: () => ({ isBizagentCp: true, hubMatch: true, heartbeatAgeMs: 10 * 60 * 1000, holderAgeMs: 2000 }),
});
assert.strictEqual(r5.action, 'yield');
assert.deepStrictEqual(killed, []);
console.log('resolvePortConflict OK');
EOF

# --- Functional: procStartAgeMs reads the live process ------------------------

node - <<'EOF' || fail "procStartAgeMs failed"
const assert = require('assert');
const { procStartAgeMs } = require(process.env.ROOT + '/control-plane/server.js');
const age = procStartAgeMs(process.pid);
assert.ok(age != null && age >= 0 && age < 60 * 1000, `self age implausible: ${age}`);
assert.strictEqual(procStartAgeMs(999999), null); // no such process → no evidence
console.log('procStartAgeMs OK');
EOF

# --- Functional: freeze-detection health checks --------------------------------

node - <<'EOF' || fail "freeze-detection health checks failed"
const assert = require('assert');
const health = require(process.env.ROOT + '/control-plane/lib/health.js');
// Storm + gated hub + dead daemon socket + stale writer → critical with all four named.
let r = health.evaluateChecks({
  startRetryCount10m: 150,
  hubDispatchGated: { provider: 'venice', backoffRemaining: 842, held: false, consecutive: 4 },
  providerQueueBackoffs: [{ provider: 'venice', held: false, backoffRemaining: 842, consecutive: 4 }],
  hubDaemonSocket: { pidAlive: true, socketPresent: false },
  healthWriterAgeMs: 15 * 60 * 1000,
});
const names = r.checks.map((c) => c.name);
for (const n of ['start_retry_storm', 'hub_dispatch_gated', 'hub_daemon_socket', 'health_writer_stale']) {
  assert.ok(names.includes(n), `missing check ${n}`);
}
assert.strictEqual(r.level, 'critical');
// Healthy samples → ok, no new checks.
r = health.evaluateChecks({
  startRetryCount10m: 0,
  providerQueueBackoffs: [],
  hubDaemonSocket: { pidAlive: true, socketPresent: true },
  healthWriterAgeMs: 30000,
});
assert.strictEqual(r.level, 'ok');
assert.ok(!r.checks.some((c) => c.name.startsWith('start_retry') || c.name.startsWith('hub_dis') || c.name.startsWith('hub_dae') || c.name.startsWith('health_wr')));
// Below-threshold storm count stays quiet.
r = health.evaluateChecks({ startRetryCount10m: 3 });
assert.strictEqual(r.level, 'ok');
// Held hub provider reports HELD in the detail.
r = health.evaluateChecks({ hubDispatchGated: { provider: 'venice', backoffRemaining: 0, held: true, consecutive: 6 } });
const gated = r.checks.find((c) => c.name === 'hub_dispatch_gated');
assert.ok(gated && /HELD/.test(gated.detail));
// Deep agent-provider backoff (not the hub's) surfaces as provider_backoff.
r = health.evaluateChecks({
  hubDispatchGated: null,
  providerQueueBackoffs: [{ provider: 'strata', held: false, backoffRemaining: 12 * 60, consecutive: 3 }],
});
assert.ok(r.checks.some((c) => c.name === 'provider_backoff' && /strata/.test(c.detail)));
console.log('freeze-detection checks OK');
EOF

# --- Functional: providerQueueBackoffs sampler ---------------------------------

TMPHUB="$(mktemp -d)"
mkdir -p "$TMPHUB/.bizagent/provider-queue" "$TMPHUB/logs"
NOW=$(( $(date +%s) ))
cat > "$TMPHUB/.bizagent/provider-queue/venice.json" <<EOF
{"provider":"venice","held":false,"backoffUntil":$((NOW + 600)),"consecutive":4,"heldAt":0}
EOF
cat > "$TMPHUB/.bizagent/provider-queue/strata.json" <<EOF
{"provider":"strata","held":true,"backoffUntil":0,"consecutive":6,"heldAt":$NOW}
EOF
echo '{}' > "$TMPHUB/.bizagent/provider-queue/garbage.json"
node - "$TMPHUB" <<'EOF' || fail "providerQueueBackoffs sampler failed"
const assert = require('assert');
const health = require(process.env.ROOT + '/control-plane/lib/health.js');
const hub = process.argv[2];
const list = health.providerQueueBackoffs(hub);
const venice = list.find((b) => b.provider === 'venice');
const strata = list.find((b) => b.provider === 'strata');
assert.ok(venice && venice.backoffRemaining > 500 && venice.backoffRemaining <= 600 && !venice.held);
assert.ok(strata && strata.held === true);
assert.strictEqual(list.length, 2); // garbage.json ignored
// Hub-gated derivation via sample() would need a registry; evaluate directly.
const r = health.evaluateChecks({ hubDispatchGated: { provider: 'venice', backoffRemaining: venice.backoffRemaining, held: false, consecutive: 4 } });
assert.ok(r.checks.some((c) => c.name === 'hub_dispatch_gated'));
console.log('providerQueueBackoffs sampler OK');
EOF

# --- Functional: startRetryCount sampler ---------------------------------------

printf '%s\n' \
  '{"ts":"'"$(date -u +%Y-%m-%dT%H:%M:%S)"'Z","event":"control_plane_start_retry","status":"retry"}' \
  '{"ts":"2020-01-01T00:00:00.000Z","event":"control_plane_start_retry","status":"retry"}' \
  '{"ts":"'"$(date -u +%Y-%m-%dT%H:%M:%S)"'Z","event":"control_plane_tick"}' \
  > "$TMPHUB/logs/structured.log"
node - "$TMPHUB" <<'EOF' || fail "startRetryCount sampler failed"
const assert = require('assert');
const health = require(process.env.ROOT + '/control-plane/lib/health.js');
const n = health.startRetryCount(process.argv[2]);
assert.strictEqual(n, 1); // only the in-window retry counts
assert.strictEqual(health.startRetryCount('/nonexistent-hub-xyz'), null);
console.log('startRetryCount sampler OK');
EOF

# --- Functional: hub-daemon socket sampler + ensureHubDaemon escalation ---------

rm -f "$TMPHUB/.bizagent/hub-daemon.pid" "$TMPHUB/.bizagent/hub.sock"
node - "$TMPHUB" <<'EOF' || fail "hubDaemonSocket sampler failed"
const assert = require('assert');
const health = require(process.env.ROOT + '/control-plane/lib/health.js');
assert.strictEqual(health.hubDaemonSocket(process.argv[2]), null); // no pidfile
console.log('hubDaemonSocket sampler OK');
EOF

mkdir -p "$TMPHUB/scripts"
cat > "$TMPHUB/scripts/hub-daemon.sh" <<'EOF'
#!/usr/bin/env bash
echo "started" >> "$HUB_MARKER"
EOF
chmod +x "$TMPHUB/scripts/hub-daemon.sh"
node - "$TMPHUB" <<'EOF' || fail "ensureHubDaemon escalation failed"
const assert = require('assert');
const dispatcher = require(process.env.ROOT + '/control-plane/lib/dispatcher.js');
const hub = process.argv[2];
const config = { hub, registry: { settings: { tuning: { hub: {} } } } };
// No daemon running → escalation starts one (stub script) and logs the event.
const r1 = dispatcher.ensureHubDaemon(config);
assert.strictEqual(r1.restarted, true);
// Cooldown prevents an immediate second spawn.
const r2 = dispatcher.ensureHubDaemon(config);
assert.strictEqual(r2.restarted, false);
assert.strictEqual(r2.reason, 'cooldown');
// Warm daemon disabled → never escalates.
const r3 = dispatcher.ensureHubDaemon({ hub, registry: { settings: { tuning: { hub: { prefer_warm_daemon: false } } } } });
assert.strictEqual(r3.restarted, false);
assert.strictEqual(r3.reason, 'warm_daemon_disabled');
console.log('ensureHubDaemon OK');
EOF
HUB_MARKER="$TMPHUB/.bizagent/hub-daemon-ensure-marker"
rm -f "$TMPHUB/.bizagent/hub-daemon-ensure.json"
HUB_MARKER="$HUB_MARKER" node - "$TMPHUB" <<'EOF' || fail "ensureHubDaemon stub script did not run"
const dispatcher = require(process.env.ROOT + '/control-plane/lib/dispatcher.js');
dispatcher.ensureHubDaemon({ hub: process.argv[2], registry: { settings: { tuning: { hub: {} } } } });
setTimeout(() => {
  const fs = require('fs');
  if (!fs.existsSync(process.env.HUB_MARKER)) process.exit(1);
}, 500);
EOF
grep -q "hub_daemon_auto_restart" "$TMPHUB/logs/structured.log" \
  || fail "ensureHubDaemon did not log hub_daemon_auto_restart"

# --- Functional: throttled backoff-skip event ----------------------------------

node - "$TMPHUB" <<'EOF' || fail "noteProviderBackoffSkip throttle failed"
const assert = require('assert');
const dispatcher = require(process.env.ROOT + '/control-plane/lib/dispatcher.js');
const hub = process.argv[2];
const gate = { held: false, backoffRemaining: 842, consecutive: 4 };
dispatcher.noteProviderBackoffSkip(hub, 'venice', gate, 'hub');
dispatcher.noteProviderBackoffSkip(hub, 'venice', gate, 'hub'); // throttled — no second line
const fs = require('fs');
const lines = fs.readFileSync(hub + '/logs/structured.log', 'utf8').split('\n')
  .filter((l) => l.includes('dispatch_skipped_provider_backoff'));
assert.strictEqual(lines.length, 1);
// Held gates never log (the hold path has its own surfacing).
dispatcher.noteProviderBackoffSkip(hub, 'strata', { held: true, backoffRemaining: 0, consecutive: 6 }, 'marketing');
assert.strictEqual(fs.readFileSync(hub + '/logs/structured.log', 'utf8').split('\n')
  .filter((l) => l.includes('dispatch_skipped_provider_backoff')).length, 1);
console.log('noteProviderBackoffSkip OK');
EOF

# --- Functional: listProviderQueueBackoffs --------------------------------------

node - "$TMPHUB" <<'EOF' || fail "listProviderQueueBackoffs failed"
const assert = require('assert');
const dispatcher = require(process.env.ROOT + '/control-plane/lib/dispatcher.js');
const list = dispatcher.listProviderQueueBackoffs(process.argv[2], { settings: { dispatch: {} } });
const venice = list.find((b) => b.provider === 'venice');
const strata = list.find((b) => b.provider === 'strata');
assert.ok(venice && venice.backoff_remaining_secs > 0 && venice.held === false);
assert.ok(strata && strata.held === true);
console.log('listProviderQueueBackoffs OK');
EOF

rm -rf "$TMPHUB"

echo "test-watchdog-recovery: PASS"
