/* BizAgent Thinking — live-tail of dispatch-*.log (agent stdout only) */
'use strict';

const FILTER_ALL = 'all';

let logsSource = null;
let logsFilter = FILTER_ALL;
let logsFiles = [];
let logsAgents = [];
let logsFollow = true; // checkbox state — the single source of truth for auto-scroll
let logsScrollTimer = null; // interval id while the pixel-step timer runs
let logsLastAutoTop = null; // last scrollTop auto-scroll itself applied (programmatic-write detection)
let logsPrevTop = 0; // last observed pane scrollTop (scroll-direction detection)
let logsProgrammaticUntil = 0; // scroll events before this are programmatic (trim/clear)
let logsCatchup = false; // initial backfill: appends snap straight to the bottom
let logsCatchupTimer = null;
let logsLineHeightPx = 0; // cached measured line height (0 = measure on next use)
let lastSpeaker = '';

function showAuthGate(on) {
  const gate = document.getElementById('logsAuthGate');
  const main = document.getElementById('logsMain');
  const label = document.getElementById('logsAuthLabel');
  if (gate) gate.hidden = !on;
  if (main) main.hidden = !!on;
  if (label) {
    label.textContent = on ? 'Login required' : 'Signed in';
    label.dataset.kind = on ? 'warn' : 'ok';
  }
}

function setLogsStatus(message, kind) {
  const status = document.getElementById('logsStatus');
  if (!status) return;
  if (!message) {
    status.hidden = true;
    status.textContent = '';
    return;
  }
  status.hidden = false;
  status.textContent = message;
  status.dataset.kind = kind || 'neutral';
}

function paneEl() {
  return document.getElementById('logsPane');
}

function isNearBottom(el) {
  if (!el) return true;
  return el.scrollHeight - el.scrollTop - el.clientHeight < 48;
}

// Exact tail (±1px): the only scroll position that resumes a paused
// follow — "scrolled all the way back to the bottom".
function isAtBottom(el) {
  if (!el) return true;
  return el.scrollHeight - el.scrollTop - el.clientHeight <= 1;
}

// Follow-tail: the follow checkbox is the single source of truth. Auto-scroll
// runs only while it is checked. The reader's own scrolls keep it in sync:
// scrolling up unchecks it, scrolling all the way back to the bottom re-checks
// it (auto-scroll's own writes are recognized and never toggle anything).
// The stream starts blank — no historical backfill (`backfill=0`); on a fresh
// stream the catch-up window snaps the first live burst straight to the
// bottom. While checked, a pixel-step
// timer advances the pane 1 px every n ms (n = 350 / line height, so one line
// of travel per ~350 ms) until it reaches the bottom, then stops; new log
// lines restart the timer. When the backlog exceeds one full page of content
// the timer doubles its pixels per tick (2 px) so the view catches up faster,
// and returns to 1 px as soon as the backlog drops below one page — the
// interval itself never changes. Checkbox off is plain manual scrolling.
const LOGS_LINE_TRAVEL_MS = 350; // ms of auto-scroll travel per line of height
const LOGS_SCROLL_FALLBACK_LINE = 24; // px, if line-height can't be measured
const LOGS_CATCHUP_QUIET_MS = 1200; // backfill considered done after this much quiet
const LOGS_PROGRAMMATIC_MS = 300; // settle window after a programmatic scroll/trim
// Stall observability (2026-12-04): the operator reported multi-second freezes
// during long scroll sessions. Both sides can stall and both are detected
// cheaply here and in the control plane:
//  - client: a scroll-timer tick firing far later than its interval means this
//    page's main thread was blocked for about that long (browser GC, a long
//    task, rendering) — the freeze the reader actually sees; longtask entries
//    (where supported) record the same block with attribution.
//  - server: Node GC pauses / event-loop stalls pause the SSE stream instead —
//    monitored control-plane-side (lib/gc-watch.js, logs_stream_tick_slow).
// Episodes go to console.warn and a small in-memory ring (window.__logsStalls,
// last 20) so a freeze can be reported after the fact without devtools open.
const LOGS_STALL_WARN_MS = 2000;
let logsLastTickAt = 0;

function recordLogsStall(entry) {
  try {
    const ring = (window.__logsStalls = window.__logsStalls || []);
    ring.push(entry);
    if (ring.length > 20) ring.shift();
    console.warn(`logs page stall ~${entry.stall_ms} ms (${entry.kind})`, entry);
  } catch (_err) { /* monitoring must never break scrolling */ }
}

(function installLogsLongtaskObserver() {
  if (typeof PerformanceObserver === 'undefined' || typeof window === 'undefined') return;
  try {
    const obs = new PerformanceObserver((list) => {
      for (const entry of list.getEntries()) {
        if (entry.duration < LOGS_STALL_WARN_MS) continue;
        const attribution = (entry.attribution || [])
          .map((a) => a && a.name)
          .filter(Boolean)
          .join(',');
        recordLogsStall({
          at: new Date(Date.now() - entry.duration).toISOString(),
          stall_ms: Math.round(entry.duration),
          kind: 'longtask',
          attribution: attribution || undefined,
        });
      }
    });
    obs.observe({ entryTypes: ['longtask'] });
  } catch (_err) { /* unsupported: timer-drift detection still covers it */ }
})();

function logsLineHeight(el) {
  if (logsLineHeightPx > 0) return logsLineHeightPx;
  try {
    const lh = parseFloat(getComputedStyle(el).lineHeight);
    if (Number.isFinite(lh) && lh > 0) {
      logsLineHeightPx = lh;
      return lh;
    }
  } catch (_err) { /* fall through to the fallback */ }
  logsLineHeightPx = LOGS_SCROLL_FALLBACK_LINE;
  return logsLineHeightPx;
}

// Auto-scroll pacing: 1 px every n ms where n = 350 / lineHeightPx — measured
// from the rendered log (computed line-height), not hardcoded.
function logsScrollIntervalMs(el) {
  return Math.max(1, LOGS_LINE_TRAVEL_MS / logsLineHeight(el));
}

function markProgrammaticScroll() {
  logsProgrammaticUntil = Date.now() + LOGS_PROGRAMMATIC_MS;
}

function stopLogsScrollTimer() {
  if (logsScrollTimer) {
    clearInterval(logsScrollTimer);
    logsScrollTimer = null;
  }
  logsLastAutoTop = null;
  logsLastTickAt = 0; // stale last-tick would read as a huge drift on restart
}

function startLogsScrollTimer() {
  const pane = paneEl();
  if (!pane || logsScrollTimer || !logsFollow) return;
  if (isNearBottom(pane)) return; // already at the tail
  logsLastTickAt = 0;
  logsScrollTimer = setInterval(logsScrollTick, logsScrollIntervalMs(pane));
}

function logsScrollTick() {
  const pane = paneEl();
  if (!pane) { stopLogsScrollTimer(); return; }
  const now = Date.now();
  if (logsLastTickAt > 0) {
    // Main-thread stall detection: the interval fires late by roughly the
    // time the thread was blocked (browser GC, long task, rendering).
    const late = now - (logsLastTickAt + logsScrollIntervalMs(pane));
    if (late >= LOGS_STALL_WARN_MS) {
      recordLogsStall({
        at: new Date(now).toISOString(),
        stall_ms: Math.round(logsScrollIntervalMs(pane) + late),
        kind: 'timer-drift',
      });
    }
  }
  logsLastTickAt = now;
  if (logsLastAutoTop != null && Date.now() >= logsProgrammaticUntil
    && Math.abs(pane.scrollTop - logsLastAutoTop) > 1) {
    // The pane moved since our last write — the reader scrolled between
    // ticks (its scroll event may not have dispatched yet). Stand down and
    // let the scroll handler apply the checkbox rules instead of fighting.
    stopLogsScrollTimer();
    return;
  }
  const max = Math.max(0, pane.scrollHeight - pane.clientHeight);
  const remaining = max - pane.scrollTop;
  if (remaining <= 1) {
    if (remaining > 0) pane.scrollTop = max;
    stopLogsScrollTimer();
    return;
  }
  // Adaptive speed (2026-12-11): while the backlog is more than one page of
  // content, double the pixels per tick (2 px) to catch up faster; below one
  // page, back to the normal 1 px step. The timer interval is unchanged —
  // only the distance travelled per tick varies, so the smooth-scroll feel
  // (one line of travel per ~350 ms at 1 px) is preserved.
  const step = remaining > pane.clientHeight ? 2 : 1;
  pane.scrollTop = Math.min(max, pane.scrollTop + step);
  logsLastAutoTop = pane.scrollTop;
}

function snapLogsPaneToBottom() {
  const pane = paneEl();
  if (!pane) return;
  pane.scrollTop = pane.scrollHeight;
  logsLastAutoTop = pane.scrollTop; // the snap's own scroll event is programmatic
  logsPrevTop = pane.scrollTop;
}

function armLogsCatchupEnd() {
  if (logsCatchupTimer) clearTimeout(logsCatchupTimer);
  logsCatchupTimer = setTimeout(() => {
    logsCatchupTimer = null;
    logsCatchup = false;
  }, LOGS_CATCHUP_QUIET_MS);
}

function endLogsCatchup() {
  logsCatchup = false;
  if (logsCatchupTimer) {
    clearTimeout(logsCatchupTimer);
    logsCatchupTimer = null;
  }
}

function setLogsFollow(on) {
  on = !!on;
  if (logsFollow === on) return;
  logsFollow = on;
  const follow = document.getElementById('logsFollow');
  if (follow) follow.checked = on;
  if (on) {
    // Auto-scroll (re)armed — pin at the tail and live-tail from there.
    snapLogsPaneToBottom();
    startLogsScrollTimer();
  } else {
    stopLogsScrollTimer();
    endLogsCatchup();
  }
}

function maybeAutoscroll() {
  if (logsCatchup) {
    // Initial backfill: pin the pane at the bottom immediately instead of
    // trickling line by line through the backlog.
    armLogsCatchupEnd();
    if (logsFollow) snapLogsPaneToBottom();
    return;
  }
  // Appends never force-scroll; they just (re)arm the pixel-step timer.
  startLogsScrollTimer();
}

function agentRecord(slug) {
  return (logsAgents || []).find((a) => a && a.slug === slug) || null;
}

function speakerLabel(slug, name) {
  const rec = agentRecord(slug);
  if (rec) {
    const agentName = rec.agentName || rec.agent_name || rec.name || slug;
    const productName = rec.name || (slug === 'hub' ? 'BizAgent' : slug);
    if (agentName && productName) return `${agentName}: ${productName}`;
    return agentName || productName || slug;
  }
  if (slug === 'hub') return 'Agent PTL: BizAgent';
  return slug || name || 'agent';
}

const MAX_PANE_CHARS = 256 * 1024;

function trimPane() {
  const pane = paneEl();
  if (!pane) return;
  let extra = pane.textContent.length - MAX_PANE_CHARS;
  let removed = false;
  while (extra > 0 && pane.firstChild) {
    removed = true;
    const first = pane.firstChild;
    const firstLen = (first.textContent || '').length;
    if (firstLen <= extra) {
      pane.removeChild(first);
      extra -= firstLen;
      continue;
    }
    if (first.nodeType === Node.TEXT_NODE) {
      first.textContent = first.textContent.slice(extra);
    } else {
      pane.removeChild(first);
    }
    extra = 0;
  }
  // Removing content above the viewport can clamp scrollTop downward; mark
  // the resulting scroll event programmatic so it is never mistaken for a
  // reader scroll-up (which would uncheck follow).
  const max = Math.max(0, pane.scrollHeight - pane.clientHeight);
  if (removed && pane.scrollTop > max) {
    markProgrammaticScroll();
    pane.scrollTop = max;
  }
}

function appendText(text) {
  const pane = paneEl();
  if (!pane || !text) return;
  pane.appendChild(document.createTextNode(text));
  trimPane();
  maybeAutoscroll();
}

function appendSpeakerHeader(slug, name) {
  const pane = paneEl();
  if (!pane) return;
  const span = document.createElement('span');
  span.className = 'logs-header';
  const label = speakerLabel(slug, name);
  span.textContent = `\n—— ${label} ——\n`;
  pane.appendChild(span);
  maybeAutoscroll();
}

function ingestChunk(msg) {
  const text = msg && msg.text;
  if (!text) return;
  const slug = String(msg.slug || '');
  const name = String(msg.file || msg.header || '');
  if (logsFilter === FILTER_ALL) {
    const speaker = slug || name;
    if (speaker && speaker !== lastSpeaker) {
      appendSpeakerHeader(slug, name);
      lastSpeaker = speaker;
    }
  }
  appendText(text);
}

function closeLogsStream() {
  try { if (logsSource) logsSource.close(); } catch (_err) { /* ignore */ }
  logsSource = null;
}

function fileLabel(file) {
  if (!file) return '';
  return speakerLabel(file.slug, file.name);
}

function uniqueSlugs(files) {
  const seen = new Set();
  const out = [];
  for (const f of files || []) {
    const slug = f && f.slug;
    if (!slug || seen.has(slug)) continue;
    seen.add(slug);
    out.push(f);
  }
  out.sort((a, b) => {
    if (a.slug === 'hub') return -1;
    if (b.slug === 'hub') return 1;
    return String(a.slug).localeCompare(String(b.slug));
  });
  return out;
}

function renderFilters() {
  const sel = document.getElementById('logsFilterSelect');
  if (!sel) return;
  const options = [{ id: FILTER_ALL, label: 'All' }].concat(
    uniqueSlugs(logsFiles).map((f) => ({ id: f.slug, label: fileLabel(f) })),
  );
  if (logsFilter !== FILTER_ALL && !options.some((c) => c.id === logsFilter)) {
    options.push({ id: logsFilter, label: speakerLabel(logsFilter, logsFilter) });
  }
  const prev = sel.value;
  sel.textContent = '';
  for (const item of options) {
    const opt = document.createElement('option');
    opt.value = item.id;
    opt.textContent = item.label;
    sel.appendChild(opt);
  }
  const next = options.some((c) => c.id === logsFilter)
    ? logsFilter
    : (options.some((c) => c.id === prev) ? prev : FILTER_ALL);
  sel.value = next;
}

function setLogsFilter(next) {
  const id = String(next || FILTER_ALL);
  if (id === logsFilter && logsSource) return;
  logsFilter = id;
  renderFilters();
  openLogsStream();
}

function openLogsStream() {
  closeLogsStream();
  lastSpeaker = '';
  const pane = paneEl();
  if (pane) {
    // Reset the scroll trackers first: clearing the content clamps scrollTop,
    // and that clamp event (top returns to 0 with prev already 0) must never
    // be read as a reader scroll-up.
    logsPrevTop = 0;
    logsLastAutoTop = null;
    pane.textContent = '';
    pane.scrollTop = 0;
  }
  stopLogsScrollTimer();
  endLogsCatchup();
  logsCatchup = true; // fresh stream: the pane starts empty (no backfill) and the first live burst snaps to the bottom
  if (!pane) return;
  // Tail-on-select (2026-12-08): a specific file opens WITH the server's
  // historical backfill — the last ~32 KB (INITIAL_BYTES) arrive on the first
  // stream tick, then the stream continues live — the primary use case is
  // reading the recent end of one log without waiting for live accumulation.
  // 'All' stays live-only: the pane was just cleared and lines appear in
  // arrival order from empty.
  const qs = logsFilter && logsFilter !== FILTER_ALL
    ? `?filter=${encodeURIComponent(logsFilter)}`
    : '?filter=all&backfill=0';
  logsSource = new EventSource(`/api/logs/stream${qs}`);
  logsSource.onmessage = (ev) => {
    let msg;
    try { msg = JSON.parse(ev.data); } catch (_err) { return; }
    if (msg.error) {
      setLogsStatus(String(msg.error), 'warn');
      return;
    }
    if (Array.isArray(msg.files)) {
      logsFiles = msg.files;
      renderFilters();
      return;
    }
    if (msg.text) {
      ingestChunk(msg);
      return;
    }
  };
  logsSource.onerror = () => { /* EventSource retries */ };
  logsSource.onopen = () => {
    setLogsStatus('');
    showAuthGate(false);
  };
}

function bindLogsPage() {
  const sel = document.getElementById('logsFilterSelect');
  if (sel && !sel.dataset.bound) {
    sel.dataset.bound = '1';
    sel.addEventListener('change', () => setLogsFilter(sel.value));
  }
  const follow = document.getElementById('logsFollow');
  if (follow) {
    follow.checked = logsFollow;
    follow.addEventListener('change', () => {
      // The checkbox is the single source of truth — user clicks and the
      // scroll-linked sync below both land here via setLogsFollow.
      setLogsFollow(follow.checked);
    });
  }
  const pane = paneEl();
  if (pane) {
    pane.addEventListener('scroll', () => {
      const top = pane.scrollTop;
      const prev = logsPrevTop;
      logsPrevTop = top;
      if (Date.now() < logsProgrammaticUntil) return; // trim/clear aftermath
      if (logsLastAutoTop != null && Math.abs(top - logsLastAutoTop) <= 1) {
        return; // auto-scroll's own write (timer tick or tail snap) — never toggles
      }
      if (top < prev - 1) {
        // Reader scrolled up: auto-scroll stops by unchecking the box.
        setLogsFollow(false);
        return;
      }
      if (!logsFollow && isAtBottom(pane)) {
        // Reader scrolled all the way back to the bottom: re-check the box.
        setLogsFollow(true);
      }
    });
  }
  window.addEventListener('resize', () => {
    // Font size / zoom may have changed the line height — re-measure, and
    // restart a running timer so the pacing follows the new measurement.
    logsLineHeightPx = 0;
    if (logsScrollTimer) {
      stopLogsScrollTimer();
      startLogsScrollTimer();
    }
  });
  const clearBtn = document.getElementById('logsClear');
  if (clearBtn) {
    clearBtn.addEventListener('click', () => {
      const el = paneEl();
      if (el) {
        el.textContent = '';
        markProgrammaticScroll(); // the reset's scroll event is not a scroll-up
        el.scrollTop = 0;
      }
      logsPrevTop = 0;
      logsLastAutoTop = null;
      lastSpeaker = '';
    });
  }
  window.addEventListener('beforeunload', closeLogsStream);
  openLogsStream();
}

async function boot() {
  try {
    const res = await fetch('/api/state');
    if (res.status === 401) {
      showAuthGate(true);
      return;
    }
    let state = null;
    try { state = await res.json(); } catch (_err) { state = null; }
    logsAgents = Array.isArray(state && state.agents) ? state.agents : [];
    showAuthGate(false);
    bindLogsPage();
  } catch (_err) {
    showAuthGate(true);
  }
}

boot();
