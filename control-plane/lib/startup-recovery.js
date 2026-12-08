'use strict';

/**
 * Startup recovery pass (2026-10-22 crash-resilience task).
 *
 * Runs once at control-plane boot to reconcile state left behind by a crash
 * (short of SIGKILL of the CP itself, which is accepted data loss):
 *   1. Drains stale pending hub turns via the existing safety net.
 *   2. Re-routes any unrouted outbox mail (routeOutboxes).
 *   3. Clears stale locks/pidfiles whose owning processes are gone.
 *   4. Re-queues interrupted dispatches by relaxing dispatch markers whose
 *      inbox mail is still unarchived but whose slug is not running.
 *   5. Emits one `control_plane_recovery` structured-log event summarizing actions.
 *
 * Best-effort throughout: recovery failures must never block CP startup.
 */

const fs = require('fs');
const path = require('path');
const { appDir } = require('./config');
const { cleanTmpFiles, writeJsonAtomic } = require('./atomic-state');
const { logEvent } = require('./log');
const { routeOutboxes } = require('./mail');
const { drainPendingHubTurns } = require('./hub-turn-safety');

const TMP_MAX_AGE_MS = 60 * 60 * 1000;

function pidAlive(pid) {
  if (!pid || !/^[0-9]+$/.test(String(pid))) return false;
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch (_err) {
    return false;
  }
}

/**
 * Remove a lock dir / pidfile when its recorded pid is dead and no live
 * bizagent-agent CLI child exists for the slug. Returns true when cleared.
 */
function clearStaleLock(hub, lockDir, slug, findAgentCliPid) {
  // rmSync(force) succeeds on a missing dir — only count real clears.
  if (!fs.existsSync(lockDir)) return false;
  let pid = '';
  try {
    pid = fs.readFileSync(path.join(lockDir, 'pid'), 'utf8').trim();
  } catch (_err) { /* no pid file */ }
  if (pidAlive(pid)) {
    // Placeholder pid: tryLock writes the control plane's own pid before the
    // turn wrapper takes ownership. If the wrapper never started (spawn
    // failure, kill inside the first milliseconds), that lock can never be
    // reclaimed while the CP lives — the slug's light stuck on and its
    // dispatch queue wedged until a CP restart. Clear it once the lock is old
    // enough that no wrapper is still in its startup window and no live CLI
    // process exists for the slug. Hub locks are skipped: a warm-daemon turn
    // legitimately holds the CP pid for the whole turn.
    if (slug === 'hub' || pid !== String(process.pid)) return false;
    if (findAgentCliPid && findAgentCliPid(hub, slug)) return false;
    let startSecs = 0;
    try {
      startSecs = Number(fs.readFileSync(path.join(lockDir, 'start'), 'utf8').trim()) || 0;
    } catch (_err) { /* no start file */ }
    if (!startSecs || Date.now() / 1000 - startSecs < 120) return false;
  } else if (findAgentCliPid && findAgentCliPid(hub, slug)) {
    return false;
  }
  try {
    fs.rmSync(lockDir, { recursive: true, force: true });
    return true;
  } catch (_err) {
    return false;
  }
}

/**
 * Periodic recovery sweep (2026-11-21 incident review): the boot-time pass
 * only ran once, so a killed wrapper left a phantom running lock until the
 * next restart. The control plane now calls this every ~10 dispatcher ticks.
 * Covers the crash-recovery core: drain stale pending hub turns, clear
 * stale locks/pidfiles whose owners are gone, and re-queue interrupted
 * dispatches. Best-effort throughout.
 */
function runRecoverySweep(config, dispatcher) {
  const hub = config.hub;
  const actions = {
    pending_hub_turns_drained: 0,
    locks_cleared: 0,
    dispatches_requeued: 0,
  };

  // 1. Drain stale pending hub turns (existing mechanism). A genuinely live
  // hub CLI/daemon keeps its turns pending; only orphaned ones finalize.
  try {
    const results = drainPendingHubTurns(hub, () =>
      dispatcher.isAgentActive(hub, 'hub', config.lockLeaseSecs)) || [];
    actions.pending_hub_turns_drained = results.length;
  } catch (_err) { /* best-effort */ }

  // 3. Clear stale locks/pidfiles whose owners are gone.
  try {
    if (clearStaleLock(hub, path.join(appDir(hub), 'hub.lock'), 'hub', dispatcher.findAgentCliPid)) {
      actions.locks_cleared += 1;
    }
    const agentsDir = path.join(hub, 'agents');
    const slugs = fs.existsSync(agentsDir) ? fs.readdirSync(agentsDir) : [];
    for (const slug of slugs) {
      if (slug === 'hub') continue;
      if (clearStaleLock(hub, path.join(agentsDir, slug, '.lock'), slug, dispatcher.findAgentCliPid)) {
        actions.locks_cleared += 1;
      }
    }
    // Stale CP pidfile: remove only if it points at a dead pid.
    const pidFile = path.join(appDir(hub), 'control-plane.pid');
    try {
      const existing = fs.readFileSync(pidFile, 'utf8').trim();
      if (existing && !pidAlive(existing)) {
        fs.unlinkSync(pidFile);
        actions.locks_cleared += 1;
      }
    } catch (_err) { /* absent — fine */ }
  } catch (_err) { /* best-effort */ }

  // 4. Re-queue interrupted dispatches: for each slug not currently running,
  // relax dispatch markers on mail still sitting unarchived in its inbox so
  // the first tick can re-dispatch instead of waiting out the lease.
  try {
    const agentsDir = path.join(hub, 'agents');
    const slugs = ['hub'].concat(fs.existsSync(agentsDir)
      ? fs.readdirSync(agentsDir).filter((s) => s !== 'hub')
      : []);
    for (const slug of slugs) {
      if (dispatcher.isAgentActive(hub, slug, config.lockLeaseSecs)) continue;
      // Operator stop intentionally holds markers — never re-queue those.
      if (dispatcher.wasOperatorStopped(hub, slug)) continue;
      // 2026-12-06 ternary-test relaunch loop: this sweep used to expire
      // markers for ANY unarchived mail, so a turn that ended cleanly without
      // archiving was re-fired on every sweep (22 relaunches in 50 min on one
      // mail; the repeat-loop detector never counted because the mail stayed
      // under its 30-min grace). Only requeue when the last clean turn over
      // this exact pending set made progress or the turn did not end cleanly
      // (crash / kill) — noteCleanTurnExit clears the no-op counter on
      // progress and on fresh/changed mail, so legit partial progress still
      // re-dispatches quickly and crash recovery is unchanged.
      try {
        const rl = dispatcher.readRepeatLoopState(hub, slug);
        if (rl && (rl.held || Number(rl.noop || 0) >= 1)) continue;
      } catch (_err) { /* best-effort */ }
      try {
        const stateFile = path.join(appDir(hub), 'dispatch-state', `${slug}.json`);
        const state = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
        if (!state || !Array.isArray(state.handled) || state.handled.length === 0) continue;
        const inboxDir = slug === 'hub' ? path.join(hub, 'inbox') : path.join(agentsDir, slug, 'inbox');
        const now = Math.floor(Date.now() / 1000);
        const shifted = now - Math.max(0, Number(config.lockLeaseSecs || 1800));
        let changed = false;
        const next = state.handled.map((item) => {
          if (item && fs.existsSync(path.join(inboxDir, item.file))) {
            changed = true;
            return { ...item, dispatchedAt: shifted };
          }
          return item;
        });
        if (changed) {
          writeJsonAtomic(stateFile, { handled: next });
          actions.dispatches_requeued += 1;
        }
      } catch (_err) { /* no markers for this slug */ }
    }
  } catch (_err) { /* best-effort */ }

  return actions;
}

/**
 * Full startup recovery pass. `config` is the runtime config (needs .hub,
 * .lockLeaseSecs); `dispatcher` is the dispatcher module (passed in to avoid
 * a circular require at module load).
 */
function runStartupRecovery(config, dispatcher) {
  const hub = config.hub;
  const actions = {
    pending_hub_turns_drained: 0,
    outbox_routed: 0,
    locks_cleared: 0,
    dispatches_requeued: 0,
    tmp_files_removed: 0,
  };

  // Crash-recovery core (shared with the periodic sweep).
  try {
    const core = runRecoverySweep(config, dispatcher) || {};
    actions.pending_hub_turns_drained = core.pending_hub_turns_drained || 0;
    actions.locks_cleared = core.locks_cleared || 0;
    actions.dispatches_requeued = core.dispatches_requeued || 0;
  } catch (_err) { /* best-effort */ }

  // 2. Re-route any unrouted outbox mail left by a crashed turn.
  try {
    const routed = routeOutboxes(hub) || {};
    actions.outbox_routed = (routed.delivered || 0) + (routed.quarantined || 0);
  } catch (_err) { /* best-effort */ }

  // 5. Clean leftover tmp staging files from crashed atomic writers.
  try {
    actions.tmp_files_removed = cleanTmpFiles(appDir(hub), TMP_MAX_AGE_MS);
  } catch (_err) { /* best-effort */ }

  // 6. Chat-product binding (2026-11-08): mark bindings that point at products
  //    no longer in the registry (never silently prune) and make sure a
  //    configured hub has its pinned General landing chat.
  try {
    const conversations = require('./conversations');
    actions.stale_bindings_marked = conversations.syncStaleBindings(hub);
    if (conversations.registrySlugs(hub).length) {
      const general = conversations.ensureGeneralConversation(hub);
      if (general) actions.general_conversation = general.id;
    }
  } catch (_err) { /* best-effort */ }

  try {
    logEvent(hub, {
      event: 'control_plane_recovery',
      status: 'ok',
      ...actions,
    });
  } catch (_err) { /* never block startup on logging */ }

  return actions;
}

/**
 * Crash handlers for the control-plane process. All state writes go through
 * atomic-state (tmp + fsync + rename), so there is no buffered state to flush
 * — the checkpoint is the structured-log event itself, and the next boot's
 * runStartupRecovery() resumes from disk. SIGKILL is accepted data loss.
 */
function registerCrashHandlers(config) {
  const checkpoint = (reason, detail) => {
    try {
      logEvent(config.hub, {
        event: 'control_plane_crash',
        reason,
        message: String(detail || '').slice(0, 500),
        t: new Date().toISOString(),
      });
    } catch (_err) {
      try { process.stderr.write(`control-plane crash (${reason}): ${detail}\n`); } catch (_) {}
    }
  };
  process.on('uncaughtException', (err) => {
    checkpoint('uncaughtException', (err && (err.stack || err.message)) || String(err));
    process.exit(1);
  });
  process.on('unhandledRejection', (reason) => {
    // Log and keep serving — a rejected promise must not take the hub down.
    checkpoint('unhandledRejection', reason instanceof Error ? (reason.stack || reason.message) : String(reason));
  });
}

module.exports = {
  clearStaleLock,
  pidAlive,
  registerCrashHandlers,
  runRecoverySweep,
  runStartupRecovery,
};