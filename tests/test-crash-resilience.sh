#!/usr/bin/env bash
# test-crash-resilience.sh — atomic state writes (tmp+fsync+rename with .bak),
# tolerant loads (corrupt file falls back to last-good .bak), and the startup
# recovery pass (stale locks/pidfiles cleared, interrupted dispatches re-queued,
# pending hub turns drained, control_plane_recovery event logged).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

TEST_ROOT="$ROOT" node -e '
const fs = require("fs");
const path = require("path");
const os = require("os");
const ROOT = process.env.TEST_ROOT;

const assert = (cond, msg) => { if (!cond) { console.error("FAIL: " + msg); process.exit(1); } };

const atomic = require(path.join(ROOT, "control-plane/lib/atomic-state"));

// --- 1. writeJsonAtomic + tolerant read ------------------------------------
const hub = fs.mkdtempSync(path.join(os.tmpdir(), "crash-test-"));
const file = path.join(hub, "state.json");

atomic.writeJsonAtomic(file, { n: 1 });
assert(JSON.parse(fs.readFileSync(file, "utf8")).n === 1, "writeJsonAtomic writes valid JSON");

atomic.writeJsonAtomic(file, { n: 2 });
assert(JSON.parse(fs.readFileSync(file, "utf8")).n === 2, "second write replaces content");
assert(JSON.parse(fs.readFileSync(file + ".bak", "utf8")).n === 1, ".bak holds previous good copy");

// Corrupt the main file — tolerant read must fall back to the .bak
// (which holds the previous good copy, n:1).
fs.writeFileSync(file, "{\"n\": 2"); // torn write
assert(atomic.readJsonState(file, null).n === 1, "corrupt main falls back to .bak");
assert(JSON.parse(fs.readFileSync(file, "utf8")).n === 1, "main file repaired from .bak");

// Corrupt both — fallback default returned.
fs.writeFileSync(file, "garbage");
fs.writeFileSync(file + ".bak", "also garbage");
assert(atomic.readJsonState(file, { d: true }).d === true, "corrupt main+bak returns fallback");

// --- 2. Pending hub turns survive a torn write ------------------------------
const safety = require(path.join(ROOT, "control-plane/lib/conversations"));
const turnsMod = require(path.join(ROOT, "control-plane/lib/hub-turn-safety"));
const conv = safety.createConversation(hub, "Crash test");
turnsMod.recordPendingHubTurn(hub, {
  conversationId: conv.id,
  startedAt: new Date().toISOString(),
});
// Second write snapshots the first good copy into .bak.
turnsMod.recordPendingHubTurn(hub, {
  conversationId: conv.id,
  startedAt: new Date().toISOString(),
});
const turnsFile = turnsMod.pendingHubTurnsFile(hub);
fs.writeFileSync(turnsFile, "{\"turns\": ["); // torn write
assert(turnsMod.readPendingHubTurns(hub).length === 1, "pending hub turns recovered from .bak");

// --- 3. Dispatcher state survives a torn write ------------------------------
const dispatcher = require(path.join(ROOT, "control-plane/lib/dispatcher"));
const mail = require(path.join(ROOT, "control-plane/lib/mail"));
fs.mkdirSync(path.join(hub, "agents", "tester", "inbox"), { recursive: true });
const mailFile = path.join(hub, "agents", "tester", "inbox", "m1.md");
fs.writeFileSync(mailFile, "---\nfrom: hub\nto: tester\nsubject: hi\n---\n\nbody\n");
dispatcher.markMailDispatched(hub, "tester", [mailFile], 1800, 1800);
// Second write snapshots the first good copy into .bak.
dispatcher.markMailDispatched(hub, "tester", [mailFile], 1800, 1800);
const stateFile = path.join(hub, ".bizagent", "dispatch-state", "tester.json");
fs.writeFileSync(stateFile, "{\"handled\": [{"); // torn write
const handled = atomic.readJsonState(stateFile, null).handled;
assert(handled.length === 1 && handled[0].file === "m1.md", "dispatch state recovered from .bak");

// --- 4. Startup recovery ----------------------------------------------------
fs.rmSync(path.join(hub, "logs"), { recursive: true, force: true });
// Stale product-agent lock (dead pid, no CLI child) + stale CP pidfile.
// (hub.lock is skipped here: findAgentCliPid scans /proc for the 'hub-'
// marker and a live hub on this machine would legitimately block the clear.)
fs.mkdirSync(path.join(hub, "agents", "tester", ".lock"), { recursive: true });
fs.writeFileSync(path.join(hub, "agents", "tester", ".lock", "pid"), "999999999\n");
fs.writeFileSync(path.join(hub, ".bizagent", "control-plane.pid"), "999999999\n");
// Placeholder lock (2026-12-08): tryLock writes the control-plane pid into a
// fresh lock before the turn wrapper takes ownership. If the wrapper never
// started, that lock must still be reclaimed — old enough that no startup
// window is open and no live CLI process exists for the slug — or the slug
// dispatch queue wedges (and its light sticks) until a CP restart.
fs.mkdirSync(path.join(hub, "agents", "tester2", ".lock"), { recursive: true });
fs.writeFileSync(path.join(hub, "agents", "tester2", ".lock", "pid"), `${process.pid}\n`);
fs.writeFileSync(path.join(hub, "agents", "tester2", ".lock", "start"), String(Math.floor(Date.now() / 1000) - 999));
// A pending hub turn with a reserved body, hub not running → must be drained.
turnsMod.prepareReservedReplyBody(hub, conv.id);
fs.writeFileSync(turnsMod.reservedReplyBodyPath(hub, conv.id), "Recovered operator reply.\n");
turnsMod.recordPendingHubTurn(hub, { conversationId: conv.id, startedAt: new Date().toISOString() });
// Unrouted outbox mail from an agent.
fs.mkdirSync(path.join(hub, "agents", "tester", "outbox"), { recursive: true });
fs.writeFileSync(path.join(hub, "agents", "tester", "outbox", "o1.md"),
  "---\nfrom: tester\nto: hub\nsubject: done\n---\n\nDone.\n");

const recovery = require(path.join(ROOT, "control-plane/lib/startup-recovery"));
const config = { hub, lockLeaseSecs: 1800 };
const summary = recovery.runStartupRecovery(config, dispatcher);

assert(!fs.existsSync(path.join(hub, "agents", "tester", ".lock")), "stale agent lock cleared");
assert(!fs.existsSync(path.join(hub, "agents", "tester2", ".lock")), "placeholder-pid lock (wrapper never started) cleared");
assert(!fs.existsSync(path.join(hub, ".bizagent", "control-plane.pid")), "stale CP pidfile cleared");
assert((safety.getConversation(hub, conv.id).messages || []).some(
  (m) => m.role === "hub" && /Recovered operator reply/.test(m.content)),
  "orphaned pending hub turn drained: reserved body promoted");
assert(fs.existsSync(path.join(hub, "user", "inbox")), "recovered reply routed to user inbox");
const shifted = JSON.parse(fs.readFileSync(stateFile, "utf8")).handled
  .find((i) => i.file === "m1.md");
assert(shifted && Math.floor(Date.now() / 1000) - shifted.dispatchedAt >= 1800,
  "interrupted dispatch re-queued (markers relaxed past retry window)");
const logText = fs.readFileSync(path.join(hub, "logs", "structured.log"), "utf8");
assert(logText.includes("control_plane_recovery"), "control_plane_recovery event logged");
assert(summary.locks_cleared >= 1 && summary.dispatches_requeued >= 1, "recovery summary counts actions");

// Operator stop stamp must prevent requeue.
fs.mkdirSync(path.join(hub, ".bizagent", "operator-stop"), { recursive: true });
dispatcher.markMailDispatched(hub, "tester", [mailFile], 1800, 1800);
dispatcher.markOperatorStop(hub, "tester");
recovery.runStartupRecovery(config, dispatcher);
const kept = JSON.parse(fs.readFileSync(stateFile, "utf8")).handled
  .find((i) => i.file === "m1.md");
assert(Math.floor(Date.now() / 1000) - kept.dispatchedAt < 1800,
  "operator-stop markers are not re-queued");

// --- 4b. Recovery sweep must not re-fire a completed clean turn -------------
// 2026-12-06 ternary-test incident: the sweep expired markers for ANY
// unarchived mail every ~10 ticks, so a turn that ended cleanly without
// archiving re-fired forever (22 relaunches in 50 min). After a clean no-op
// exit (noop >= 1 in repeat-loop state) the sweep must leave the markers —
// the mail then waits out the normal lease and the repeat-loop detector owns
// it. A crashed turn (no clean exit → no noop) must still requeue.
const loopSlug = "looper";
fs.mkdirSync(path.join(hub, "agents", loopSlug, "inbox"), { recursive: true });
const loopMail = path.join(hub, "agents", loopSlug, "inbox", "loop.md");
fs.writeFileSync(loopMail, "---\nfrom: hub\nto: looper\nsubject: loop me\n---\nbody\n");
dispatcher.markMailDispatched(hub, loopSlug, [loopMail], 1800, 1800);
// Simulate the clean no-op turn exit (same pending set, nothing archived).
dispatcher.noteCleanTurnExit(hub, loopSlug);
recovery.runRecoverySweep(config, dispatcher);
const heldMarker = JSON.parse(fs.readFileSync(path.join(hub, ".bizagent", "dispatch-state", loopSlug + ".json"), "utf8"))
  .handled.find((i) => i.file === "loop.md");
assert(Math.floor(Date.now() / 1000) - heldMarker.dispatchedAt < 1800,
  "sweep does not re-queue a completed clean turn over unchanged mail");
// Crash case: no clean exit → no noop state → sweep requeues again.
fs.rmSync(path.join(hub, ".bizagent", "repeat-loop", loopSlug + ".json"), { force: true });
recovery.runRecoverySweep(config, dispatcher);
const requeuedMarker = JSON.parse(fs.readFileSync(path.join(hub, ".bizagent", "dispatch-state", loopSlug + ".json"), "utf8"))
  .handled.find((i) => i.file === "loop.md");
assert(Math.floor(Date.now() / 1000) - requeuedMarker.dispatchedAt >= 1800,
  "sweep still re-queues an interrupted (crashed) dispatch");
// Progress case: agent archived one of two mails → sweep requeues the rest.
fs.rmSync(path.join(hub, ".bizagent", "dispatch-state", loopSlug + ".json"), { force: true });
const loopMail2 = path.join(hub, "agents", loopSlug, "inbox", "loop2.md");
fs.writeFileSync(loopMail2, "---\nfrom: hub\nto: looper\nsubject: loop two\n---\nbody\n");
dispatcher.markMailDispatched(hub, loopSlug, [loopMail, loopMail2], 1800, 1800);
dispatcher.noteCleanTurnExit(hub, loopSlug); // no-op over both → noop=1
fs.mkdirSync(path.join(hub, "agents", loopSlug, "inbox", "archive"), { recursive: true });
fs.renameSync(loopMail2, path.join(hub, "agents", loopSlug, "inbox", "archive", "loop2.md")); // progress
dispatcher.noteCleanTurnExit(hub, loopSlug); // progress clears the counter
recovery.runRecoverySweep(config, dispatcher);
const progressMarker = JSON.parse(fs.readFileSync(path.join(hub, ".bizagent", "dispatch-state", loopSlug + ".json"), "utf8"))
  .handled.find((i) => i.file === "loop.md");
assert(Math.floor(Date.now() / 1000) - progressMarker.dispatchedAt >= 1800,
  "sweep re-queues remaining mail after partial progress");
fs.rmSync(path.join(hub, "agents", loopSlug), { recursive: true, force: true });
fs.rmSync(path.join(hub, ".bizagent", "repeat-loop", loopSlug + ".json"), { force: true });
fs.rmSync(path.join(hub, ".bizagent", "dispatch-state", loopSlug + ".json"), { force: true });

// --- 4c. Failed-turn relaunch cap -------------------------------------------
// 2026-12-06 ternary-test: a turn that FAILED (non-zero exit, retryable kind)
// re-dispatched the same mail after the 60 s failure backoff forever — the
// clean-exit repeat-loop detector never sees non-zero exits. Three consecutive
// failed turns over the same unchanged pending mail must trip the same hold.
const failSlug = "failer";
fs.mkdirSync(path.join(hub, "agents", failSlug, "inbox"), { recursive: true });
const failMail = path.join(hub, "agents", failSlug, "inbox", "fail.md");
fs.writeFileSync(failMail, "---\nfrom: hub\nto: failer\nsubject: fail me\n---\nbody\n");
const failStatePath = path.join(hub, ".bizagent", "repeat-loop", failSlug + ".json");
const bumpFail = () => {
  const s = JSON.parse(fs.readFileSync(failStatePath, "utf8"));
  s.lastFailTs = Date.now() - 60000; // defeat the dual-notify dedup window
  fs.writeFileSync(failStatePath, JSON.stringify(s));
};
dispatcher.markMailDispatched(hub, failSlug, [failMail], 1800, 1800);
let fst = dispatcher.noteFailedTurnExit(hub, failSlug);
assert(fst && !fst.held && fst.fails === 1, "first failed turn counts 1, no hold");
bumpFail();
fst = dispatcher.noteFailedTurnExit(hub, failSlug);
assert(fst && !fst.held && fst.fails === 2, "second failed turn counts 2, no hold");
bumpFail();
fst = dispatcher.noteFailedTurnExit(hub, failSlug);
assert(fst && fst.held, "third failed turn trips the repeat-loop hold");
// Duplicate notification of the same turn (in-CP exit + wrapper log notify)
// must not double-count.
fs.rmSync(failStatePath, { force: true });
dispatcher.markMailDispatched(hub, failSlug, [failMail], 1800, 1800);
fst = dispatcher.noteFailedTurnExit(hub, failSlug);
assert(fst && fst.fails === 1 && !fst.held, "fresh failure counts 1");
fst = dispatcher.noteFailedTurnExit(hub, failSlug); // duplicate within dedup window
assert(fst === null, "duplicate failed-turn notification inside the dedup window is ignored");
// Changed mail resets the counter (new situation, not a repeat).
fs.writeFileSync(failMail, "---\nfrom: hub\nto: failer\nsubject: fail me v2\n---\nbody\n");
fst = dispatcher.noteFailedTurnExit(hub, failSlug);
assert(fst === null, "changed pending mail clears the failure counter");
// defer-wake mail is deliberate re-fire fuel — never counted.
fs.rmSync(failStatePath, { force: true });
const deferMail = path.join(hub, "agents", failSlug, "inbox", "wake.md");
fs.writeFileSync(deferMail, "---\nfrom: failer\nto: failer\nkind: defer-wake\nsubject: wake\n---\nbody\n");
dispatcher.markMailDispatched(hub, failSlug, [deferMail], 1800, 1800);
fst = dispatcher.noteFailedTurnExit(hub, failSlug);
assert(fst === null, "defer-wake mail is exempt from the failure counter");
fs.rmSync(path.join(hub, "agents", failSlug), { recursive: true, force: true });
fs.rmSync(failStatePath, { force: true });
fs.rmSync(path.join(hub, ".bizagent", "dispatch-state", failSlug + ".json"), { force: true });

// --- 5. Crash handlers: uncaughtException checkpoints then exits 1 ----------
const { execFileSync } = require("child_process");
const crashHub = fs.mkdtempSync(path.join(os.tmpdir(), "crash-handler-"));
let exitCode = 0;
try {
  execFileSync("node", ["-e",
    "const m=require(process.env.TEST_ROOT+\"/control-plane/lib/startup-recovery\");" +
    "m.registerCrashHandlers({hub: process.env.TEST_HUB});" +
    "setTimeout(()=>{ throw new Error(\"boom\"); }, 50);",
  ], { env: { ...process.env, TEST_ROOT: ROOT, TEST_HUB: crashHub }, stdio: "ignore" });
} catch (e) {
  exitCode = e.status;
}
assert(exitCode === 1, "uncaughtException exits with code 1");
const crashLog = fs.readFileSync(path.join(crashHub, "logs", "structured.log"), "utf8");
assert(crashLog.includes("control_plane_crash") && crashLog.includes("uncaughtException"),
  "crash checkpointed to structured log before exit");

// --- 6. Messaging tool contract: Option A archive survives crashes ----------
// docs/2026-12-11-messaging-tool-contract.md — inbox_read is non-destructive;
// the runtime archives ids it returned only on a clean turn exit. A kill
// mid-turn (no archive call) leaves the mail pending (at-least-once).
const mtHub = fs.mkdtempSync(path.join(os.tmpdir(), "crash-mailtools-"));
fs.mkdirSync(path.join(mtHub, "agents", "alpha", "inbox", "archive"), { recursive: true });
fs.writeFileSync(path.join(mtHub, "registry.json"), JSON.stringify({
  settings: { mail_v2: true, mail_filename_stamp: true, mail_tools: true },
  products: [{ slug: "alpha", name: "Alpha", projects: [] }],
}));
const mt = require(path.join(ROOT, "agent-runtime/src/mail-tools"));
const mailFormat = require(path.join(ROOT, "control-plane/lib/mail-format"));
mt.resetTurnState();
const crashInbox = path.join(mtHub, "agents", "alpha", "inbox");
const crashMail = mailFormat.writeMailFile(crashInbox, {
  timestampMs: Date.parse("2026-12-12T09:00:00Z"),
  from: "hub", to: "alpha", stamp: true, subject: "Crash test task", body: "pending until handled",
}).basename;
const read1 = mt.inboxRead({ hubRoot: mtHub, agentSlug: "alpha" });
assert(read1.count === 1 && read1.messages[0].id === crashMail.replace(/\.md$/, ""), "inbox_read returns the pending mail");
assert(fs.existsSync(path.join(crashInbox, crashMail)), "kill mid-turn (no clean exit): mail still pending");
assert(mt.archiveHandledInboxMail({ hubRoot: mtHub, agentSlug: "alpha" }) === 1, "clean exit archives the handled mail");
assert(!fs.existsSync(path.join(crashInbox, crashMail)) &&
  fs.existsSync(path.join(crashInbox, "archive", crashMail)), "archived mail moved to inbox/archive");
mt.resetTurnState();
fs.rmSync(mtHub, { recursive: true, force: true });

console.log("crash-resilience: all assertions passed");
'