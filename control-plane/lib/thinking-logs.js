/**
 * Live fleet thinking logs — dispatch-*.log only (agent stdout).
 *
 * Same file set the operator asked for in the web viewer: what agents are
 * thinking, not stderr, not control-plane/nightly/structured logs.
 * Node-side stat/read; never shells out to viewlog.sh.
 */
const fs = require("fs");
const path = require("path");
const { logEvent } = require("./structured-log");

const THINKING_LOG_RE = /^dispatch-([A-Za-z0-9._-]+)\.log$/;
const INITIAL_BYTES = 32 * 1024;
const MAX_BURST_BYTES = 64 * 1024;
/** Per-tick catch-up cap. Must stay small — an 8 MiB dump freezes the thinking page. */
const CATCHUP_BYTES = 256 * 1024;
const ALL_TAIL_LINES = 20;
const TAIL_WINDOW_BYTES = 64 * 1024;
const POLL_MS = 500;
const RESCAN_MS = 3000;
// Slow-tick observability (2026-12-04 log-viewer stall investigation): a
// stream poll tick that takes >= this long means the tail loop's synchronous
// fs reads (or anything else on the loop) delayed the SSE feed — logged as
// `logs_stream_tick_slow` so stalls can be attributed to fs reads vs GC
// (gc-watch.js) vs other loop blocking.
const LOGS_TICK_SLOW_MS = Number(process.env.BIZAGENT_LOGS_TICK_SLOW_MS) || 200;

function logsDir(hub) {
  return path.join(path.resolve(hub), "logs");
}

function normalizeFilter(raw) {
  const f = String(raw == null ? "all" : raw).trim();
  if (!f || f === "all") return "all";
  if (!/^[A-Za-z0-9._-]+$/.test(f)) return null;
  return f;
}

function parseThinkingLogName(name) {
  const m = THINKING_LOG_RE.exec(String(name || ""));
  if (!m) return null;
  return { name: m[0], slug: m[1] };
}

function listThinkingLogFiles(hub) {
  const dir = logsDir(hub);
  const out = [];
  let names;
  try {
    names = fs.readdirSync(dir);
  } catch (_err) {
    return out;
  }
  const resolvedDir = path.resolve(dir);
  for (const name of names) {
    const parsed = parseThinkingLogName(name);
    if (!parsed) continue;
    const full = path.resolve(dir, name);
    if (path.dirname(full) !== resolvedDir) continue;
    let st;
    try {
      st = fs.statSync(full);
    } catch (_err) {
      continue;
    }
    if (!st.isFile()) continue;
    out.push({
      name: parsed.name,
      slug: parsed.slug,
      size: st.size,
      path: full,
    });
  }
  out.sort((a, b) => a.name.localeCompare(b.name));
  return out;
}

function publicFileList(files) {
  return (files || []).map((f) => ({
    name: f.name,
    slug: f.slug,
    size: f.size,
  }));
}

function filesMatchingFilter(files, filter) {
  if (filter === "all") return files;
  return files.filter((f) => f.slug === filter);
}

function readChunk(filePath, offset, maxBytes) {
  let st;
  try {
    st = fs.statSync(filePath);
  } catch (_err) {
    return { missing: true, offset: 0, text: "", rotated: false };
  }
  if (!st.isFile()) return { missing: true, offset: 0, text: "", rotated: false };
  let nextOffset = offset;
  let rotated = false;
  if (!Number.isFinite(nextOffset) || nextOffset < 0 || st.size < nextOffset) {
    nextOffset = 0;
    rotated = Number.isFinite(offset) && offset > 0 && st.size < offset;
  }
  if (st.size <= nextOffset) {
    return { missing: false, offset: st.size, text: "", rotated };
  }
  const length = Math.min(st.size - nextOffset, maxBytes);
  const buffer = Buffer.alloc(length);
  const fd = fs.openSync(filePath, "r");
  try {
    fs.readSync(fd, buffer, 0, length, nextOffset);
  } finally {
    fs.closeSync(fd);
  }
  return {
    missing: false,
    offset: nextOffset + length,
    text: buffer.toString("utf8"),
    rotated,
  };
}

function initialOffset(size) {
  const n = Number(size) || 0;
  return n > INITIAL_BYTES ? n - INITIAL_BYTES : 0;
}

/**
 * Parse the stream's `backfill` query param. Absent/anything unrecognized
 * keeps the historical backfill (last-20 lines for `all`, last INITIAL_BYTES
 * for a single-agent filter). `0`/`false`/`no`/`off` = live-only: the stream
 * starts at the current end of every file and delivers only new lines.
 */
function parseBackfillParam(raw) {
  const v = String(raw == null ? "" : raw).trim().toLowerCase();
  return !(v === "0" || v === "false" || v === "no" || v === "off");
}

/** Byte offset of the last `maxLines` lines, or 0 if the file is smaller. */
function tailLineOffset(filePath, maxLines) {
  const n = Math.max(1, Number(maxLines) || ALL_TAIL_LINES);
  let st;
  try {
    st = fs.statSync(filePath);
  } catch (_err) {
    return 0;
  }
  if (!st.isFile() || st.size <= 0) return 0;
  const window = Math.min(st.size, TAIL_WINDOW_BYTES);
  const buf = Buffer.alloc(window);
  const fd = fs.openSync(filePath, "r");
  try {
    fs.readSync(fd, buf, 0, window, st.size - window);
  } finally {
    fs.closeSync(fd);
  }
  let end = buf.length;
  if (end > 0 && buf[end - 1] === 0x0a) end -= 1;
  let lines = 0;
  for (let i = end - 1; i >= 0; i--) {
    if (buf[i] === 0x0a) {
      lines += 1;
      if (lines === n) return st.size - window + i + 1;
    }
  }
  return st.size - window;
}

function startOffsetForFilter(filter, filePath, size, backfill = true) {
  // Live-only mode: start at the current end of the file — no historical
  // backfill, only lines appended from here on.
  if (!backfill) return Math.max(0, Number(size) || 0);
  if (filter === "all") return tailLineOffset(filePath, ALL_TAIL_LINES);
  const n = Number(size);
  if (Number.isFinite(n) && n > 0) return initialOffset(n);
  // Unknown size: last N lines, never byte 0 of a multi-megabyte dispatch log.
  return tailLineOffset(filePath, ALL_TAIL_LINES);
}

/**
 * SSE live-tail of dispatch-*.log. Auth is the caller's job.
 * @returns {null} keep the HTTP response open
 */
function streamThinkingLogs(hub, req, res, filterRaw, backfillRaw) {
  const filter = normalizeFilter(filterRaw);
  const backfill = parseBackfillParam(backfillRaw);
  res.writeHead(200, {
    "Content-Type": "text/event-stream",
    "Cache-Control": "no-cache",
    Connection: "keep-alive",
  });
  const sendEvent = (obj) => {
    try {
      res.write(`data: ${JSON.stringify(obj)}\n\n`);
    } catch (_err) {
      /* client gone */
    }
  };
  if (!filter) {
    sendEvent({ error: "invalid filter" });
    try {
      res.end();
    } catch (_err) {
      /* ignore */
    }
    return null;
  }

  const offsets = new Map(); // name -> byte offset
  let lastFilesKey = "";
  let lastRescan = 0;
  let files = [];

  const rescan = (force) => {
    const now = Date.now();
    if (!force && now - lastRescan < RESCAN_MS) return;
    lastRescan = now;
    files = listThinkingLogFiles(hub);
    const key = files.map((f) => f.name).join("\n");
    if (key !== lastFilesKey) {
      lastFilesKey = key;
      sendEvent({ files: publicFileList(files) });
    }
  };

  const tick = () => {
    // Slow-tick observability: measure the whole poll (rescan + sync reads +
    // writes) and log ticks that stall the loop. try/finally so early breaks
    // still record the duration.
    const tickStartedAt = Date.now();
    let tickBytes = 0;
    try {
    rescan(false);
    const matched = filesMatchingFilter(files, filter);
    const burst = filter === "all" ? MAX_BURST_BYTES : CATCHUP_BYTES;
    for (const file of matched) {
      if (!offsets.has(file.name)) {
        offsets.set(file.name, startOffsetForFilter(filter, file.path, file.size, backfill));
      }
      let before = offsets.get(file.name);
      let remaining = burst;
      while (remaining > 0) {
        let chunk;
        try {
          chunk = readChunk(file.path, before, Math.min(MAX_BURST_BYTES, remaining));
        } catch (_err) {
          break;
        }
        if (chunk.missing) {
          offsets.delete(file.name);
          break;
        }
        if (chunk.rotated) {
          before = startOffsetForFilter(filter, file.path, 0, backfill);
          offsets.set(file.name, before);
          remaining -= 1;
          continue;
        }
        offsets.set(file.name, chunk.offset);
        before = chunk.offset;
        if (!chunk.text) break;
        sendEvent({ file: file.name, slug: file.slug, text: chunk.text });
        const textBytes = Buffer.byteLength(chunk.text);
        tickBytes += textBytes;
        remaining -= textBytes;
      }
    }
    } finally {
      const tickMs = Date.now() - tickStartedAt;
      if (tickMs >= LOGS_TICK_SLOW_MS) {
        try {
          logEvent(hub, {
            event: "logs_stream_tick_slow",
            status: "warn",
            duration_ms: tickMs,
            bytes_read: tickBytes,
            files: filesMatchingFilter(files, filter).length,
            filter,
          });
        } catch (_err) { /* ignore */ }
      }
    }
  };

  rescan(true);
  tick();
  const iv = setInterval(tick, POLL_MS);
  req.on("close", () => clearInterval(iv));
  return null;
}

module.exports = {
  ALL_TAIL_LINES,
  CATCHUP_BYTES,
  INITIAL_BYTES,
  MAX_BURST_BYTES,
  THINKING_LOG_RE,
  filesMatchingFilter,
  initialOffset,
  listThinkingLogFiles,
  normalizeFilter,
  parseBackfillParam,
  parseThinkingLogName,
  publicFileList,
  readChunk,
  startOffsetForFilter,
  streamThinkingLogs,
  tailLineOffset,
};
