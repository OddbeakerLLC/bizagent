/* BizAgent Thinking — live-tail of dispatch-*.log (agent stdout only) */
'use strict';

const FILTER_ALL = 'all';

let logsSource = null;
let logsFilter = FILTER_ALL;
let logsFiles = [];
let logsAgents = [];
let logsFollow = true; // checkbox state — the only control for auto-scroll
let logsLineHeightPx = 0; // cached measured line height (0 = measure on next use)
let logsUserScrollUntil = 0; // while set, the reader is mid-scroll — ticks hold off
let logsScrollDebt = 0; // fractional pixels earned but not yet applied (sub-pixel carry)
let logsMetrics = null; // cached pane layout { page, remaining, step1, step2, step3 } for the tick fast path
let logsMetricsDirty = true; // set by anything that mutates pane content or scroll position
let logsPaneEl = null; // cached pane element — the tick must not getElementById per frame
let lastSpeaker = '';

// Auto-scroll, rebuilt simple (2026-12-18 operator spec):
//  - ONE fixed interval timer, started once when the page binds and never
//    started or stopped again. Each tick it checks the checkbox:
//    on → advance the pane a few pixels toward the bottom; off → do nothing.
//    Tick rate is 30 fps (~33.3 ms) per the 2026-12-18 operator follow-up,
//    which explicitly overrides the earlier one-100ms-timer rule — choppiness
//    at 10 fps was the complaint; the timer stays single and never stopped.
//  - The checkbox is toggled only by the user. Manual scrolling never
//    unchecks or rechecks it. While the reader is actively scrolling (wheel,
//    touch, scrollbar drag) the timer holds off for a short beat so the drag
//    is not fought; when he stops, it resumes from wherever the pane now
//    sits (scroll from there if the box is on, stay put if off).
//  - Speed tiers by distance from the end, in pages of visible height:
//    < 1 page → 1x, > 1 page → 2x, > 2 pages → 3x. 1x = 2 lines/sec, so
//    pixels-per-tick = (2 × lineHeight) / 30 ticks-per-second; the 2x/3x
//    multipliers change only the pixels per tick, never the timer. The step
//    is clamped to the remaining distance so it never overshoots the bottom.
//  - Sub-pixel accumulation (2026-12-18 operator idea #1): the per-tick step
//    is fractional (e.g. 2.4px at 1x). Each tick adds its step to a float
//    accumulator and scrolls by the ROUNDED TOTAL, carrying the remainder —
//    motion is continuous at the exact configured rate instead of stuttering
//    on a floor/ceil pattern (2/2/3…) or drifting slow under constant
//    rounding. scrollTop is always moved in whole pixels.
//  - Ticks never force layout and do as little as possible: the pane element,
//    line height, viewport height, distance-to-end and the three precomputed
//    tier steps are all cached and refreshed only when something mutates the
//    pane (append, trim, clear, resize, reader scroll) — a steady-state tick
//    is two comparisons to pick a precomputed step, float add, round, one
//    scrollTop write, one cached-distance decrement. No DOM lookups, no
//    layout reads, no multiplication in the hot path.
const LOGS_TICK_MS = 1000 / 30; // 30 fps — operator override of the old 100 ms rule
const LOGS_LINES_PER_SEC = 2; // 1x speed: two lines of travel per second
const LOGS_SCROLL_FALLBACK_LINE = 24; // px, if line-height can't be measured
const LOGS_USER_SCROLL_QUIET_MS = 250; // hold-off after reader scroll input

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

// One layout read per mutating event (append/trim/clear/resize/reader scroll),
// never per tick: the tick fast path works purely from this cache. The three
// tier steps are precomputed here too, so the tick only compares and picks.
function logsMeasure(pane) {
  const lineHeight = logsLineHeight(pane);
  const page = pane.clientHeight; // one page = the visible viewport height
  const max = Math.max(0, pane.scrollHeight - page);
  const base = (LOGS_LINES_PER_SEC * lineHeight * LOGS_TICK_MS) / 1000;
  logsMetrics = { page, remaining: max - pane.scrollTop, step1: base, step2: base * 2, step3: base * 3 };
  logsMetricsDirty = false;
}

function logsInvalidateMetrics() {
  logsMetricsDirty = true;
}

function logsScrollTick() {
  if (!logsFollow) return; // checkbox off — nothing to do, zero work
  if (Date.now() < logsUserScrollUntil) return; // reader mid-scroll — don't fight the drag
  const pane = logsPaneEl; // cached at bind — no per-tick DOM lookup
  if (!pane) return;
  if (logsMetricsDirty || !logsMetrics) logsMeasure(pane);
  const m = logsMetrics;
  if (m.remaining <= 0) {
    logsScrollDebt = 0; // at the bottom — no debt may carry into a later backlog
    return;
  }
  // Sub-pixel carry: earn the fractional step (picked from the precomputed
  // tiers by two comparisons), apply the ROUNDED TOTAL, keep the remainder.
  // Whole-pixel writes only, exact average rate over time.
  logsScrollDebt += m.remaining > 2 * m.page ? m.step3 : m.remaining > m.page ? m.step2 : m.step1;
  let move = Math.round(logsScrollDebt);
  if (move < 1) return; // sub-pixel debt not yet a whole pixel — carry it
  if (move > m.remaining) {
    move = m.remaining;
    logsScrollDebt = 0;
  } else {
    logsScrollDebt -= move;
  }
  pane.scrollTop = pane.scrollTop + move;
  m.remaining -= move;
}

const MAX_PANE_CHARS = 256 * 1024;

function trimPane() {
  const pane = paneEl();
  if (!pane) return;
  let extra = pane.textContent.length - MAX_PANE_CHARS;
  while (extra > 0 && pane.firstChild) {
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
  // Removing content above the viewport can clamp scrollTop downward; clamp
  // explicitly so the next tick measures from a sane position.
  const max = Math.max(0, pane.scrollHeight - pane.clientHeight);
  if (pane.scrollTop > max) pane.scrollTop = max;
  logsInvalidateMetrics();
}

function appendText(text) {
  const pane = paneEl();
  if (!pane || !text) return;
  pane.appendChild(document.createTextNode(text));
  trimPane();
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

function appendSpeakerHeader(slug, name) {
  const pane = paneEl();
  if (!pane) return;
  const span = document.createElement('span');
  span.className = 'logs-header';
  const label = speakerLabel(slug, name);
  span.textContent = `\n—— ${label} ——\n`;
  pane.appendChild(span);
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
    pane.textContent = '';
    pane.scrollTop = 0;
    logsInvalidateMetrics();
  }
  // Tail-on-select (2026-12-08): a specific file opens WITH the server's
  // historical backfill — the last ~32 KB (INITIAL_BYTES) arrive on the first
  // stream tick, then the stream continues live. 'All' stays live-only: the
  // pane was just cleared and lines appear in arrival order from empty.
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
      // The checkbox is the single source of truth — only the user toggles it.
      logsFollow = follow.checked;
    });
  }
  const pane = paneEl();
  logsPaneEl = pane; // cache for the tick fast path — the pane never moves in the DOM
  if (pane) {
    // Reader scroll input (wheel, touch, scrollbar drag): hold the timer off
    // for a short beat so the manual reposition is not fought mid-drag.
    const markUserScroll = () => {
      logsUserScrollUntil = Date.now() + LOGS_USER_SCROLL_QUIET_MS;
      logsInvalidateMetrics(); // the reader moved the pane — re-measure before the next tick
    };
    pane.addEventListener('wheel', markUserScroll, { passive: true });
    pane.addEventListener('touchstart', markUserScroll, { passive: true });
    pane.addEventListener('pointerdown', markUserScroll);
  }
  window.addEventListener('resize', () => {
    // Font size / zoom may have changed the line height and the viewport —
    // re-measure on the next tick so speed tiers follow the new metrics.
    logsLineHeightPx = 0;
    logsInvalidateMetrics();
  });
  const clearBtn = document.getElementById('logsClear');
  if (clearBtn) {
    clearBtn.addEventListener('click', () => {
      const el = paneEl();
      if (el) {
        el.textContent = '';
        el.scrollTop = 0;
      }
      logsInvalidateMetrics();
      lastSpeaker = '';
    });
  }
  window.addEventListener('beforeunload', closeLogsStream);
  // The one timer: fixed 30 fps (~33.3 ms), runs for the life of the page,
  // never started or stopped. It checks the checkbox itself on every tick.
  setInterval(logsScrollTick, LOGS_TICK_MS);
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
