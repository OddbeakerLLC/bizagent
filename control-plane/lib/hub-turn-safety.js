/**
 * Hub-turn UX safety net (control-plane owned).
 *
 * Operator-visible replies must land as outbox mail (or CP status). Paths:
 * 1. Reserved reply body file — CP pre-creates path; hub writes body only.
 * 2. write-message / normal hub→user outbox with conversation_id.
 * 3. Last-resort promote of a final assistant blob from dispatch log/stderr.
 * 4. Hard in-UI failure if nothing recoverable.
 *
 * Stdout is debug only — never the delivery channel.
 */
const fs = require('fs');
const path = require('path');
const { appDir, ensureDir } = require('./config');
const {
  appendMessage,
  frontmatterValue,
  getConversation,
  isNearDuplicateHubReply,
  LAUNCH_ACK_KIND,
  readUserInboxMessages,
  STATUS_ERROR_KIND,
  supersedeLaunchAcks,
} = require('./conversations');
const { logEvent, logError, appendLog } = require('./log');
const { lookupMailConversationId, parseMailFilename } = require('./mail-format');
const { classifyProviderError, isNonTransientKind } = require('./provider-errors');
const { routeOutboxes, writeOutboxMessage } = require('./mail');
const { clearThinking } = require('./thinking');
const { readJsonState, writeJsonAtomic } = require('./atomic-state');

const DEFAULT_MAX_BLOB_CHARS = 4000;
const MIN_BLOB_CHARS = 12;
const MIN_RESERVED_BODY_CHARS = 1;
const PENDING_MAX_AGE_MS = 6 * 60 * 60 * 1000; // 6h — drop abandoned markers

// Silent auto-retry (operator report 2026-12-18): a hub turn that ends without
// a user-visible reply is retried quietly by re-arming the same pending mail
// (clearDispatchState → the dispatcher re-dispatches it on its next tick)
// instead of posting the raw failure dump into the chat. After
// MAX_SILENT_RETRIES failed attempts the operator gets ONE short, human-readable
// fallback message. Genuinely operator-actionable causes (auth, credits,
// missing model, context overflow) skip the silent retries — retrying those
// just burns dispatch slots.
const MAX_SILENT_RETRIES = 2;
const RETRY_STATE_MAX_AGE_MS = 24 * 60 * 60 * 1000; // prune stale counters
const RETRY_STATE_MAX_ENTRIES = 50;

function pendingHubTurnsFile(hub) {
  return path.join(appDir(hub), 'pending-hub-turns.json');
}

function pendingRepliesDir(hub) {
  return path.join(appDir(hub), 'pending-replies');
}

/** Safe filename stem from conversation id (ids are already constrained). */
function safeConversationFileStem(conversationId) {
  return String(conversationId || '')
    .replace(/[^a-zA-Z0-9._-]/g, '_')
    .slice(0, 120) || 'unknown';
}

/**
 * Absolute path for the CP-reserved operator reply body (no frontmatter).
 * Hub CLI must write the final operator-visible markdown body here (or use write-message).
 */
function reservedReplyBodyPath(hub, conversationId) {
  if (!conversationId) return '';
  return path.join(pendingRepliesDir(hub), `${safeConversationFileStem(conversationId)}.body.md`);
}

/**
 * Create/truncate the reserved body file for a console turn.
 * Returns absolute path, or '' if no conversationId.
 */
function prepareReservedReplyBody(hub, conversationId) {
  if (!conversationId) return '';
  ensureDir(pendingRepliesDir(hub));
  const file = reservedReplyBodyPath(hub, conversationId);
  fs.writeFileSync(file, '');
  return file;
}

function readReservedReplyBody(hub, conversationId) {
  const file = reservedReplyBodyPath(hub, conversationId);
  if (!file || !fs.existsSync(file)) return '';
  try {
    return fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, '').trim();
  } catch (_err) {
    return '';
  }
}

function clearReservedReplyBody(hub, conversationId) {
  const file = reservedReplyBodyPath(hub, conversationId);
  if (!file) return;
  try {
    if (fs.existsSync(file)) fs.unlinkSync(file);
  } catch (_err) {
    /* ignore */
  }
}

function hubTurnRetriesFile(hub) {
  return path.join(appDir(hub), 'hub-turn-retries.json');
}

function readHubTurnRetries(hub) {
  const data = readJsonState(hubTurnRetriesFile(hub), null);
  return data && Array.isArray(data.entries) ? data.entries : [];
}

function writeHubTurnRetries(hub, entries) {
  writeJsonAtomic(hubTurnRetriesFile(hub), { entries: entries.slice(-RETRY_STATE_MAX_ENTRIES) });
}

/**
 * Count a failed hub turn for the silent-retry ladder. Keyed by conversation;
 * `startedAt` makes re-entrant calls (shell EXIT + node exit + tick drain) for
 * the SAME turn idempotent — they return the already-recorded attempt instead
 * of incrementing again.
 * @returns {{ attempt: number, repeatedSameTurn: boolean, lastAction: string }}
 */
function recordHubTurnFailure(hub, conversationId, startedAt) {
  const now = Date.now();
  const entries = readHubTurnRetries(hub).filter((e) => {
    const age = now - Date.parse(e.lastFailedAt || 0);
    return Number.isFinite(age) && age <= RETRY_STATE_MAX_AGE_MS;
  });
  const existing = entries.find((e) => e.conversationId === conversationId);
  if (existing && existing.lastStartedAt === startedAt) {
    return {
      attempt: Number(existing.attempts) || 1,
      repeatedSameTurn: true,
      lastAction: existing.lastAction || '',
    };
  }
  if (existing) {
    existing.attempts = (Number(existing.attempts) || 0) + 1;
    existing.lastStartedAt = startedAt || '';
    existing.lastFailedAt = new Date().toISOString();
  } else {
    entries.push({
      conversationId,
      attempts: 1,
      lastStartedAt: startedAt || '',
      firstFailedAt: new Date().toISOString(),
      lastFailedAt: new Date().toISOString(),
      lastAction: '',
    });
  }
  writeHubTurnRetries(hub, entries);
  const entry = entries.find((e) => e.conversationId === conversationId);
  return { attempt: Number(entry.attempts) || 1, repeatedSameTurn: false, lastAction: '' };
}

function markHubTurnRetryAction(hub, conversationId, action) {
  const entries = readHubTurnRetries(hub);
  const entry = entries.find((e) => e.conversationId === conversationId);
  if (!entry) return;
  entry.lastAction = String(action || '');
  writeHubTurnRetries(hub, entries);
}

/**
 * Oldest conversation with a queued silent-stop retry (lastAction
 * 'failed-retry-queued'), or '' when none is waiting. Read-only — the caller
 * marks the entry consumed only after it actually launches the retry turn.
 */
function peekHubTurnRetry(hub) {
  const entry = readHubTurnRetries(hub).find(
    (e) => e && e.conversationId && (e.lastAction || '') === 'failed-retry-queued',
  );
  return entry ? entry.conversationId : '';
}

/**
 * Mark a queued silent-stop retry as dispatched by the tick drain so it fires
 * exactly once per queued attempt. The next failed attempt re-queues the entry
 * (markHubTurnRetryAction 'failed-retry-queued'); a delivered reply clears it.
 */
function markHubTurnRetryDispatched(hub, conversationId) {
  if (!conversationId) return;
  const entries = readHubTurnRetries(hub);
  const entry = entries.find((e) => e.conversationId === conversationId);
  if (!entry) return;
  entry.lastAction = 'retry-dispatched';
  entry.retryDispatchedAt = new Date().toISOString();
  writeHubTurnRetries(hub, entries);
}

/** A delivered reply (or an already-handled failure) resets the retry ladder. */
function clearHubTurnRetry(hub, conversationId) {
  if (!conversationId) return;
  const entries = readHubTurnRetries(hub).filter((e) => e.conversationId !== conversationId);
  writeHubTurnRetries(hub, entries);
}

function readPendingHubTurns(hub) {
  const data = readJsonState(pendingHubTurnsFile(hub), null);
  return data && Array.isArray(data.turns) ? data.turns : [];
}

function writePendingHubTurns(hub, turns) {
  writeJsonAtomic(pendingHubTurnsFile(hub), { turns: turns.slice(-20) });
}

/**
 * Record a console hub turn so the safety net can run after CLI exit.
 * One entry per launch; conversationId may be empty (agent→hub only) — those skip ack/safety.
 */
function recordPendingHubTurn(hub, turn) {
  if (!turn || !turn.conversationId) return;
  const turns = readPendingHubTurns(hub).filter(
    (item) => item.conversationId !== turn.conversationId || item.startedAt !== turn.startedAt,
  );
  turns.push({
    conversationId: turn.conversationId,
    logByteOffset: Number(turn.logByteOffset || 0),
    stderrByteOffset: Number(turn.stderrByteOffset || 0),
    startedAt: turn.startedAt || new Date().toISOString(),
    agentLog: turn.agentLog || path.join(hub, 'logs', 'dispatch-hub.log'),
    agentStderr: turn.agentStderr || path.join(hub, 'logs', 'dispatch-hub.stderr'),
    replyBodyFile: turn.replyBodyFile || reservedReplyBodyPath(hub, turn.conversationId),
    // Persist the CP-captured pending-inbox list: the tick-drain crash path
    // re-reads this record after CLI exit, and archiveTurnPendingInboxMail
    // needs the exact file set to drain the hub inbox (2026-12-30 regression).
    pendingInboxFiles: Array.isArray(turn.pendingInboxFiles) ? turn.pendingInboxFiles : [],
    exitCode: turn.exitCode != null ? turn.exitCode : null,
  });
  writePendingHubTurns(hub, turns);
}

function clearPendingHubTurn(hub, turn) {
  if (!turn || !turn.conversationId) return;
  const next = readPendingHubTurns(hub).filter(
    (item) => !(item.conversationId === turn.conversationId && item.startedAt === turn.startedAt),
  );
  writePendingHubTurns(hub, next);
}

function readLogDelta(logPath, byteOffset) {
  try {
    if (!logPath || !fs.existsSync(logPath)) return '';
    const stat = fs.statSync(logPath);
    const start = Math.max(0, Math.min(Number(byteOffset) || 0, stat.size));
    if (stat.size <= start) return '';
    const length = stat.size - start;
    const buffer = Buffer.alloc(length);
    const fd = fs.openSync(logPath, 'r');
    fs.readSync(fd, buffer, 0, length, start);
    fs.closeSync(fd);
    return buffer.toString('utf8');
  } catch (_err) {
    return '';
  }
}

/** Whole-line noise from CLI wrappers / auth failures. */
function isNoiseLine(t) {
  if (!t) return true;
  if (/^control-plane:/.test(t)) return true;
  if (/^Error:\s*Internal error:/i.test(t)) return true;
  if (/^Internal error:\s*\{/i.test(t)) return true;
  if (/^API error \(status \d+/i.test(t)) return true;
  if (/"message"\s*:\s*"API error/i.test(t)) return true;
  if (/"http_status"\s*:/i.test(t)) return true;
  if (/^\{[\s\S]*"message"\s*:\s*"API error/i.test(t)) return true;
  if (/^\{[\s\S]*"http_status"\s*:/i.test(t) && t.length < 400) return true;
  if (/^Not signed in\./i.test(t)) return true;
  if (/^To authenticate without a browser/i.test(t)) return true;
  if (/^Alternatively, set the XAI_API_KEY/i.test(t)) return true;
  if (/^Error:\s*Not signed in/i.test(t)) return true;
  if (/^\s*grok login/i.test(t)) return true;
  if (/^Warning:\s*The 'NO_COLOR'/i.test(t)) return true;
  if (/^\(node:\d+\)/i.test(t)) return true;
  return false;
}

/**
 * First-person / tool-loop narration that is not an operator-facing answer.
 * Single short lines only — multi-line blocks or marked-up answers are kept.
 */
function isProcessNarrationBlock(block) {
  const t = String(block || '').trim();
  if (!t) return true;
  if (t.includes('\n')) return false; // multi-line → likely real content
  // Substance markers → treat as answer even if it starts with "On it"
  if (/\*\*[^*]+\*\*/.test(t) || /^#+\s/m.test(t) || /`[^`]+`/.test(t)) return false;
  if (t.length >= 200) return false;
  // Imperative / progress lines models dump to stdout while working
  if (/^(I('ll| will| need| am|'m)|Let me|Checking|Reading|Loading|Writing|Dispatching|Waiting|Acknowledging|Processing|Looking|Opening|Searching|Confirming|Acting|Found|System is|There's |There is |Continuing|Reporting|Archiving|Journaling|Detecting|I'll |I'm the |Acting as )/i.test(t)) {
    return true;
  }
  // Bare ack without substance
  if (/^(Stand by\.?|On it\.?)$/i.test(t)) return true;
  if (/^(Stand by|On it)\b/i.test(t) && t.length < 40) return true;
  return false;
}

/**
 * Score a candidate block: higher = more likely the operator-facing final answer.
 */
function scoreAnswerBlock(block) {
  const t = String(block || '').trim();
  if (!t || t.length < MIN_BLOB_CHARS) return -1;
  if (isProcessNarrationBlock(t)) return -1;
  let score = Math.min(t.length, 800);
  // Prefer markdown that looks like a finished reply
  if (/\*\*[^*]+\*\*/.test(t)) score += 80;
  if (/^#+\s/m.test(t)) score += 40;
  if (/^- /m.test(t) || /^\| /m.test(t)) score += 40;
  if (/\b(Agent [A-Z]{1,3}|fixed|shipped|done|yes|no)\b/i.test(t)) score += 30;
  // Penalize pure meta
  if (/outbox|inbox\/archive|conversation_id/i.test(t) && t.length < 120) score -= 40;
  return score;
}

/**
 * Heuristic: best trailing assistant blob from hub stdout/stderr delta.
 * Filters CLI/API noise and short process-narration. Truncates from the front if over maxChars.
 */
function extractFinalAssistantBlob(logChunk, maxChars = DEFAULT_MAX_BLOB_CHARS) {
  let text = String(logChunk || '').replace(/\r\n/g, '\n');
  if (!text.trim()) return '';

  const cleaned = text
    .split('\n')
    .filter((line) => {
      const t = line.trim();
      if (!t) return true;
      return !isNoiseLine(t);
    })
    .join('\n')
    .trim();
  if (!cleaned) return '';

  const blocks = cleaned
    .split(/\n{2,}/)
    .map((b) => b.trim())
    .filter(Boolean);
  if (blocks.length === 0) return '';

  // Walk from the end: pick the best-scoring trailing window (1–3 blocks).
  let best = { score: -1, blob: '' };
  for (let end = blocks.length - 1; end >= 0; end -= 1) {
    for (let span = 1; span <= 3 && end - span + 1 >= 0; span += 1) {
      const from = end - span + 1;
      const slice = blocks.slice(from, end + 1);
      // Drop leading narration within the window
      while (slice.length && isProcessNarrationBlock(slice[0])) slice.shift();
      if (slice.length === 0) continue;
      const blob = slice.join('\n\n').trim();
      const score = scoreAnswerBlock(blob) + (end === blocks.length - 1 ? 20 : 0) + span;
      if (score > best.score) best = { score, blob };
    }
    // Only consider the last ~8 blocks as "final answer" candidates
    if (blocks.length - 1 - end >= 8) break;
  }

  let blob = best.score >= 0 ? best.blob : '';
  // Fallback: last non-narration block even if score was weak
  if (!blob) {
    for (let i = blocks.length - 1; i >= 0; i -= 1) {
      if (!isProcessNarrationBlock(blocks[i]) && blocks[i].length >= MIN_BLOB_CHARS) {
        blob = blocks[i];
        break;
      }
    }
  }
  if (!blob) return '';

  if (blob.length > maxChars) {
    blob = blob.slice(blob.length - maxChars);
    const nl = blob.indexOf('\n');
    if (nl > 0 && nl < 240) blob = blob.slice(nl + 1);
    blob = `…\n${blob.trim()}`;
  }
  return blob.trim().length >= MIN_BLOB_CHARS ? blob.trim() : '';
}

function messageSince(hub, conversationId, startedAt, predicate) {
  const conv = getConversation(hub, conversationId);
  if (!conv || !Array.isArray(conv.messages)) return false;
  const t0 = Date.parse(startedAt || 0);
  const floor = Number.isFinite(t0) ? t0 - 2000 : 0;
  return conv.messages.some((msg) => {
    if (!predicate(msg)) return false;
    const ts = Date.parse(msg.created_at || 0);
    return Number.isFinite(ts) ? ts >= floor : true;
  });
}

function hubReplySince(hub, conversationId, startedAt) {
  return messageSince(hub, conversationId, startedAt, (msg) => msg.role === 'hub');
}

function hubFailureSince(hub, conversationId, startedAt) {
  return messageSince(
    hub,
    conversationId,
    startedAt,
    (msg) => msg.role === 'status' && msg.kind === STATUS_ERROR_KIND,
  );
}

function pendingUserOutboxFor(hub, conversationId) {
  const outbox = path.join(hub, 'outbox');
  if (!fs.existsSync(outbox)) return false;
  for (const name of fs.readdirSync(outbox).filter((n) => n.endsWith('.md'))) {
    // v2 (filename-is-the-envelope): to from the filename, cid from the
    // route-time sidecar map; legacy: frontmatter.
    const v2 = parseMailFilename(name);
    const text = fs.readFileSync(path.join(outbox, name), 'utf8');
    const to = v2 ? v2.to : frontmatterValue(text, 'to');
    if (to !== 'user') continue;
    const cid = v2
      ? lookupMailConversationId(hub, name)
      : frontmatterValue(text, 'conversation_id');
    if (!cid || cid === conversationId) return true;
  }
  return false;
}

function promoteBlobToOutbox(hub, conversationId, body, subject = 'recovered hub reply') {
  let userId = '';
  try {
    const conv = getConversation(hub, conversationId);
    if (conv && conv.user_id) userId = String(conv.user_id);
  } catch (_e) { /* ignore */ }
  // forceOutbox: reserved-body finalize must write real outbox mail, not re-funnel
  // into the reserved file (writeOutboxMessage funnels hub→user when reserved exists).
  return writeOutboxMessage(hub, {
    from: 'hub',
    to: 'user',
    subject,
    body,
    conversationId,
    userId,
    forceOutbox: true,
  });
}

function finalizeViaOutbox(hub, conversationId, body, subject, actionTag) {
  promoteBlobToOutbox(hub, conversationId, body, subject);
  routeOutboxes(hub);
  readUserInboxMessages(hub);
  logEvent(hub, {
    event: 'hub_safety',
    action: actionTag,
    conversation_id: conversationId,
    chars: body.length
  });
  // Notify main CP process (no-op in EXIT-hook child — that process has empty WS sets).
  notifyConversationMutated(hub, conversationId);
  return { action: actionTag, chars: body.length, conversationId, mutated: true };
}

/**
 * Optional hook the main control-plane process registers so conversation
 * mutations (reserved-body, promote, hard-fail, relay) can push WS/SSE.
 * EXIT-hook child processes never register this — their client sets are empty.
 */
let onConversationMutated = null;
function setOnConversationMutated(fn) {
  onConversationMutated = typeof fn === 'function' ? fn : null;
}
function notifyConversationMutated(hub, conversationId) {
  if (!conversationId || typeof onConversationMutated !== 'function') return;
  try { onConversationMutated(hub, conversationId); } catch (_) { /* push must not break safety */ }
}

/** Actions from ensureHubUserReply / drain that mean the console may need a push. */
function isPushWorthySafetyAction(action) {
  if (!action) return false;
  return action !== 'skip'
    && action !== 'skip-no-conversation'
    && action !== 'expired';
}

/**
 * Collect conversation ids that should be pushed after a safety drain.
 * Includes ok-existing: ensureHubUserReply may have just relayed outbox mail.
 */
function conversationIdsFromSafetyResults(results) {
  const ids = [];
  if (!Array.isArray(results)) return ids;
  for (const r of results) {
    if (!r || !isPushWorthySafetyAction(r.action)) continue;
    const id = r.conversationId
      || (r.turn && r.turn.conversationId)
      || '';
    if (id) ids.push(id);
  }
  return [...new Set(ids)];
}

function stderrSnippet(turn, maxChars = 400) {
  const delta = readLogDelta(turn.agentStderr, turn.stderrByteOffset || 0);
  const auth = /Not signed in|XAI_API_KEY|grok login|authentication/i.test(delta || '');
  if (auth) {
    return 'CLI auth failure (not signed in / missing API key). Check `logs/dispatch-hub.stderr`.';
  }
  const cleaned = String(delta || '')
    .split('\n')
    .map((l) => l.trim())
    .filter((l) => l && !/^Warning:\s*The 'NO_COLOR'/i.test(l) && !/^\(node:\d+\)/i.test(l))
    .join('\n')
    .trim();
  if (!cleaned) return '';
  return cleaned.length > maxChars ? cleaned.slice(-maxChars) : cleaned;
}

/**
 * Root-cause fix (operator report 2026-12-18): CLI/model errors often go to
 * STDOUT (the agent log), not stderr — the stderr file regularly holds only
 * node deprecation warnings, so hard-fail classification found nothing and the
 * operator got the opaque generic message. When stderr yields nothing, scan the
 * turn's stdout delta for strongly error-shaped lines only (never free model
 * narration — a bare number or word in transcript text must not classify).
 */
function stdoutErrorSnippet(turn, maxChars = 400) {
  const delta = readLogDelta(turn && turn.agentLog, (turn && turn.logByteOffset) || 0);
  if (!delta) return '';
  const errLines = String(delta)
    .split('\n')
    .map((l) => l.trim())
    .filter((l) => l && !isNoiseLine(l))
    .filter((l) =>
      /^(Error\b|Error:|API error|FATAL\b|Traceback|Unhandled\b|Exception\b|\{"error"|\{"message"\s*:\s*"(API error|Error))/i.test(l)
      || /exit code \d+|exited with code \d+/i.test(l));
  if (errLines.length === 0) return '';
  const joined = errLines.slice(-5).join('\n');
  return joined.length > maxChars ? joined.slice(-maxChars) : joined;
}

/**
 * Best-effort cause snippet for a failed hub turn: stderr first (curated),
 * then error-shaped stdout lines. Empty when neither log captured a cause.
 */
function turnErrorSnippet(turn, maxChars = 400) {
  const err = stderrSnippet(turn, maxChars);
  if (err) return err;
  return stdoutErrorSnippet(turn, maxChars);
}

function hardFailMessage(turn, opts = {}) {
  // Prefer the real underlying failure; avoid opaque meta-errors when we know the cause.
  const err = turn ? turnErrorSnippet(turn) : '';
  const exitCode = turn && turn.exitCode != null && turn.exitCode !== ''
    ? Number(turn.exitCode)
    : null;

  const exitBit = (exitCode != null && exitCode !== 0) ? `CLI exit code: ${exitCode}.` : '';
  const attempts = Math.max(0, Number(opts.attempt) || 0);
  const retryBit = attempts > 1
    ? `Automatic retries (${attempts - 1}) did not recover it.`
    : '';

  if (err && /CLI auth failure|Not signed in|XAI_API_KEY|grok login/i.test(err)) {
    return [
      'Hub CLI authentication failed.',
      exitBit,
      err,
      'Fix: put XAI_API_KEY (or the relevant CLI key) in `.bizagent/env`, then `scripts/control-plane.sh restart` and `scripts/hub-daemon.sh restart`.',
      'See `logs/dispatch-hub.stderr`.',
    ].filter(Boolean).join(' ');
  }
  if (err && /unknown model id|Couldn't set model/i.test(err)) {
    return [
      'Hub CLI rejected the configured model.',
      exitBit,
      err,
      'Fix: set `settings.hub_agent.model` in registry.json to a model from `grok models` (or your CLI), then restart the control plane.',
    ].filter(Boolean).join(' ');
  }
  if (
    err &&
    /usage balance exhausted|402 Payment Required|used all available credits|spending limit|purchase more credits|insufficient.?credit/i.test(
      err,
    )
  ) {
    return [
      'LLM API credits / spending limit exhausted.',
      exitBit,
      err,
      'Fix: top up or raise the limit at the provider console, or switch provider/model in the agent rail, then retry.',
    ]
      .filter(Boolean)
      .join(' ');
  }
  if (err && /403/.test(err) && /credit|spending limit|quota/i.test(err)) {
    return [
      'LLM API credits / spending limit exhausted (HTTP 403).',
      exitBit,
      err,
      'Fix: top up or raise the limit at the provider console, or switch provider/model in the agent rail, then retry.',
    ]
      .filter(Boolean)
      .join(' ');
  }

  // Provider-caused failures (context overflow, credits, auth, model, network)
  // must name the real cause — not the generic "no user-visible reply" text.
  // Clean, not raw dumps: the cause summary goes to chat; raw log lines stay in
  // logs/ + the failure card detail.
  const classified = classifyProviderError(err);
  if (classified) {
    return [
      `${classified.title}.`,
      exitBit,
      retryBit,
      classified.summary,
      `Fix: ${classified.fix}`,
      'Details: `logs/dispatch-hub.stderr` / `logs/structured.log`.',
    ].filter(Boolean).join(' ');
  }

  // Generic fallback (operator report 2026-12-18): short and human-readable —
  // the raw "no reserved body file…" dump and stderr tail no longer go to chat.
  const parts = [
    'The hub could not complete this turn — it ended without producing a reply.',
  ];
  if (exitCode != null && exitCode !== 0) {
    parts.push(`CLI exit code: ${exitCode}.`);
  }
  if (retryBit) parts.push(retryBit);
  parts.push('Fix: use "Retry this turn" to re-dispatch the pending mail.');
  parts.push('Details: `logs/dispatch-hub.stderr` and `logs/structured.log` (event hub_safety_fail).');
  return parts.join(' ');
}

/**
 * CP-guaranteed archive of a hub turn's inlined pending mail (2026-12-30
 * hub-inbox-drain regression). The turn prompt lists the exact pending inbox
 * files it inlined (`turn.pendingInboxFiles`, read from the prompt's
 * `<!-- bizagent:pending-inbox … -->` marker by the launchers). Once THIS
 * turn's reply is delivered, those files are handled — archive them here so
 * the inbox drains even when the model never runs its (best-effort) archive
 * step. Without this, unarchived mail re-dispatches the hub forever and the
 * PTL light never goes dark.
 *
 * Safety properties:
 *  - exact basename list captured at prompt-build time — mail that arrived
 *    mid-turn is never swept (the 2026-12-24 archived-unanswered race class);
 *  - only files still sitting in the hub inbox are moved (idempotent —
 *    shell EXIT + tick drain may both fire);
 *  - best-effort: an archive failure must never break reply delivery.
 * Returns the number of messages archived.
 */
function archiveTurnPendingInboxMail(hub, turn) {
  const files = Array.isArray(turn && turn.pendingInboxFiles)
    ? turn.pendingInboxFiles : [];
  if (!files.length) return 0;
  const inboxDir = path.join(hub, 'inbox');
  const archiveDir = path.join(inboxDir, 'archive');
  let moved = 0;
  for (const raw of files) {
    const base = path.basename(raw || '');
    // Basename .md only — never resolve anything outside the hub inbox.
    if (!/^[^/\\]+\.md$/.test(base)) continue;
    const src = path.join(inboxDir, base);
    if (!fs.existsSync(src)) continue; // already archived / routed elsewhere
    try {
      fs.mkdirSync(archiveDir, { recursive: true });
      let dest = path.join(archiveDir, base);
      if (fs.existsSync(dest)) {
        // Same collision-bump rule as the runtime mail tools — bounded so a
        // pathological archive dir can never spin this loop forever.
        const stem = base.slice(0, -3);
        let bump = 2;
        const MAX_BUMP = 1000;
        while (bump < MAX_BUMP && fs.existsSync(path.join(archiveDir, `${stem}-${bump}.md`))) bump += 1;
        if (bump >= MAX_BUMP) {
          logEvent(hub, {
            event: 'hub_turn_mail_archive_error',
            file: base,
            error: `collision-bump cap (${MAX_BUMP}) exceeded; leaving mail in inbox`,
          });
          continue;
        }
        dest = path.join(archiveDir, `${stem}-${bump}.md`);
      }
      fs.renameSync(src, dest);
      moved += 1;
    } catch (err) {
      logEvent(hub, {
        event: 'hub_turn_mail_archive_error',
        file: base,
        error: err && err.message,
      });
    }
  }
  if (moved) {
    logEvent(hub, {
      event: 'hub_turn_mail_archived',
      count: moved,
      conversation_id: (turn && turn.conversationId) || '',
    });
  }
  return moved;
}

/**
 * After hub CLI exit (or tick drain): ensure the operator sees a reply or a hard failure.
 * Idempotent — safe if real outbox mail already routed.
 *
 * ALWAYS-WARM: conversation_id is guaranteed. No blob promotion from stdout —
 * if hub didn't write to reserved body file, that's a clear failure mode.
 */
function ensureHubUserReply(hub, turn) {
  const conversationId = turn && turn.conversationId;
  // ALWAYS-WARM: conversation_id is required — fail fast if missing
  if (!conversationId) {
    return { action: 'skip-no-conversation', error: 'conversation_id required (warm-launch guarantee violated)' };
  }
  if (!getConversation(hub, conversationId)) {
    clearPendingHubTurn(hub, turn);
    clearReservedReplyBody(hub, conversationId);
    return { action: 'skip-no-conversation', conversationId };
  }

  // Prefer normal path: route any outbox the hub did write, then relay.
  routeOutboxes(hub);
  readUserInboxMessages(hub);

  // If write-message (or a prior finalize) already delivered a hub reply for this
  // turn, do not also promote the reserved body — dual-path turns used to land
  // two operator-visible messages for one prompt.
  if (hubReplySince(hub, conversationId, turn.startedAt)) {
    clearPendingHubTurn(hub, turn);
    clearReservedReplyBody(hub, conversationId);
    // Always drop launch-acks on success — otherwise Thinking Preview stays open
    // forever with no hub message to replace the ack.
    supersedeLaunchAcks(hub, conversationId);
    clearHubTurnRetry(hub, conversationId);
    // Reply delivered this turn → its inlined pending mail is handled.
    archiveTurnPendingInboxMail(hub, turn);
    // Relay (here or prior EXIT hook) may have just written the hub message — push.
    notifyConversationMutated(hub, conversationId);
    return { action: 'ok-existing', conversationId, mutated: true };
  }

  // Reserved body is authoritative when no hub reply has landed yet this turn.
  // Skip near-duplicates of a recent hub message (cross-turn paraphrase / re-fire).
  const reservedBody = readReservedReplyBody(hub, conversationId);
  if (reservedBody && reservedBody.length >= MIN_RESERVED_BODY_CHARS) {
    const conv = getConversation(hub, conversationId);
    if (conv && isNearDuplicateHubReply(conv, reservedBody)) {
      clearPendingHubTurn(hub, turn);
      clearReservedReplyBody(hub, conversationId);
      supersedeLaunchAcks(hub, conversationId);
      clearHubTurnRetry(hub, conversationId);
      notifyConversationMutated(hub, conversationId);
      logEvent(hub, {
        event: 'hub_safety',
        action: 'skip-near-duplicate',
        conversation_id: conversationId,
        chars: reservedBody.length,
      });
      archiveTurnPendingInboxMail(hub, turn);
      return { action: 'ok-existing', conversationId, mutated: true, skippedDuplicate: true };
    }
    const result = finalizeViaOutbox(
      hub,
      conversationId,
      reservedBody,
      'console reply',
      'reserved-body',
    );
    clearPendingHubTurn(hub, turn);
    clearReservedReplyBody(hub, conversationId);
    // finalizeViaOutbox → appendMessage(role hub) already strips launch-acks.
    clearHubTurnRetry(hub, conversationId);
    if (result.action === 'reserved-body') archiveTurnPendingInboxMail(hub, turn);
    return result;
  }
  // Idempotent: shell EXIT + Node exit + tick drain may all fire.
  if (hubFailureSince(hub, conversationId, turn.startedAt)) {
    clearPendingHubTurn(hub, turn);
    clearReservedReplyBody(hub, conversationId);
    supersedeLaunchAcks(hub, conversationId);
    clearHubTurnRetry(hub, conversationId);
    notifyConversationMutated(hub, conversationId);
    return { action: 'ok-failed-already', conversationId, mutated: true };
  }
  if (pendingUserOutboxFor(hub, conversationId)) {
    routeOutboxes(hub);
    readUserInboxMessages(hub);
    if (hubReplySince(hub, conversationId, turn.startedAt)) {
      clearPendingHubTurn(hub, turn);
      clearReservedReplyBody(hub, conversationId);
      supersedeLaunchAcks(hub, conversationId);
      clearHubTurnRetry(hub, conversationId);
      archiveTurnPendingInboxMail(hub, turn);
      notifyConversationMutated(hub, conversationId);
      return { action: 'ok-existing', conversationId, mutated: true };
    }
  }

  // ALWAYS-WARM: No blob promotion fallback. If reserved body is empty, that's a failure.
  // Re-check hubReplySince: a reply may have landed between the earlier checks
  // and now (routeOutboxes/readUserInboxMessages above can deliver mid-flight).
  // archiveTurnPendingInboxMail is idempotent — files already moved by the EXIT
  // hook are skipped via existsSync — so re-archiving here is safe, and needed:
  // this is the last stop before the hard-fail ladder, and skipping it would
  // leave handled mail pending forever (2026-12-30 hub-inbox-drain regression).
  if (hubReplySince(hub, conversationId, turn.startedAt)) {
    clearPendingHubTurn(hub, turn);
    clearReservedReplyBody(hub, conversationId);
    supersedeLaunchAcks(hub, conversationId);
    clearHubTurnRetry(hub, conversationId);
    archiveTurnPendingInboxMail(hub, turn);
    notifyConversationMutated(hub, conversationId);
    return { action: 'ok-existing', conversationId, mutated: true };
  }
  if (hubFailureSince(hub, conversationId, turn.startedAt)) {
    clearPendingHubTurn(hub, turn);
    clearReservedReplyBody(hub, conversationId);
    supersedeLaunchAcks(hub, conversationId);
    clearHubTurnRetry(hub, conversationId);
    notifyConversationMutated(hub, conversationId);
    return { action: 'ok-existing', conversationId, mutated: true };
  }

  // Hard fail: hub didn't write to reserved body file. Silent auto-retry first
  // (operator report 2026-12-18): the first MAX_SILENT_RETRIES failures are
  // log-only — clearDispatchState re-arms the same unarchived mail and the
  // dispatcher re-dispatches it quietly. Only after the ladder is exhausted (or
  // for non-transient causes like auth/credits/model/context) does the operator
  // see ONE short, human-readable fallback message instead of the raw dump.
  supersedeLaunchAcks(hub, conversationId);
  const errDetail = String(turnErrorSnippet(turn, 300) || '').trim();
  const classified = classifyProviderError(errDetail);
  const nonTransient = !!(classified && isNonTransientKind(classified.kind));
  const failure = recordHubTurnFailure(hub, conversationId, turn.startedAt);
  if (failure.repeatedSameTurn) {
    // Idempotency: this turn already took its failure action (retry queued or
    // fallback posted) — never double-act on EXIT/tick re-entry.
    clearPendingHubTurn(hub, turn);
    clearReservedReplyBody(hub, conversationId);
    return {
      action: failure.lastAction || 'failed',
      conversationId,
      attempt: failure.attempt,
      idempotent: true,
      mutated: false,
    };
  }
  if (!nonTransient && failure.attempt <= MAX_SILENT_RETRIES) {
    clearPendingHubTurn(hub, turn);
    clearReservedReplyBody(hub, conversationId);
    // Allow the same unarchived inbox mail to re-dispatch (silent retry).
    try {
      const { clearDispatchState } = require('./dispatcher');
      clearDispatchState(hub, 'hub');
    } catch (_err) { /* ignore */ }
    markHubTurnRetryAction(hub, conversationId, 'failed-retry-queued');
    logEvent(hub, {
      event: 'hub_safety_fail',
      conversation_id: conversationId,
      reason: 'no_reserved_body',
      retry_queued: true,
      attempt: failure.attempt,
      max_silent_retries: MAX_SILENT_RETRIES,
      exit_code: turn && turn.exitCode != null ? turn.exitCode : null,
      cause: classified ? classified.kind : 'unclassified',
    });
    notifyConversationMutated(hub, conversationId);
    return {
      action: 'failed-retry-queued',
      conversationId,
      attempt: failure.attempt,
      mutated: true,
    };
  }
  appendMessage(
    hub,
    conversationId,
    'status',
    hardFailMessage(turn, { attempt: failure.attempt }),
    { kind: STATUS_ERROR_KIND },
  );
  clearPendingHubTurn(hub, turn);
  clearReservedReplyBody(hub, conversationId);
  // Allow the same unarchived inbox mail to re-dispatch after a hard fail.
  try {
    const { clearDispatchState } = require('./dispatcher');
    clearDispatchState(hub, 'hub');
  } catch (_err) { /* ignore */ }
  logEvent(hub, {
    event: 'hub_safety_fail',
    conversation_id: conversationId,
    reason: 'no_reserved_body',
    final: true,
    attempt: failure.attempt,
    cause: classified ? classified.kind : 'unclassified',
  });
  // Actionable failure card (2026-11-21 incident review): the hard-fail chat
  // message already carries the CLI's last stderr lines; also feed the banner
  // so the operator gets a one-click "Retry this turn" even in another chat.
  // When the stderr names a provider cause (context overflow, credits, auth…),
  // the card title/fix lead with that cause instead of the generic text.
  // The card is recorded only on the FINAL attempt — silent retries stay quiet.
  try {
    const { recordRecentError } = require('./dispatcher');
    recordRecentError(hub, {
      ts: Date.now(),
      slug: 'hub',
      kind: 'hub_turn_failed',
      title: classified
        ? `Hub turn failed — ${classified.title}`
        : 'Hub turn failed — no reply was produced',
      summary: classified
        ? classified.summary
        : `The hub CLI exited without writing a reply${turn && turn.exitCode != null && turn.exitCode !== '' ? ` (exit ${turn.exitCode})` : ''}${failure.attempt > 1 ? ` after ${failure.attempt - 1} automatic retries` : ''}.`,
      detail: errDetail,
      fix: classified
        ? classified.fix
        : 'Use "Retry this turn" to re-dispatch the pending mail once you have checked logs/dispatch-hub.stderr.',
      conversationId: conversationId || '',
    });
  } catch (_err) { /* best-effort */ }
  markHubTurnRetryAction(hub, conversationId, 'failed');
  notifyConversationMutated(hub, conversationId);
  return { action: 'failed', conversationId, attempt: failure.attempt, mutated: true };
}

/**
 * Process pending hub turns whose CLI is no longer holding the hub lock.
 * Called each CP tick as a backup when the shell EXIT hook did not run.
 */
function drainPendingHubTurns(hub, isHubActive) {
  const turns = readPendingHubTurns(hub);
  if (turns.length === 0) return [];
  const active = typeof isHubActive === 'function' ? isHubActive() : false;
  const now = Date.now();
  const results = [];
  const keep = [];
  for (const turn of turns) {
    const age = now - Date.parse(turn.startedAt || 0);
    if (Number.isFinite(age) && age > PENDING_MAX_AGE_MS) {
      clearPendingHubTurn(hub, turn);
      clearReservedReplyBody(hub, turn.conversationId);
      results.push({ turn, action: 'expired' });
      continue;
    }
    // While hub is still running, leave the turn pending (one hub slot).
    if (active) {
      keep.push(turn);
      continue;
    }
    results.push({ turn, ...ensureHubUserReply(hub, turn) });
  }
  // ensureHubUserReply clears itself; re-write only still-active keeps.
  // Re-read in case ensure cleared some while we also had keeps.
  const remaining = readPendingHubTurns(hub).filter((t) =>
    keep.some((k) => k.conversationId === t.conversationId && k.startedAt === t.startedAt),
  );
  // If active, keep those; if we filtered expired via clear, file already updated.
  if (active) writePendingHubTurns(hub, remaining.length ? remaining : keep);
  return results;
}

/**
 * CLI / shell EXIT entry:
 * node -e 'require(m).onHubCliExit(hub, JSON.parse(process.argv[2]))' mod hub '{...}'
 * Optional exitCode on the turn object improves hard-fail text.
 */
function onHubCliExit(hub, turn) {
  const start = Date.now();
  const result = ensureHubUserReply(hub, turn || {});

  // Turn is over — drop the hub's stale in-flight thinking entry so a later
  // stream for the same conversation can never replay this (or an older) turn's
  // output. Only the hub slug: a delegated agent's entry for this conversation
  // may still be live and must not be clobbered.
  if (turn && turn.conversationId) {
    try { clearThinking(hub, turn.conversationId, 'hub'); } catch (_err) { /* best-effort */ }
  }

  logEvent(hub, {
    event: 'hub_safety_on_exit',
    duration_ms: Math.round((Date.now() - start) * 100) / 100,
    conversation_id: turn?.conversationId,
    action: result.action || 'unknown'
  });

  return result;
}

module.exports = {
  DEFAULT_MAX_BLOB_CHARS,
  MAX_SILENT_RETRIES,
  archiveTurnPendingInboxMail,
  clearHubTurnRetry,
  clearPendingHubTurn,
  clearReservedReplyBody,
  conversationIdsFromSafetyResults,
  drainPendingHubTurns,
  ensureHubUserReply,
  extractFinalAssistantBlob,
  hubFailureSince,
  hubReplySince,
  hubTurnRetriesFile,
  isNoiseLine,
  isProcessNarrationBlock,
  isPushWorthySafetyAction,
  LAUNCH_ACK_KIND,
  markHubTurnRetryDispatched,
  MIN_BLOB_CHARS,
  MIN_RESERVED_BODY_CHARS,
  notifyConversationMutated,
  onHubCliExit,
  pendingHubTurnsFile,
  pendingRepliesDir,
  peekHubTurnRetry,
  prepareReservedReplyBody,
  promoteBlobToOutbox,
  readHubTurnRetries,
  readLogDelta,
  readPendingHubTurns,
  readReservedReplyBody,
  recordHubTurnFailure,
  recordPendingHubTurn,
  reservedReplyBodyPath,
  setOnConversationMutated,
  stdoutErrorSnippet,
  turnErrorSnippet,
  writePendingHubTurns,
};
