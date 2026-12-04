/**
 * GC / event-loop pause observability for the control plane.
 *
 * Added 2026-12-04 for the log-viewer stall investigation: the operator
 * reported multi-second stalls in the logs page during long scroll sessions
 * (scrolling a line every ~0.5 s, periodically frozen for several seconds,
 * then resuming). Hypothesis: Node GC pauses. This module records the
 * evidence instead of guessing. Lightweight and always-on:
 *
 *   - `gc_pause` — every GC pause >= BIZAGENT_GC_WARN_MS (default 50 ms;
 *     BIZAGENT_GC_DEBUG=1 logs every pause, including minor scavenge) with
 *     the GC kind (minor / major / incremental / weakcb) and duration.
 *   - `event_loop_stall` — a 1 s heartbeat timer fired late by
 *     >= BIZAGENT_LOOP_STALL_WARN_MS (default 1000 ms). Cause-agnostic:
 *     catches GC, synchronous fs work, CPU spikes — anything that blocks
 *     the loop. When a recorded gc_pause overlaps the stall window the
 *     event carries gc_overlap_ms + gc_kind and an `attributed` verdict
 *     ("gc" when GC explains at least half the stall, else "other").
 *   - `logs_stream_tick_slow` — a /api/logs/stream poll tick took >=
 *     BIZAGENT_LOGS_TICK_SLOW_MS (default 200 ms; the tail loop does
 *     synchronous fs reads). Logged by lib/thinking-logs.js, not here.
 *
 * All events go through logEvent (structured.log + control-plane.log) so
 * episodes can be correlated with operator-reported stall timestamps.
 * Monitoring only — this module never tunes, forces, or changes GC.
 */
const { PerformanceObserver, performance, constants } = require("perf_hooks");

const GC_KIND_NAMES = {};
if (constants) {
  GC_KIND_NAMES[constants.NODE_PERFORMANCE_GC_MINOR] = "minor";
  GC_KIND_NAMES[constants.NODE_PERFORMANCE_GC_MAJOR] = "major";
  GC_KIND_NAMES[constants.NODE_PERFORMANCE_GC_INCREMENTAL] = "incremental";
  GC_KIND_NAMES[constants.NODE_PERFORMANCE_GC_WEAKCB] = "weakcb";
}

function num(v, dflt) {
  const n = Number(v);
  return Number.isFinite(n) && n > 0 ? n : dflt;
}

/**
 * Start GC + event-loop stall monitoring.
 * @param {string} hub hub root (logEvent target)
 * @param {function} logEvent structured-log writer (lib/log.js)
 * @returns {function} stop() — clears the heartbeat and disconnects the observer
 */
function startGcWatch(hub, logEvent) {
  const debug = process.env.BIZAGENT_GC_DEBUG === "1";
  const gcWarnMs = num(process.env.BIZAGENT_GC_WARN_MS, 50);
  const stallWarnMs = num(process.env.BIZAGENT_LOOP_STALL_WARN_MS, 1000);
  const heartbeatMs = 1000;

  // Recent GC pauses (wall-clock ms) kept for stall attribution.
  const gcPauses = [];

  const observer = new PerformanceObserver((list) => {
    for (const entry of list.getEntries()) {
      const kind = GC_KIND_NAMES[entry.kind] || `kind${entry.kind}`;
      const durationMs = Math.round(entry.duration * 100) / 100;
      const wallStart = performance.timeOrigin + entry.startTime;
      gcPauses.push({ start: wallStart, end: wallStart + entry.duration, kind });
      if (gcPauses.length > 64) gcPauses.shift();
      if (!debug && durationMs < gcWarnMs) continue;
      try {
        logEvent(hub, {
          event: "gc_pause",
          status: "ok",
          gc_kind: kind,
          duration_ms: durationMs,
        });
      } catch (_err) { /* logging must never break the process */ }
    }
  });
  try {
    // buffered: true also delivers GC entries from before this call.
    observer.observe({ entryTypes: ["gc"], buffered: true });
  } catch (_err) {
    // A runtime without GC entries (should not happen on Node >= 8.5):
    // stall monitoring below still works.
  }

  let last = Date.now();
  const heartbeat = setInterval(() => {
    const now = Date.now();
    const lateMs = now - (last + heartbeatMs);
    last = now;
    if (lateMs < stallWarnMs) return;
    const stallMs = Math.round(heartbeatMs + lateMs);
    const stallStart = now - stallMs;
    let gcOverlapMs = 0;
    let gcKind = null;
    for (const g of gcPauses) {
      const overlap = Math.min(g.end, now) - Math.max(g.start, stallStart);
      if (overlap > gcOverlapMs) {
        gcOverlapMs = overlap;
        gcKind = g.kind;
      }
    }
    try {
      logEvent(hub, {
        event: "event_loop_stall",
        status: "warn",
        stall_ms: stallMs,
        gc_overlap_ms: gcOverlapMs > 0 ? Math.round(gcOverlapMs) : undefined,
        gc_kind: gcOverlapMs > 0 ? gcKind : undefined,
        attributed: gcOverlapMs > stallMs / 2 ? "gc" : "other",
      });
    } catch (_err) { /* ignore */ }
  }, heartbeatMs);
  // Never hold the process open just for monitoring (tests, short scripts).
  if (typeof heartbeat.unref === "function") heartbeat.unref();

  return function stopGcWatch() {
    clearInterval(heartbeat);
    try { observer.disconnect(); } catch (_err) { /* ignore */ }
  };
}

module.exports = { startGcWatch };
