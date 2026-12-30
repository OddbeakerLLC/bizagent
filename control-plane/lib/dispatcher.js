const fs = require('fs');
const net = require('net');
const path = require('path');
const { spawn } = require('child_process');
const { agentsFromRegistry, appDir, loadHubEnv, loadRegistry } = require('./config');
const { writeJsonAtomic } = require('./atomic-state');
const { compileAgentCommand, getCliSettings, providerEntries } = require('./cli-config');
const {
  buildAgentTurnPrompt,
  buildHubTurnPrompt,
  ensureHubRuntimeCwd,
  ensureHubRuntimePrompt,
  compactHubSession,
  pickPendingConversationId,
  readHubTurnPendingFiles,
} = require('./hub-memory');
const { pendingMail, quarantineInboxMail, writeOutboxMessage } = require('./mail');
const { mailSubjectFrom, parseMailBody, parseMailFilename, mailV2Enabled } = require('./mail-format');
const safeMode = require('./safe-mode');
const { logEvent, logLatency, logError, appendLog } = require('./log');
const {
  appendMessage,
  createConversation,
  getActiveConversationId,
  getConversation,
  getGeneralConversation,
  getPendingAgentWorkConversationId,
  listConversations,
  postLaunchAck,
  postAgentCompletionNotice,
  recordCrossChatAlert,
  resolveConversationForMail,
  STATUS_ERROR_KIND,
  writeFileUnique,
} = require('./conversations');
const {
  clearHubTurnRetry,
  drainPendingHubTurns,
  markHubTurnRetryDispatched,
  notifyConversationMutated,
  onHubCliExit,
  peekHubTurnRetry,
  prepareReservedReplyBody,
  readPendingHubTurns,
  recordPendingHubTurn,
  reservedReplyBodyPath,
} = require('./hub-turn-safety');
const {
  classifyProviderError,
  formatProviderFailureMessage,
  nameProviderInClassification,
  isNonTransientKind,
  isTransientKind,
} = require('./provider-errors');
const { providerApiKey } = require('./provider-models');
const preflight = require('./preflight');
const ollamaFallback = require('./ollama-fallback');
const {
  clearThinking,
  recordThinking,
} = require('./thinking');

function hubDaemonSock(hub) {
  return path.join(hub, '.bizagent', 'hub.sock');
}

/**
 * Low-level NDJSON request to the warm hub-daemon socket.
 * Resolves parsed response or { ok:false, error }.
 */
function requestHubDaemon(hub, payload, opts = {}) {
  const sockPath = hubDaemonSock(hub);
  const connectMs = Math.max(100, Number(opts.connectTimeoutMs || 500));
  const turnMs = Math.max(1000, Number(opts.turnTimeoutMs || 5000));
  return new Promise((resolve) => {
    if (!fs.existsSync(sockPath)) {
      resolve({ ok: false, error: 'no_socket' });
      return;
    }
    let settled = false;
    const done = (result) => {
      if (settled) return;
      settled = true;
      try { socket.destroy(); } catch (_e) { /* ignore */ }
      resolve(result);
    };
    const socket = net.createConnection(sockPath);
    let buf = '';
    const connectTimer = setTimeout(() => done({ ok: false, error: 'connect_timeout' }), connectMs);
    const turnTimer = setTimeout(() => done({ ok: false, error: 'turn_timeout' }), turnMs);

    socket.setEncoding('utf8');
    socket.on('connect', () => {
      clearTimeout(connectTimer);
      socket.write(`${JSON.stringify(payload)}\n`);
    });
    socket.on('data', (chunk) => {
      buf += chunk;
      const nl = buf.indexOf('\n');
      if (nl < 0) return;
      const line = buf.slice(0, nl).trim();
      clearTimeout(turnTimer);
      try {
        done(JSON.parse(line));
      } catch (err) {
        done({ ok: false, error: `bad_response:${err.message}` });
      }
    });
    socket.on('error', (err) => {
      clearTimeout(connectTimer);
      clearTimeout(turnTimer);
      done({ ok: false, error: err.message || 'socket_error' });
    });
  });
}

/**
 * Ask the warm hub-daemon to process pending hub mail.
 * Resolves { ok, via:'warm', ... } or { ok:false, error } on connect/timeout/busy.
 */
function requestWarmHubTurn(hub, opts = {}) {
  const connectMs = Math.max(100, Number(opts.connectTimeoutMs || 500));
  const turnMs = Math.max(5000, Number(opts.turnTimeoutMs || 600000));
  return requestHubDaemon(
    hub,
    {
      type: 'turn',
      requestId: `${Date.now()}-${Math.random().toString(16).slice(2, 8)}`,
      // Silent-retry drain (2026-12-18): the queued retry's conversation has no
      // pending inbox mail left for the daemon to re-derive — pass the
      // conversation explicitly so the warm turn answers the right chat.
      conversationId: opts.conversationId || undefined,
    },
    { connectTimeoutMs: connectMs, turnTimeoutMs: turnMs },
  ).then((msg) => {
    if (msg.error && !msg.type && msg.ok === false) {
      return { ...msg, via: undefined };
    }
    return {
      ...msg,
      via: 'warm',
      ok: !!msg.ok || msg.action === 'reserved-body' || msg.action === 'ok-existing',
    };
  });
}

/**
 * Ask the warm hub-daemon to abort its in-flight CLI turn (if any).
 * Does not shut down the daemon process.
 */
function requestWarmHubCancel(hub, opts = {}) {
  const connectMs = Math.max(100, Number(opts.connectTimeoutMs || 500));
  const turnMs = Math.max(500, Number(opts.turnTimeoutMs || 3000));
  return requestHubDaemon(
    hub,
    {
      type: 'cancel',
      requestId: `${Date.now()}-${Math.random().toString(16).slice(2, 8)}`,
    },
    { connectTimeoutMs: connectMs, turnTimeoutMs: turnMs },
  ).then((msg) => ({
    ...msg,
    via: 'warm',
    ok: !!msg.ok,
  }));
}

function nowIso() {
  return new Date().toISOString();
}

/**
 * Get conversation_id for hub dispatch.
 * ALWAYS returns a valid conversation_id — never null.
 * Uses the shared resolver (conversations.resolveConversationForMail via
 * pickPendingConversationId) so route-time stamping and turn-time choice agree.
 * Newest operator/user console mail wins (the chat they are waiting in);
 * else oldest pending mail with a conversation_id (FIFO agent reports).
 */
function getHubConversationId(hub) {
  try {
    const picked = pickPendingConversationId(hub);
    if (picked) return picked;
  } catch (_err) {
    /* ignore */
  }

  // Second: in-flight originating turn (if any)
  try {
    const { getOriginatingConversationId } = require('./conversations');
    const originating = getOriginatingConversationId(hub);
    if (originating) return originating;
  } catch (_err) {
    /* ignore */
  }

  // Third: active conversation (longer TTL)
  const activeId = getActiveConversationId(hub, 24 * 60 * 60 * 1000); // 24h TTL
  if (activeId) return activeId;

  // Fourth: pinned General, then System conversation (always-warm guarantee)
  try {
    const general = getGeneralConversation(hub);
    if (general) return general.id;
  } catch (_err) {
    /* ignore */
  }
  const sysConv = createConversation(hub, 'System');
  return sysConv.id;
}

/** @deprecated Use getHubConversationId() which always returns a valid id */
function getRecentHubInboxMessage(hub) {
  return getHubConversationId(hub);
}

function logByteOffset(file) {
  try {
    if (!fs.existsSync(file)) return 0;
    return fs.statSync(file).size;
  } catch (_err) {
    return 0;
  }
}

function readLogTail(file, maxBytes = 2500) {
  try {
    if (!fs.existsSync(file)) return '';
    const stat = fs.statSync(file);
    const size = stat.size;
    if (size === 0) return '';
    const buffer = Buffer.alloc(Math.min(maxBytes, size));
    const fd = fs.openSync(file, 'r');
    fs.readSync(fd, buffer, 0, buffer.length, Math.max(0, size - maxBytes));
    fs.closeSync(fd);
    return buffer.toString('utf8').trim();
  } catch (_err) {
    return '';
  }
}

function readStderrTail(stderrFile, maxBytes = 2500) {
  return readLogTail(stderrFile, maxBytes);
}

/**
 * Resolve a conversation to show operator-facing agent failures.
 * Same shared resolver as route-time stamping: explicit id → the chat that
 * dispatched this slug's work → the chat bound to the sender product → General
 * → active chat → most recently updated conversation.
 */
function resolveAlertConversationId(hub, conversationId, slug) {
  try {
    const resolved = resolveConversationForMail(hub, {
      from: slug || 'hub',
      to: 'hub',
      conversationId,
    });
    if (resolved.conversationId && getConversation(hub, resolved.conversationId)) {
      return resolved.conversationId;
    }
  } catch (_err) {
    /* ignore */
  }
  try {
    const list = listConversations(hub) || [];
    if (list.length) {
      const sorted = [...list].sort((a, b) =>
        String(b.updated_at || b.created_at || '').localeCompare(
          String(a.updated_at || a.created_at || ''),
        ),
      );
      if (sorted[0] && sorted[0].id) return sorted[0].id;
    }
  } catch (_err) {
    /* ignore */
  }
  return null;
}

/** Shell EXIT + Node child.exit can both fire — suppress duplicate alerts. */
function shouldSkipDuplicateAgentError(hub, slug, exitCode, kind) {
  const stampPath = path.join(hub, '.bizagent', 'last-agent-error.json');
  const now = Date.now();
  try {
    if (fs.existsSync(stampPath)) {
      const prev = JSON.parse(fs.readFileSync(stampPath, 'utf8'));
      if (
        prev &&
        prev.slug === slug &&
        Number(prev.exitCode) === Number(exitCode) &&
        prev.kind === kind &&
        now - Number(prev.ts || 0) < 45000
      ) {
        return true;
      }
    }
  } catch (_err) {
    /* ignore */
  }
  try {
    fs.mkdirSync(path.dirname(stampPath), { recursive: true });
    writeJsonAtomic(stampPath, { slug, exitCode, kind, ts: now });
  } catch (_err) {
    /* ignore */
  }
  return false;
}

// --- Iteration-cap notify (2026-10-25) -------------------------------------
// When an agent burns its whole tool-iteration budget (often a degenerate
// identical-tool-call loop), tell the hub once per slug per hour. Cap exits
// are code 0, so this is detected from log tails regardless of exit code.

const ITERATION_CAP_NOTIFY_WINDOW_MS = 60 * 60 * 1000;
const ITERATION_CAP_MARKER = /stopped after (\d+) tool iterations/;

function iterationCapNotifyStatePath(hub, slug) {
  return path.join(appDir(hub), `iteration-cap-notify-${slug}.json`);
}

/** Debounce: at most one iteration-cap mail per slug per hour. */
function shouldNotifyIterationCap(hub, slug, now = Date.now()) {
  const statePath = iterationCapNotifyStatePath(hub, slug);
  try {
    const prev = JSON.parse(fs.readFileSync(statePath, 'utf8'));
    if (
      prev &&
      prev.slug === slug &&
      now - Number(prev.ts || 0) < ITERATION_CAP_NOTIFY_WINDOW_MS
    ) {
      return false;
    }
  } catch (_err) {
    /* no state yet */
  }
  try {
    fs.mkdirSync(path.dirname(statePath), { recursive: true });
    writeJsonAtomic(statePath, { slug, ts: now });
  } catch (_err) {
    /* ignore */
  }
  return true;
}

/** Last N distinct `→ tool …` progress lines from a dispatch log tail. */
function lastDistinctToolCalls(logTail, limit = 3) {
  const seen = [];
  const lines = String(logTail || '').split('\n');
  for (let i = lines.length - 1; i >= 0 && seen.length < limit; i -= 1) {
    const idx = lines[i].indexOf('→ ');
    if (idx === -1) continue;
    const call = lines[i].slice(idx).trim();
    if (!call || seen.includes(call)) continue;
    seen.push(call);
  }
  return seen.reverse();
}

/**
 * defer-wake marker. Legacy mail carries `kind: defer-wake` frontmatter; v2
 * mail has no frontmatter, so the conventional `wake:` subject prefix
 * (scripts/defer.sh usage) is the marker.
 */
function isDeferWakeMail(file) {
  try {
    const text = fs.readFileSync(file, 'utf8');
    if (parseMailFilename(path.basename(file))) {
      return /^wake:/i.test(parseMailBody(text).subject);
    }
    const kindLine = text.match(/^kind:\s*(.+?)\s*$/m);
    return !!(kindLine && kindLine[1].trim() === 'defer-wake');
  } catch (_err) {
    return false;
  }
}

/** Best-effort task hint: subject of the slug's newest pending inbox mail. */
function iterationCapTaskHint(hub, slug) {
  try {
    const files = pendingMail(hub, slug) || [];
    for (let i = files.length - 1; i >= 0; i -= 1) {
      const body = fs.readFileSync(files[i], 'utf8');
      const subj = mailSubjectFrom(body, path.basename(files[i]));
      if (subj) return subj;
    }
  } catch (_err) {
    /* ignore */
  }
  return '(turn prompt already cleaned up — see dispatch-<slug>.log)';
}

/**
 * Detect the iteration-cap marker in a dispatch's log tails and write one
 * debounced mail to the hub inbox (from the agent slug). Best-effort — never
 * blocks dispatch. Returns true when a mail was written.
 */
function notifyIterationCap(hub, slug) {
  try {
    const stdoutTail = readLogTail(
      path.join(hub, 'logs', `dispatch-${slug}.log`),
      20000,
    );
    const stderrTail = readStderrTail(
      path.join(hub, 'logs', `dispatch-${slug}.stderr`),
      20000,
    );
    const match = `${stdoutTail}\n${stderrTail}`.match(ITERATION_CAP_MARKER);
    if (!match) return false;
    if (!shouldNotifyIterationCap(hub, slug)) return false;
    const calls = lastDistinctToolCalls(stdoutTail, 3);
    const body = [
      `Agent \`${slug}\` hit the tool iteration cap (${match[1]} iterations) without finishing its turn.`,
      `Task: ${iterationCapTaskHint(hub, slug)}`,
      calls.length
        ? `Last distinct tool calls:\n${calls.map((c) => `- ${c}`).join('\n')}`
        : 'Last distinct tool calls: (none found in log tail)',
    ].join('\n');
    writeOutboxMessage(hub, {
      from: slug,
      to: 'hub',
      subject: `iteration-cap hit: ${slug}`,
      body,
    });
    try {
      logEvent(hub, {
        event: 'iteration_cap_notify',
        slug,
        iterations: Number(match[1]),
      });
    } catch (_err) {
      /* ignore */
    }
    return true;
  } catch (_err) {
    return false;
  }
}

const RECENT_ERRORS_LIMIT = 20;

function recentErrorsFile(hub) {
  return path.join(appDir(hub), 'recent-errors.json');
}

/**
 * Stable key for a recent-error card. Must match `bannerErrorKey()` in
 * control-plane/public/app.js — the console uses it for banner dismissal and
 * for skipping a chat bubble that the banner is already showing.
 */
function bannerErrorKey(entry) {
  return `${entry.slug || ''}|${entry.ts || ''}|${entry.title || ''}`;
}

/**
 * Ring buffer of recent classified agent/hub errors, surfaced by the console
 * health banner (operator request 2026-10-21: connection / rate-limit /
 * provider errors should be visible at the top of the page, not only as
 * in-chat status messages). Best-effort — never blocks dispatch.
 */
function recordRecentError(hub, entry) {
  try {
    let list = [];
    try { list = JSON.parse(fs.readFileSync(recentErrorsFile(hub), 'utf8')); } catch (_err) { /* first */ }
    if (!Array.isArray(list)) list = [];
    list.push(entry);
    fs.mkdirSync(path.dirname(recentErrorsFile(hub)), { recursive: true });
    writeJsonAtomic(recentErrorsFile(hub), list.slice(-RECENT_ERRORS_LIMIT));
  } catch (_err) { /* ignore */ }
}

/** Recent errors, newest first, within the last `maxAgeMs` (default 24h). */
function readRecentErrors(hub, maxAgeMs = 24 * 60 * 60 * 1000) {
  try {
    const list = JSON.parse(fs.readFileSync(recentErrorsFile(hub), 'utf8'));
    const cutoff = Date.now() - maxAgeMs;
    return (Array.isArray(list) ? list : [])
      .filter((e) => e && Number(e.ts || 0) >= cutoff)
      .slice(-RECENT_ERRORS_LIMIT)
      .reverse();
  } catch (_err) {
    return [];
  }
}

/**
 * Notify the operator in the web console when an agent (or hub cold path) fails.
 * Posts a status error into the active chat so credit/quota failures are never log-only.
 */
function recordAgentError(hub, slug, exitCode, stderrTail, conversationId) {
  const stdoutTail = readLogTail(
    path.join(hub, 'logs', `dispatch-${slug}.log`),
    2500,
  );
  // Iteration-cap notify (2026-10-25): cap exits are code 0, so this also
  // runs from notifyAgentExitFromLogs on every exit regardless of code.
  try { notifyIterationCap(hub, slug); } catch (_err) { /* ignore */ }
  const combined = [stderrTail, stdoutTail].filter(Boolean).join('\n');
  // Classify the real error output (stderr) first. The stdout log is the
  // agent's own transcript — thinking/tool output can mention "rate limit",
  // "429", or API keys without any provider error, which misclassified real
  // failures as provider errors (2026-10-19 operator report). Only fall back
  // to the transcript when stderr contributed nothing at all.
  let classified = classifyProviderError(stderrTail) ||
    (stderrTail ? null : classifyProviderError(combined));
  const kind = classified ? classified.kind : 'error';
  // CR 2026-11-21 major 1: the dedupe window (45 s) suppresses duplicate
  // RECORDING (shell EXIT + Node exit double-fire), but callers still need the
  // classified kind to decide hold-vs-backoff. Returning undefined here made
  // isNonTransientKind(undefined) === false, so a repeating non-transient
  // failure went back on the retry ladder — defeating the hold.
  if (shouldSkipDuplicateAgentError(hub, slug, exitCode, kind)) return kind;

  // Provider queue (2026-10-23): every failed turn also feeds the
  // per-provider consecutive-failure counter (exponential backoff, then a
  // hold + one-time operator notice instead of retry-looping forever).
  let provider = '';
  let queueHold = null;
  let consecutive = 0;
  try {
    const registry = loadRegistry(hub);
    provider = agentProvider(registry, slug);
    if (classified && classified.kind === 'rate_limit') {
      markRateLimitCooldown(hub, rateLimitCooldownSecs(registry), provider);
      classified = nameProviderInClassification(classified, provider);
    }
    const q = recordProviderFailure(hub, registry, provider, kind);
    consecutive = Number(q.consecutive || 0);
    if (q.justHeld) queueHold = q;
    // Provider flakiness (2026-11-21 incident review): transient failures
    // arm a rotation onto the next configured provider after 2 strikes.
    if (isTransientKind(kind)) {
      try { maybeArmProviderRotation(hub, slug, provider, consecutive); } catch (_err) { /* ignore */ }
    }
  } catch (_err) { /* best-effort */ }

  // Hub-only Ollama fallback: paid provider reachable but refused (credits /
  // auth / model). Background — classifies, checks Ollama, activates the
  // launch-time override, and tells the operator what to fix. Never for
  // product agents, never a network outage.
  try {
    ollamaFallback.maybeTriggerFallback(hub, { slug, text: stderrTail || combined });
  } catch (_err) { /* ignore */ }

  // Auth failure loops (2026-11-21 incident review): never retry-loop an auth
  // failure — hold the mail (non-transient path below) and ask the operator
  // for a fresh key via a DGen form-request (debounced 1/day/slug).
  if (kind === 'auth') {
    try { maybeEmitAuthFormRequest(hub, slug, provider); } catch (_err) { /* ignore */ }
  }
  // Context overflow on a hub turn: auto-compact the conversation history and
  // retry once (guarded — never a compact/retry loop).
  if (kind === 'context_overflow' && slug === 'hub' && conversationId) {
    try { armContextOverflowRetry(hub, conversationId); } catch (_err) { /* ignore */ }
  }

  const errorMsg = formatProviderFailureMessage({
    slug,
    exitCode,
    text: combined,
    classified,
  });

  const cid = resolveAlertConversationId(hub, conversationId, slug);

  // One-time notice when a provider's queue transitions into the held state
  // (operator request 2026-10-23: hold the mail and say so, never loop).
  if (queueHold && cid) {
    const holdEntry = {
      ts: Date.now(),
      slug,
      exitCode,
      kind: 'dispatch_held',
      title: `Provider queue held (${provider || 'fleet'})`,
      summary: `${queueHold.consecutive} consecutive failures — pending mail held, no more auto-retries.`,
      fix: 'Fix the provider, then have the hub resume the queue.',
      conversationId: cid || '',
    };
    try {
      const holdMsg = [
        `**Provider queue: pending mail held for \`${provider || 'fleet'}\`**`,
        '',
        `${queueHold.consecutive} consecutive failed turns (last kind: ${queueHold.lastKind || 'error'}). Pending mail for agents on this provider is held — no more automatic retries until it is resumed.`,
        '',
        '**Fix:** Resolve the provider issue, then tell the hub to resume the queue — it clears the hold and re-dispatches the held mail. The hold also auto-resumes on its own after the cooldown (15 min by default) or on the next successful call to this provider.',
      ].join('\n');
      // Loud on trip (2026-11-14 operator request): the hold notice must be
      // a real chat message in the bound conversation, not only a
      // dismissible banner card — so NO error_key here (an error_key would
      // let the banner-dedupe suppress this bubble while the card shows).
      appendMessage(hub, cid, 'status', holdMsg, { kind: STATUS_ERROR_KIND });
      notifyConversationMutated(hub, cid);
    } catch (_err) { /* ignore */ }
    try {
      recordRecentError(hub, holdEntry);
    } catch (_err) { /* ignore */ }
  }

  // Operator request (2026-10-21): feed the console health banner so recent
  // connection / rate-limit / provider errors are visible at the top of the
  // page even when the operator is in another conversation.
  const recentEntry = {
    ts: Date.now(),
    slug,
    exitCode,
    kind,
    title: classified ? classified.title : 'Agent failure',
    summary: classified ? classified.summary : 'The run ended without a clean success.',
    fix: classified ? classified.fix : `See logs/dispatch-${slug}.log`,
    conversationId: cid || '',
  };
  // Provider flakiness (2026-11-21 incident review): a single transient blip
  // (rate limit / network / parse) stays log-only — the card + chat bubble
  // escalate only after N consecutive failures (or when the queue holds).
  const TRANSIENT_CARD_THRESHOLD = 3;
  const escalateCard = !isTransientKind(kind)
    || consecutive >= TRANSIENT_CARD_THRESHOLD
    || !!queueHold;
  if (escalateCard) {
    try {
      recordRecentError(hub, recentEntry);
    } catch (_err) { /* ignore */ }
  }

  const dateStr = require('./local-time').localDateString();
  const subject = classified
    ? classified.kind === 'credits'
      ? 'LLM credits exhausted'
      : classified.title.slice(0, 60)
    : 'agent error';

  // Primary: status error in the console conversation (visible immediately on poll).
  let postedToChat = false;
  if (cid && escalateCard) {
    try {
      // Same key as the banner card (chat skips the bubble while the banner is
      // showing it; the chat is the fallback when the banner is not).
      appendMessage(hub, cid, 'status', errorMsg, { kind: STATUS_ERROR_KIND, error_key: bannerErrorKey(recentEntry) });
      postedToChat = true;
      try {
        notifyConversationMutated(hub, cid);
      } catch (_err) {
        /* detached shell has no WS push — poll still picks it up */
      }
    } catch (_err) {
      postedToChat = false;
    }
    // Operator is in a different conversation: leave a lightweight one-line
    // "error waiting in <conversation>" indicator there (never the full dump).
    try {
      const activeNow = getActiveConversationId(hub);
      if (activeNow && activeNow !== cid) {
        recordCrossChatAlert(hub, cid, slug, subject);
      }
    } catch (_err) {
      /* ignore */
    }
  }

  // Backup path: user inbox (relayed on next CP tick) if direct append failed.
  if (cid && escalateCard && !postedToChat) {
    try {
      writeFileUnique(path.join(hub, 'user', 'inbox'), `${dateStr}-cp-agent-error`, [
        '---',
        'from: hub',
        'to: user',
        `date: ${dateStr}`,
        `subject: ${subject}`,
        `conversation_id: ${cid}`,
        '---',
        '',
        errorMsg,
      ].join('\n'));
    } catch (_err) {
      /* ignore */
    }
  }

  // No chat at all: queue for hub so PTL can relay once operator is back.
  if (!cid && escalateCard) {
    try {
      writeFileUnique(path.join(hub, 'inbox'), `${dateStr}-cp-agent-error-${slug}`, [
        '---',
        'from: control-plane',
        'to: hub',
        `date: ${dateStr}`,
        `subject: ${subject}`,
        '---',
        '',
        errorMsg,
        '',
        'Relay a short notice to the operator if appropriate.',
      ].join('\n'));
    } catch (_err) {
      /* ignore */
    }
  }

  // Always journal for ops trail
  try {
    const journalDir = path.join(hub, 'journal');
    fs.mkdirSync(journalDir, { recursive: true });
    const journalFile = path.join(journalDir, `${dateStr}.md`);
    const incident = `- [Incident] agent \`${slug}\` exit ${exitCode} (${kind}): ${
      classified ? classified.title : 'see dispatch logs'
    }\n`;
    if (!fs.existsSync(journalFile)) {
      fs.writeFileSync(journalFile, `# ${dateStr}\n\n${incident}`, 'utf8');
    } else {
      fs.appendFileSync(journalFile, incident, 'utf8');
    }
  } catch (_err) {
    /* ignore */
  }

  try {
    logEvent(hub, {
      event: 'agent_error',
      status: 'error',
      slug,
      exit_code: exitCode,
      kind,
      conversation_id: cid || '',
      message: classified ? classified.title : `exit ${exitCode}`,
    });
  } catch (_err) {
    /* ignore */
  }
  return kind;
}

/**
 * CLI helper for shell wrappers after non-zero agent exit (detached children
 * do not always deliver Node 'exit' to the long-lived control plane).
 */
function notifyAgentExitFromLogs(hub, slug, exitCode) {
  // Successful turn: clear the provider queue's backoff/hold for this
  // agent's provider (2026-10-23 provider queue), reset the watchdog strike
  // counter and any provider-rotation override, and feed repeat-loop
  // detection (a clean exit over still-pending mail is a no-op turn).
  if (Number(exitCode) === 0) {
    try {
      recordProviderSuccess(hub, agentProvider(loadRegistry(hub), slug));
    } catch (_err) { /* best-effort */ }
    try { noteWatchdogRecovery(hub, slug); } catch (_err) { /* ignore */ }
    try { clearProviderRotation(hub, slug); } catch (_err) { /* ignore */ }
    try { noteCleanTurnExit(hub, slug); } catch (_err) { /* ignore */ }
    return;
  }
  // Operator hard-stop: suppress failure chatter + hard-fail re-dispatch.
  if (wasOperatorStopped(hub, slug)) {
    try {
      logEvent(hub, {
        event: 'operator_stop_exit',
        slug,
        exit_code: exitCode,
        t: nowIso(),
      });
    } catch (_err) { /* ignore */ }
    return;
  }
  const stderrTail = readStderrTail(
    path.join(hub, 'logs', `dispatch-${slug}.stderr`),
  );
  const failedKind = recordAgentError(hub, slug, exitCode, stderrTail, null);
  // Failed turn: do not let its fresh dispatch markers pin the inbox for the
  // whole lease — shorten them to the failure backoff so the dispatcher
  // retries automatically (operator report 2026-10-21, "green light" bug).
  // Non-transient failures (model missing / auth / context overflow) must NOT
  // retry-loop — the mail stays held for the operator instead (2026-11-21).
  // Retryable failures repeat-count too (2026-12-06 relaunch cap): 3 failed
  // turns over the same pending mail trip the repeat-loop hold instead of
  // retrying forever.
  if (!isNonTransientKind(failedKind)) {
    let failedHold = false;
    try { failedHold = !!(noteFailedTurnExit(hub, slug) || {}).held; } catch (_err) { /* ignore */ }
    if (!failedHold) {
      try {
        backoffFailedDispatch(hub, slug, agentRetrySecs(hub));
      } catch (_err) { /* ignore */ }
    }
  }
}

function rateLimitCooldownFile(hub, provider = '') {
  // Per-provider cooldowns (2026-10-22): one file per provider so a Venice 429
  // no longer idles agents on other providers. The unnamed file is the
  // fleet-wide fallback for providers we cannot identify from the model string.
  const name = provider
    ? `rate-limit-cooldown-${provider}.json`
    : 'rate-limit-cooldown.json';
  return path.join(appDir(hub), name);
}

/**
 * Registry settings.dispatch.rate_limit_cooldown_secs (default 120, clamp 30–3600).
 * On the first rate-limit error every dispatch (hub + product agents) pauses
 * for this long before any turn may launch again.
 */
function rateLimitCooldownSecs(registry) {
  const dispatch = (registry && registry.settings && registry.settings.dispatch) || {};
  const n = Number(dispatch.rate_limit_cooldown_secs);
  if (!Number.isFinite(n)) return 120;
  return Math.max(30, Math.min(3600, Math.floor(n)));
}

/**
 * Registry settings.dispatch.recent_error_ttl_secs (default 300, clamp 30–86400).
 * How long a recent-error entry stays visible in the console health banner
 * (operator request 2026-10-23: 5 minutes by default, not 24h).
 */
function recentErrorTtlSecs(registry) {
  const dispatch = (registry && registry.settings && registry.settings.dispatch) || {};
  const n = Number(dispatch.recent_error_ttl_secs);
  if (!Number.isFinite(n)) return 300;
  return Math.max(30, Math.min(24 * 3600, Math.floor(n)));
}

/**
 * Record/extend a per-provider rate-limit cooldown. Each new rate-limit error
 * pushes the pause out (max of existing until vs now+secs) so repeated 429s
 * keep that provider stopped instead of retry-storming it. An empty provider
 * marks the fleet-wide fallback file, which gates every launch.
 */
function markRateLimitCooldown(hub, secs = 120, provider = '') {
  const target = rateLimitCooldownFile(hub, provider);
  const now = Math.floor(Date.now() / 1000);
  let until = now + secs;
  try {
    const prev = JSON.parse(fs.readFileSync(target, 'utf8'));
    if (prev && Number(prev.until || 0) > until) until = Number(prev.until);
  } catch (_err) { /* first cooldown */ }
  try {
    fs.mkdirSync(path.dirname(target), { recursive: true });
    writeJsonAtomic(target, { provider: provider || 'fleet', until, secs, at: now, t: nowIso() });
  } catch (_err) { /* best-effort */ }
  try {
    logEvent(hub, {
      event: 'rate_limit_cooldown',
      provider: provider || 'fleet',
      until_epoch: until,
      secs: until - now,
      t: nowIso(),
    });
  } catch (_err) { /* ignore */ }
  return until - now;
}

/** Seconds remaining in a provider's rate-limit cooldown (0 = clear). */
function rateLimitCooldownRemaining(hub, provider = '') {
  try {
    const data = JSON.parse(fs.readFileSync(rateLimitCooldownFile(hub, provider), 'utf8'));
    const until = Number(data.until || 0);
    if (!until) return 0;
    return Math.max(0, until - Math.floor(Date.now() / 1000));
  } catch (_err) {
    return 0;
  }
}

/**
 * Max remaining cooldown across all per-provider files (0 = all clear).
 * Used by /api/health so the banner still shows while any bucket is paused.
 */
function maxRateLimitCooldownRemaining(hub) {
  let max = 0;
  let entries;
  try {
    entries = fs.readdirSync(appDir(hub));
  } catch (_err) {
    return 0;
  }
  for (const entry of entries) {
    const match = /^rate-limit-cooldown(?:-(.+))?\.json$/.exec(entry);
    if (!match) continue;
    const secs = rateLimitCooldownRemaining(hub, match[1] || '');
    if (secs > max) max = secs;
  }
  return max;
}

// --- Provider dispatch queue (2026-10-23 operator request) -------------------
// Per-provider serialized dispatch with exponential backoff on consecutive
// failures (default ladder 60s → 120s → 300s → 900s cap) and a max-retry
// limit that HOLDS the provider's pending mail and notifies the operator
// once, instead of retry-looping forever. State lives in
// .bizagent/provider-queue/<provider>.json; a successful turn on the
// provider clears backoff + hold; the operator (via the hub) can resume a
// held queue explicitly.
function failureBackoffLadder(registry) {
  const dispatch = (registry && registry.settings && registry.settings.dispatch) || {};
  const raw = Array.isArray(dispatch.failure_backoff_secs) ? dispatch.failure_backoff_secs : null;
  const list = (raw && raw.length ? raw : [60, 120, 300, 900])
    .map((n) => Math.max(10, Math.min(24 * 3600, Math.floor(Number(n) || 0))))
    .filter((n) => n > 0);
  return list.length ? list : [60, 120, 300, 900];
}

function maxProviderFailures(registry) {
  const dispatch = (registry && registry.settings && registry.settings.dispatch) || {};
  const n = Number(dispatch.max_provider_failures);
  if (!Number.isFinite(n)) return 5;
  return Math.max(1, Math.min(20, Math.floor(n)));
}

/**
 * How long a held provider queue stays held before it auto-resumes
 * (2026-11-14 operator request: a hold must never latch forever — the
 * 2026-10-23 hold silently pinned pending mail until a manual resume and the
 * operator lost hours). settings.dispatch.hold_cooldown_secs, default
 * 900 (15 min), clamp 60–24h. A successful turn on the provider also clears
 * the hold immediately (recordProviderSuccess).
 */
function holdCooldownSecs(registry) {
  const dispatch = (registry && registry.settings && registry.settings.dispatch) || {};
  const n = Number(dispatch.hold_cooldown_secs);
  if (!Number.isFinite(n)) return 900;
  return Math.max(60, Math.min(24 * 3600, Math.floor(n)));
}

/**
 * Minimum spacing between two launches on the same provider — the "API queue"
 * (operator clarification 2026-10-23: a 0.5 second delay between API calls).
 * settings.dispatch.api_min_interval_ms, default 500, clamp 0–60000.
 */
function apiMinIntervalMs(registry) {
  const dispatch = (registry && registry.settings && registry.settings.dispatch) || {};
  const n = Number(dispatch.api_min_interval_ms);
  if (!Number.isFinite(n)) return 500;
  return Math.max(0, Math.min(60000, Math.floor(n)));
}

function providerQueueFile(hub, provider) {
  return path.join(appDir(hub), 'provider-queue', `${provider || 'fleet'}.json`);
}

function readProviderQueueState(hub, provider) {
  try {
    const s = JSON.parse(fs.readFileSync(providerQueueFile(hub, provider), 'utf8'));
    return s && typeof s === 'object' ? s : {};
  } catch (_err) {
    return {};
  }
}

function writeProviderQueueState(hub, provider, state) {
  try {
    fs.mkdirSync(path.dirname(providerQueueFile(hub, provider)), { recursive: true });
    writeJsonAtomic(providerQueueFile(hub, provider), state);
  } catch (_err) { /* best-effort */ }
}

/**
 * Throttled visibility for queue-gated skips (2026-11-28 freeze review).
 *
 * The 2026-11-28 incident: the hub's provider (venice) climbed the failure
 * ladder to a 900s backoff and the dispatcher silently skipped every hub
 * launch for ~15 minutes — pending operator mail queued with no dispatch, no
 * log line, no banner (holds surface; backoffs did not). Log one throttled
 * event per provider per minute so the state is diagnosable in structured.log.
 */
const backoffSkipLoggedAt = new Map(); // provider -> last log ts (ms)
function noteProviderBackoffSkip(hub, provider, gate, slug) {
  if (!gate || gate.held) return; // holds already surface via banner + skip counter
  const now = Date.now();
  const last = backoffSkipLoggedAt.get(provider) || 0;
  if (now - last < 60 * 1000) return;
  backoffSkipLoggedAt.set(provider, now);
  try {
    logEvent(hub, {
      event: 'dispatch_skipped_provider_backoff',
      slug: slug || '',
      provider: provider || '',
      backoff_remaining_secs: Number(gate.backoffRemaining || 0),
      consecutive: Number(gate.consecutive || 0),
      t: nowIso(),
    });
  } catch (_err) { /* best-effort */ }
}

/**
 * Providers currently gating dispatch (held OR in failure backoff) for the
 * health payload / banner. Expired holds are auto-resumed here, mirroring
 * listHeldProviderQueues, so stale state never lingers in the UI.
 */
function listProviderQueueBackoffs(hub, registry) {
  const dir = path.join(appDir(hub), 'provider-queue');
  let entries;
  try {
    entries = fs.readdirSync(dir);
  } catch (_err) {
    return [];
  }
  const now = Math.floor(Date.now() / 1000);
  const cooldown = holdCooldownSecs(registry || loadRegistry(hub));
  const out = [];
  for (const entry of entries) {
    const match = /^([a-z0-9_-]+)\.json$/.exec(entry);
    if (!match) continue;
    const provider = match[1];
    const s = readProviderQueueState(hub, provider);
    const heldAt = Number(s.heldAt || 0);
    const held = !!s.held && !(heldAt && now - heldAt >= cooldown);
    const backoffRemaining = Math.max(0, Number(s.backoffUntil || 0) - now);
    if (!held && backoffRemaining <= 0) continue;
    out.push({
      provider,
      held,
      backoff_remaining_secs: backoffRemaining,
      consecutive: Number(s.consecutive || 0),
    });
  }
  return out.sort((a, b) => b.backoff_remaining_secs - a.backoff_remaining_secs);
}

/** Dispatch gate for a provider: { held, backoffRemaining, consecutive }. */
function providerQueueGate(hub, provider) {
  let s = readProviderQueueState(hub, provider);
  const now = Math.floor(Date.now() / 1000);
  // Self-clearing hold (2026-11-14): a hold older than the cooldown
  // auto-resumes so it can never latch forever. The next dispatch tick then
  // retries the provider naturally; another failure ladder re-holds it.
  if (s.held && s.heldAt && now - Number(s.heldAt) >= holdCooldownSecs(loadRegistry(hub))) {
    autoResumeProviderQueue(hub, provider, s);
    s = readProviderQueueState(hub, provider);
  }
  return {
    held: !!s.held,
    backoffRemaining: Math.max(0, Number(s.backoffUntil || 0) - now),
    consecutive: Number(s.consecutive || 0),
  };
}

/**
 * Auto-resume an expired hold (cooldown elapsed). Clears the hold and logs
 * one `provider_queue_auto_resumed` event; the failed-turn counters reset so
 * the provider gets a clean retry window.
 */
function autoResumeProviderQueue(hub, provider, prevState) {
  const now = Math.floor(Date.now() / 1000);
  writeProviderQueueState(hub, provider, {
    provider: provider || 'fleet',
    consecutive: 0,
    backoffUntil: 0,
    held: false,
    heldAt: 0,
    skipped: Number((prevState && prevState.skipped) || 0),
    auto_resumed: true,
    resumedAt: now,
    lastT: nowIso(),
  });
  try {
    logEvent(hub, {
      event: 'provider_queue_auto_resumed',
      provider: provider || 'fleet',
      held_for_secs: prevState && prevState.heldAt ? now - Number(prevState.heldAt) : 0,
      t: nowIso(),
    });
  } catch (_err) { /* ignore */ }
}

/**
 * Count a launch skipped because the provider queue is HELD (not just
 * backing off) — feeds the UI banner's "N launches skipped" figure.
 */
function noteQueueHoldSkip(hub, provider) {
  try {
    const s = readProviderQueueState(hub, provider);
    if (!s.held) return;
    writeProviderQueueState(hub, provider, { ...s, skipped: Number(s.skipped || 0) + 1 });
  } catch (_err) { /* best-effort */ }
}

/**
 * Held provider queues for the UI banner / /api/health. Expired holds
 * (cooldown elapsed) are auto-resumed here too, so the banner clears even
 * when no pending mail keeps the dispatch gate checking that provider.
 */
function listHeldProviderQueues(hub, registry) {
  const dir = path.join(appDir(hub), 'provider-queue');
  let entries;
  try {
    entries = fs.readdirSync(dir);
  } catch (_err) {
    return [];
  }
  const now = Math.floor(Date.now() / 1000);
  const cooldown = holdCooldownSecs(registry);
  const holds = [];
  for (const entry of entries) {
    const match = /^([a-z0-9_-]+)\.json$/.exec(entry);
    if (!match) continue;
    const provider = match[1];
    const s = readProviderQueueState(hub, provider);
    if (!s.held) continue;
    const heldAt = Number(s.heldAt || 0);
    if (heldAt && now - heldAt >= cooldown) {
      autoResumeProviderQueue(hub, provider, s);
      continue;
    }
    holds.push({
      provider,
      consecutive: Number(s.consecutive || 0),
      held_at: heldAt,
      held_for_secs: heldAt ? Math.max(0, now - heldAt) : 0,
      cooldown_remaining_secs: heldAt ? Math.max(0, cooldown - (now - heldAt)) : cooldown,
      skipped: Number(s.skipped || 0),
      last_kind: s.lastKind || '',
    });
  }
  return holds;
}

/**
 * Record one failed turn for `provider`. Returns the new state including
 * justHeld (true only on the transition into the held state, so the
 * operator is notified once, not on every further failure).
 */
function recordProviderFailure(hub, registry, provider, kind) {
  const now = Math.floor(Date.now() / 1000);
  const prev = readProviderQueueState(hub, provider);
  const consecutive = Number(prev.consecutive || 0) + 1;
  const ladder = failureBackoffLadder(registry);
  const backoff = ladder[Math.min(consecutive - 1, ladder.length - 1)] || ladder[ladder.length - 1];
  const held = consecutive >= maxProviderFailures(registry) ? true : !!prev.held;
  const next = {
    provider: provider || 'fleet',
    consecutive,
    backoffUntil: now + backoff,
    held,
    heldAt: held ? Number(prev.heldAt || 0) || now : 0,
    lastKind: kind || '',
    lastT: nowIso(),
  };
  writeProviderQueueState(hub, provider, next);
  try {
    logEvent(hub, {
      event: 'provider_failure',
      provider: provider || 'fleet',
      consecutive,
      backoff_secs: backoff,
      held,
      kind: kind || '',
      t: nowIso(),
    });
  } catch (_err) { /* ignore */ }
  return { ...next, justHeld: held && !prev.held };
}

/** A successful turn on this provider clears backoff + hold. */
function recordProviderSuccess(hub, provider) {
  const prev = readProviderQueueState(hub, provider);
  if (!prev.consecutive && !prev.held && !prev.backoffUntil) return;
  writeProviderQueueState(hub, provider, {
    provider: provider || 'fleet',
    consecutive: 0,
    backoffUntil: 0,
    held: false,
    heldAt: 0,
    lastT: nowIso(),
  });
  try {
    logEvent(hub, { event: 'provider_recovered', provider: provider || 'fleet', t: nowIso() });
  } catch (_err) { /* ignore */ }
}

/** Operator/hub-initiated resume of a held or backing-off provider queue. */
function resumeProviderQueue(hub, provider) {
  writeProviderQueueState(hub, provider, {
    provider: provider || 'fleet',
    consecutive: 0,
    backoffUntil: 0,
    held: false,
    heldAt: 0,
    resumedAt: Math.floor(Date.now() / 1000),
    lastT: nowIso(),
  });
  try {
    logEvent(hub, { event: 'provider_queue_resumed', provider: provider || 'fleet', t: nowIso() });
  } catch (_err) { /* ignore */ }
}

/**
 * Provider key for a slug from registry.json ('' = unknown / fleet fallback).
 * Hub resolves from settings.hub_agent; product agents from their
 * provider/cliName fields. Lowercased for file-name-safe bucket keys.
 */
function agentProvider(registry, slug) {
  if (slug === 'hub') {
    const hubAgent = (registry && registry.settings && registry.settings.hub_agent) || {};
    return String(hubAgent.provider || hubAgent.cliName || '').trim().toLowerCase();
  }
  const agents = agentsFromRegistry(registry || {});
  const agent = agents.find((a) => a && a.slug === slug);
  return agent ? String(agent.provider || '').trim().toLowerCase() : '';
}

function promptFileFor(hub, slug) {
  return path.join(hub, 'agents', slug, '.dispatch.md');
}

// Small-model dispatch profile (2026-12-06 ternary navigability experiment,
// iteration 1): registry products may opt in with "small_model": true and get
// a minimal standing block (~2 KB) instead of the full dispatch template.
// Additive — agents without the flag render exactly as before.
const SMALL_MODEL_TEMPLATE = 'dispatch.small-model.md.template';

function renderDispatchTemplate(hub, slug, templateName, product) {
  const template = path.join(hub, 'templates', templateName);
  if (!fs.existsSync(template)) {
    if (templateName !== SMALL_MODEL_TEMPLATE) {
      throw new Error(`missing dispatch prompt template: ${template}`);
    }
    // Small-model template missing (older install) — fall back to standard.
    return renderDispatchTemplate(hub, slug, 'dispatch.md.template', product);
  }
  const projects = Array.isArray(product && product.projects) ? product.projects : [];
  // Registry project paths are relative to the hub root. Render them as
  // resolved ABSOLUTE paths so small models never hand-build e.g.
  // `<hub>/dev/<name>` instead of `<hub>/../dev/<name>` (TT ENOENT loop,
  // 2026-12-14). Deliberately NO existence check here: a path that "looks
  // wrong" is not evidence the directory is missing, and flagging registry
  // projects as absent false-positives exactly when the path is misread.
  const projectLines = projects
    .map((p) => {
      if (!p || !p.name) return '';
      const rawPath = String(p.path || '').trim();
      const shown = rawPath ? path.resolve(hub, rawPath) : '(no path in registry)';
      return `- ${String(p.name)} — ${shown}`;
    })
    .filter(Boolean)
    .join('\n') || '(none)';
  // Send destination (scripts audit 2026-12-08): under the v2 filename-is-the-envelope
  // layout there is ONE hub-wide outbox and per-agent outboxes are not scanned —
  // {{outbox}} must point agents where the router actually reads. Legacy keeps the
  // per-agent outbox.
  const outboxDir = mailV2Enabled(hub) ? 'outbox' : `agents/${slug}/outbox`;
  return fs.readFileSync(template, 'utf8')
    .replace(/\{\{slug\}\}/g, slug)
    .replace(/\{\{PRODUCT_SLUG\}\}/g, slug)
    .replace(/\{\{agent_md\}\}/g, `agents/${slug}/agent.md`)
    .replace(/\{\{inbox\}\}/g, `agents/${slug}/inbox`)
    .replace(/\{\{outbox\}\}/g, outboxDir)
    .replace(/\{\{projects\}\}/g, projectLines)
    .replace(/\{\{hub_root\}\}/g, hub);
}

function ensureDispatchPrompt(hub, slug, registry) {
  const target = promptFileFor(hub, slug);
  let reg = registry;
  if (!reg) {
    try { reg = loadRegistry(hub); } catch (_err) { reg = null; }
  }
  const product = reg && Array.isArray(reg.products)
    ? reg.products.find((p) => p && p.slug === slug)
    : null;
  const useSmallModel = !!(product && product.small_model === true);
  const templateName = useSmallModel ? SMALL_MODEL_TEMPLATE : 'dispatch.md.template';
  const text = renderDispatchTemplate(hub, slug, templateName, product);
  // Always refresh from template so ops blurb updates (e.g. defer-wake) reach agents.
  fs.writeFileSync(target, text);
  return target;
}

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
 * Slug a turn file belongs to. Turn files are `agent-<slug>-<turn-id>.md`
 * (hub: `hub-<turn-id>.md`), where the turn id is `<utc-stamp>-<hex>` since
 * 2026-12-11 (`2026-12-11T214653Z-bc2727`) and was `<epoch-ms>-<hex>` before —
 * both forms are accepted so turn files written by a previous CP build still
 * resolve. The id is passed as the argument of `-f`. Parsing the actual
 * argument pair — not a loose substring —
 * is what makes process-derived light state exact: a recycled pid or any
 * unrelated process cannot match, and a slug that is a prefix of another
 * (e.g. `beakernet` vs `beakernet-hw`) resolves to its own slug only.
 * Returns '' for anything that is not a turn file.
 */
const TURN_ID_RE_SRC = String.raw`\d{4}-\d{2}-\d{2}T\d{6}Z|\d+`;
const TURN_FILE_AGENT_RE = new RegExp(`^agent-(.+)-(${TURN_ID_RE_SRC})-[0-9a-f]+\\.md$`);
const TURN_FILE_HUB_RE = new RegExp(`^hub-(${TURN_ID_RE_SRC})-[0-9a-f]+\\.md$`);
function turnFileSlug(file) {
  const base = path.basename(String(file || ''));
  const agent = TURN_FILE_AGENT_RE.exec(base);
  if (agent) return agent[1];
  if (TURN_FILE_HUB_RE.test(base)) return 'hub';
  return '';
}

/**
 * One /proc pass over live bizagent-agent CLI processes, keyed by slug
 * (node <hub>/agent-runtime/src/index.js -f …/turns/<turn file> …).
 * Hub-scoped: only processes whose `-f` turn file lives under THIS hub's
 * `.bizagent/prompts/turns/` count — another hub's turns on the same host
 * (or this very dispatch scanning itself) must not look like a live turn
 * here (2026-12-30: host-global scan made the queued-retry drain test see
 * the dispatch running it as a live hub turn).
 * Cached ~1s per hub: the tick loop, board pushes and API handlers ask
 * several slugs per tick, and a full /proc scan per query would be wasteful.
 * Returns { slug: pid } (first pid wins; a slug runs at most one turn).
 */
let turnProcCache = { at: 0, hub: '', bySlug: null };
const TURN_PROC_CACHE_MS = 1000;

function agentTurnProcesses(hub) {
  const now = Date.now();
  const hubRoot = hub ? path.resolve(String(hub)) : '';
  if (turnProcCache.bySlug && turnProcCache.hub === hubRoot
    && now - turnProcCache.at < TURN_PROC_CACHE_MS) {
    return turnProcCache.bySlug;
  }
  const bySlug = Object.create(null);
  // Turn files live at <hub>/.bizagent/prompts/turns/<turn file>; a process
  // only belongs to this hub when its turn file resolves under that dir.
  const turnsDir = hubRoot ? path.join(hubRoot, '.bizagent', 'prompts', 'turns') : '';
  const turnsPrefix = turnsDir ? turnsDir + path.sep : '';
  let entries;
  try {
    entries = fs.readdirSync('/proc');
  } catch (_err) {
    turnProcCache = { at: now, hub: hubRoot, bySlug };
    return bySlug;
  }
  for (const entry of entries) {
    if (!/^[0-9]+$/.test(entry)) continue;
    let cmd = '';
    try {
      cmd = fs.readFileSync(`/proc/${entry}/cmdline`, 'utf8');
    } catch (_err) {
      continue;
    }
    if (!cmd.includes('src/index.js')) continue;
    const args = cmd.split('\0');
    const fAt = args.indexOf('-f');
    if (fAt === -1 || fAt + 1 >= args.length) continue;
    const turnFile = args[fAt + 1];
    if (turnsPrefix) {
      const resolved = path.resolve(turnFile);
      if (resolved !== turnsDir && !resolved.startsWith(turnsPrefix)) continue;
    }
    // basename-only extraction; no resolve needed (regexes match the base name)
    const slug = turnFileSlug(turnFile);
    if (!slug) continue;
    if (!bySlug[slug]) bySlug[slug] = entry;
  }
  turnProcCache = { at: now, hub: hubRoot, bySlug };
  return bySlug;
}

/**
 * Live bizagent-agent CLI pid for this slug, or '' when none is running.
 * Purely process-derived — no lock/pid file, no agent cooperation.
 */
function findAgentCliPid(hub, slug) {
  return agentTurnProcesses(hub)[slug] || '';
}

function lockDir(hub, slug) {
  if (slug === 'hub') return path.join(appDir(hub), 'hub.lock');
  return path.join(hub, 'agents', slug, '.lock');
}

function dispatchStateFile(hub, slug) {
  return path.join(appDir(hub), 'dispatch-state', `${slug}.json`);
}

function dispatchFingerprint(file) {
  const stat = fs.statSync(file);
  return {
    file: path.basename(file),
    size: stat.size,
    mtimeMs: Math.floor(stat.mtimeMs),
  };
}

function readDispatchState(hub, slug) {
  try {
    const state = JSON.parse(fs.readFileSync(dispatchStateFile(hub, slug), 'utf8'));
    return Array.isArray(state.handled) ? state.handled : [];
  } catch (_err) {
    return [];
  }
}

function sameFingerprint(left, right) {
  return left.file === right.file && left.size === right.size && left.mtimeMs === right.mtimeMs;
}

/**
 * How long a dispatch marker suppresses re-launch while the inbox file still exists.
 * Capped low (60s) caused duplicate hub turns: hub often finishes + leaves mail
 * unarchived briefly, then the next tick re-dispatches the same file.
 * Keep markers for the lock lease (default 30m), bounded 60s–6h.
 * Failed turns clear markers explicitly so retry is not blocked.
 */
function dispatchRetrySecs(config) {
  return Math.max(60, Math.min(6 * 3600, Number(config.lockLeaseSecs || 1800)));
}

function activeDispatchMarker(item, fingerprint, now, retrySecs, running = false) {
  const dispatchedAt = Number(item.dispatchedAt || 0);
  if (!sameFingerprint(item, fingerprint) || dispatchedAt <= 0) return false;
  // A slug that is actually running holds its markers regardless of age —
  // the same inbox fingerprint must not launch a second copy.
  if (running) return true;
  return now - dispatchedAt < retrySecs;
}

function pendingUndispatchedMail(hub, slug, retrySecs = 0, leaseSecs = 0) {
  const handled = readDispatchState(hub, slug);
  const now = Math.floor(Date.now() / 1000);
  const running = leaseSecs ? isAgentActive(hub, slug, leaseSecs) : false;
  return pendingMail(hub, slug).filter((file) => {
    const fingerprint = dispatchFingerprint(file);
    return !handled.some((item) => activeDispatchMarker(item, fingerprint, now, retrySecs, running));
  });
}

function markMailDispatched(hub, slug, files, retrySecs = 0, leaseSecs = 0) {
  const target = dispatchStateFile(hub, slug);
  fs.mkdirSync(path.dirname(target), { recursive: true });
  const handled = readDispatchState(hub, slug);
  const now = Math.floor(Date.now() / 1000);
  const mailDir = path.dirname(files[0] || '');
  const running = leaseSecs ? isAgentActive(hub, slug, leaseSecs) : false;
  // Drop markers only when the inbox file is gone (archived) or past retry
  // window — never while the slug is actually running.
  const next = handled.filter((item) => (
    fs.existsSync(path.join(mailDir, item.file)) &&
    (running || Number(item.dispatchedAt || 0) > now - retrySecs)
  ));
  for (const file of files) {
    const fingerprint = dispatchFingerprint(file);
    if (!next.some((item) => sameFingerprint(item, fingerprint))) next.push({ ...fingerprint, dispatchedAt: now });
  }
  writeJsonAtomic(target, { handled: next.slice(-200) });
}

/** Clear hub/agent dispatch markers so unarchived mail may launch again (e.g. hard-fail). */
function clearDispatchState(hub, slug) {
  const target = dispatchStateFile(hub, slug);
  try {
    if (fs.existsSync(target)) fs.unlinkSync(target);
  } catch (_err) {
    /* ignore */
  }
}

/**
 * After a failed agent turn, shrink the dispatch markers' remaining
 * suppression window to a short backoff instead of the full lock lease.
 * Operator report (2026-10-21): a run that died early (connection/auth error)
 * left its markers active for up to `dispatchRetrySecs` (default 30m), so the
 * dispatcher ignored that inbox — green light, nobody home — with no signal
 * for when it should stop ignoring. Failed turns now re-dispatch after
 * AGENT_FAILURE_BACKOFF_SECS automatically (rate-limit failures additionally
 * gate the whole fleet via markRateLimitCooldown, so this does not 429-storm).
 */
const AGENT_FAILURE_BACKOFF_SECS = 60;

function backoffFailedDispatch(hub, slug, retrySecs, backoffSecs = AGENT_FAILURE_BACKOFF_SECS) {
  const target = dispatchStateFile(hub, slug);
  let state;
  try {
    state = JSON.parse(fs.readFileSync(target, 'utf8'));
  } catch (_err) {
    return; // no markers to relax — next tick decides fresh
  }
  if (!state || !Array.isArray(state.handled) || state.handled.length === 0) return;
  const now = Math.floor(Date.now() / 1000);
  const inboxDir = path.join(hub, 'agents', slug, 'inbox');
  const shifted = now - Math.max(0, Number(retrySecs || 0) - Math.max(1, Number(backoffSecs || 0)));
  state.handled = state.handled.map((item) => (
    fs.existsSync(path.join(inboxDir, item.file)) ? { ...item, dispatchedAt: shifted } : item
  ));
  try {
    writeJsonAtomic(target, state);
  } catch (_err) {
    /* ignore */
  }
  try {
    logEvent(hub, {
      event: 'dispatch_failure_backoff',
      slug,
      backoff_secs: backoffSecs,
      t: nowIso(),
    });
  } catch (_err) { /* ignore */ }
}

/** dispatchRetrySecs without a full config object (registry/env lookup). */
function agentRetrySecs(hub) {
  let leaseSecs = 1800;
  try {
    const dispatch = (loadRegistry(hub).settings || {}).dispatch || {};
    leaseSecs = Number(process.env.BIZAGENT_LOCK_LEASE_SECS || dispatch.lock_lease_secs || 1800);
  } catch (_err) { /* default lease */ }
  return dispatchRetrySecs({ lockLeaseSecs: leaseSecs });
}

function lockAgeSecs(lock) {
  const startFile = path.join(lock, 'start');
  const nowMs = Date.now();
  let startMs = 0;
  try {
    const start = Number(fs.readFileSync(startFile, 'utf8').trim());
    // start file holds whole seconds; plausible → convert to ms epoch.
    if (Number.isFinite(start) && start > 0 && start <= nowMs / 1000) startMs = start * 1000;
  } catch (_err) {
    startMs = 0;
  }
  // 2026-11-21 incident: the dispatch wrapper writes the start file with
  // `date +%s > start` (truncate-then-fork-exec), so a concurrent reader can
  // see an empty file — Number('') === 0 made the age `now - 0` = the epoch
  // itself, which the console rendered as "running 29921391m" (~57 years).
  // Treat any implausible start (0 / negative / garbage / in the future) as
  // unknown and fall back to the lock dir mtime; if that is implausible too,
  // report 0 (unknown) instead of the epoch.
  if (!(startMs > 0)) {
    try {
      startMs = fs.statSync(lock).mtimeMs;
    } catch (_statErr) {
      startMs = 0;
    }
  }
  if (!(startMs > 0) || startMs > nowMs) return 0;
  // Millisecond precision (2026-12-02): whole-second math made a lock created
  // in the same wall-clock second as the reader report age 0 — the console's
  // active-flip push then carried turn_age_secs 0, the client rendered
  // "running" with no elapsed span, and no further push came until an
  // unrelated board event or a manual refresh. Sub-second ages keep the
  // indicator alive from the first snapshot.
  return Math.max(0, (nowMs - startMs) / 1000);
}

function tryLock(hub, slug, leaseSecs) {
  const lock = lockDir(hub, slug);
  try {
    fs.mkdirSync(path.dirname(lock), { recursive: true });
    fs.mkdirSync(lock);
    fs.writeFileSync(path.join(lock, 'pid'), String(process.pid));
    fs.writeFileSync(path.join(lock, 'start'), String(Math.floor(Date.now() / 1000)));
    return true;
  } catch (_err) {
    let pid = '';
    try {
      pid = fs.readFileSync(path.join(lock, 'pid'), 'utf8').trim();
    } catch (_readErr) {
      pid = '';
    }
    // A still-running lock owner keeps exclusive ownership past the lease —
    // long turns (>30m) must never be stolen / double-dispatched.
    if (pidAlive(pid)) return false;
    // Lock pid gone but a leftover bizagent-agent child for this slug may
    // still be running (orphaned wrapper) — do not steal.
    if (findAgentCliPid(hub, slug)) return false;
    // Dead/stale lock: reclaim.
    fs.rmSync(lock, { recursive: true, force: true });
    return tryLock(hub, slug, leaseSecs);
  }
}

function liveHubCount(hub, leaseSecs) {
  return isAgentActive(hub, 'hub', leaseSecs) ? 1 : 0;
}

function liveAgentCount(hub, leaseSecs) {
  const agentsDir = path.join(hub, 'agents');
  let count = 0;
  if (!fs.existsSync(agentsDir)) return 0;
  for (const slug of fs.readdirSync(agentsDir)) {
    if (slug === 'hub') continue;
    if (isAgentActive(hub, slug, leaseSecs)) count += 1;
  }
  return count;
}

/** Total live runs (hub + product agents). Kept for status/back-compat. */
function liveRunCount(hub, leaseSecs) {
  return liveHubCount(hub, leaseSecs) + liveAgentCount(hub, leaseSecs);
}

/**
 * True iff a live bizagent-agent CLI process exists for this slug — the light
 * state is purely PID-derived (2026-12-08 operator ask): amber iff the
 * process is alive, off the moment it is dead, abnormal endings included.
 * No lock/pid file is consulted: a stale lock whose pid was recycled by an
 * unrelated process, or a fresh lock still holding the control plane's own
 * placeholder pid, can no longer hold a light on. The lock dir stays for
 * mutual exclusion / watchdog / operator stop; it no longer feeds light
 * state. `leaseSecs` is accepted for signature compatibility and ignored.
 */
function isAgentActive(hub, slug, _leaseSecs) {
  return !!findAgentCliPid(hub, slug);
}

/**
 * Never SIGKILL the control-plane or hub-daemon themselves.
 * Warm hub locks often still hold the CP pid (tryLock writes process.pid before
 * the daemon owns the turn); killing that group would take down the whole hub.
 */
function isProtectedStopPid(hub, pid) {
  const n = Number(pid);
  if (!Number.isFinite(n) || n <= 0) return true;
  if (n === process.pid) return true;
  try {
    const daemonPid = fs.readFileSync(path.join(hub, '.bizagent', 'hub-daemon.pid'), 'utf8').trim();
    if (daemonPid && Number(daemonPid) === n) return true;
  } catch (_err) { /* no daemon pid file */ }
  return false;
}

/**
 * Kill a detached bash+CLI process group from a lock pid file.
 * Returns true if a kill signal was sent.
 */
function killLockProcessGroup(hub, lock) {
  let pid = '';
  try {
    pid = fs.readFileSync(path.join(lock, 'pid'), 'utf8').trim();
  } catch (_err) {
    pid = '';
  }
  if (!pid || !/^[0-9]+$/.test(pid)) return false;
  if (isProtectedStopPid(hub, pid)) return false;
  const n = Number(pid);
  let killed = false;
  try {
    // Negative pid targets the whole process group (spawn used detached:true).
    process.kill(-n, 'SIGKILL');
    killed = true;
  } catch (_err) {
    try { process.kill(n, 'SIGKILL'); killed = true; } catch (_err2) { /* gone */ }
  }
  return killed;
}

/**
 * Kill a leftover bizagent-agent CLI process for this slug (whole process
 * group when possible, else the pid). Used when the lock pid is missing or
 * protected (CP/daemon) so an orphaned turn is still stopped.
 * Returns true when a kill signal was sent.
 */
function killLeftoverAgentCli(hub, slug) {
  const pid = findAgentCliPid(hub, slug);
  if (!pid) return false;
  const n = Number(pid);
  if (isProtectedStopPid(hub, n)) return false;
  // Prefer the process group (wrapper bash + CLI + stderr-tee children).
  let pgrp = 0;
  try {
    const stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8');
    const close = stat.indexOf(')');
    const fields = stat.slice(close + 2).trim().split(/\s+/);
    pgrp = Number(fields[2]) || 0; // field 5 = pgrp
  } catch (_err) { /* fall back to pid */ }
  if (pgrp > 0 && pgrp !== n) {
    try { process.kill(-pgrp, 'SIGKILL'); return true; } catch (_err) { /* fall through */ }
  }
  try { process.kill(-n, 'SIGKILL'); return true; } catch (_err) { /* fall through */ }
  try { process.kill(n, 'SIGKILL'); return true; } catch (_err2) { return false; }
}

function operatorStopStampPath(hub, slug) {
  return path.join(appDir(hub), 'operator-stop', `${slug}.json`);
}

/**
 * Stamp an operator stop so cold-path exit hooks do not clearDispatchState
 * (hard-fail retry) and re-fire the same mail within seconds.
 */
function markOperatorStop(hub, slug) {
  try {
    const target = operatorStopStampPath(hub, slug);
    fs.mkdirSync(path.dirname(target), { recursive: true });
    writeJsonAtomic(target, { slug, at: Math.floor(Date.now() / 1000), t: nowIso() });
  } catch (_err) { /* best-effort */ }
}

/**
 * True when an operator stop landed recently (default 2 minutes).
 * Consumed by hub cold exit / hard-fail paths that would otherwise clear markers.
 */
function wasOperatorStopped(hub, slug, withinSecs = 120) {
  try {
    const raw = fs.readFileSync(operatorStopStampPath(hub, slug), 'utf8');
    const data = JSON.parse(raw);
    const at = Number(data.at || 0);
    if (!at) return false;
    return Math.floor(Date.now() / 1000) - at < withinSecs;
  } catch (_err) {
    return false;
  }
}

/**
 * Keep dispatch markers after an intentional operator stop so the same
 * unarchived inbox mail is not re-launched on the next poll tick.
 * Operator stop ≠ hard-fail retry (which still calls clearDispatchState).
 * Markers expire with the normal lock-lease window once mail is archived
 * or the operator resends a new file.
 */
function suppressRedispatchAfterStop(hub, slug) {
  markOperatorStop(hub, slug);
  try {
    const files = pendingMail(hub, slug);
    if (!files.length) return;
    markMailDispatched(hub, slug, files, dispatchRetrySecs({ lockLeaseSecs: 1800 }));
  } catch (_err) { /* best-effort */ }
  try {
    logEvent(hub, {
      event: 'operator_stop_hold_dispatch',
      slug,
      t: nowIso(),
    });
  } catch (_err) { /* ignore */ }
}

/** clearDispatchState unless this slug was just operator-stopped. */
function clearDispatchStateUnlessOperatorStop(hub, slug) {
  if (wasOperatorStopped(hub, slug)) {
    try {
      logEvent(hub, {
        event: 'dispatch_clear_skipped_operator_stop',
        slug,
        t: nowIso(),
      });
    } catch (_err) { /* ignore */ }
    return false;
  }
  clearDispatchState(hub, slug);
  return true;
}

/**
 * Operator-stop follow-up (2026-11-20 hub dispatch): move every pending inbox
 * message into the slug's inbox quarantine so the next dispatch cannot re-run
 * the same task and the inbox ends up empty. For product agents, notify the
 * hub PTL by mail — that notice is what makes quarantined items discoverable:
 * the hub reviews them to diagnose what went wrong and either raises it with
 * the operator or archives the files. No self-addressed notice for `hub`
 * (an Escape stop happens with the operator present in the hub chat).
 * Returns the quarantined destination paths.
 */
function quarantineInboxAfterOperatorStop(hub, slug) {
  const moved = quarantineInboxMail(hub, slug, 'operator_stop');
  if (!moved.length) return [];
  if (slug !== 'hub') {
    try {
      writeOutboxMessage(hub, {
        from: slug,
        to: 'hub',
        subject: `inbox quarantined: ${slug} stopped by operator`,
        body: [
          `The operator stopped \`${slug}\` while a turn was in flight. Its pending inbox mail was quarantined (not archived, not re-dispatched):`,
          '',
          ...moved.map((p) => `- ${path.relative(hub, p)}`),
          '',
          'Review the quarantined message(s) to diagnose what went wrong, then either raise it with the operator or archive the file(s) (mv into the matching inbox/archive/). Do not re-dispatch the quarantined mail as new work.',
        ].join('\n'),
      });
    } catch (_err) { /* best-effort */ }
  }
  try {
    logEvent(hub, {
      event: 'operator_stop_quarantine',
      slug,
      quarantined: moved.length,
      t: nowIso(),
    });
  } catch (_err) { /* ignore */ }
  return moved;
}

/**
 * Hard-stop an in-flight turn (operator Escape or running status light).
 * - Product agents / cold hub: SIGKILL detached process group from lock pid.
 * - Warm hub: cancel the daemon's in-flight CLI (do not kill CP or daemon).
 * Always drops the lock and holds dispatch markers so mail is not re-fired.
 * `opts.quarantineInbox` (operator stop routes only) additionally moves the
 * pending inbox mail into `<inbox>/quarantine/` — the roster provider-change
 * stop path must NOT quarantine (its pending mail is re-dispatched on the
 * next tick with the new provider/model).
 * Async: await from API handlers. Returns true if a live process was targeted
 * or warm cancel reported an in-flight kill.
 */
async function stopAgentTurn(hub, slug, opts = {}) {
  const lock = lockDir(hub, slug);
  let killed = false;

  if (slug === 'hub') {
    // Warm path: lock pid is often the CP itself — never kill that.
    // Ask the daemon to abort its current CLI child instead.
    try {
      const result = await requestWarmHubCancel(hub, {
        connectTimeoutMs: 500,
        turnTimeoutMs: 3000,
      });
      if (result && result.ok && result.cancelled) killed = true;
      else if (result && result.ok && result.busy === false) {
        /* daemon idle — fall through to cold lock kill if any */
      } else if (result && result.cancelled) {
        killed = true;
      }
    } catch (_err) { /* fall through to cold lock kill */ }
  }

  // Cold spawn (product agents, or hub cold fallback): kill lock process group.
  // Skip if pid is protected (CP / daemon).
  if (killLockProcessGroup(hub, lock)) killed = true;
  // Lock missing/stolen or pid protected (CP/daemon): scan for leftover
  // bizagent-agent CLI children for this slug and kill their process groups.
  if (!killed && killLeftoverAgentCli(hub, slug)) killed = true;

  // SIGKILL cannot be trapped, so the shell EXIT trap won't clean the lock.
  try { fs.rmSync(lock, { recursive: true, force: true }); } catch (_err) { /* ignore */ }

  // Hold markers so the same inbox mail is not immediately re-dispatched.
  suppressRedispatchAfterStop(hub, slug);

  // Operator stop (light click / Escape): quarantine the pending inbox mail
  // so the next dispatch cannot re-run the same task; the inbox ends empty.
  if (opts.quarantineInbox) {
    try { quarantineInboxAfterOperatorStop(hub, slug); } catch (_err) { /* best-effort */ }
  }

  try {
    logEvent(hub, {
      event: 'operator_stop',
      slug,
      killed: !!killed,
      t: nowIso(),
    });
  } catch (_err) { /* ignore */ }

  return killed;
}

function buildArgs(extraArgs, modelOverride) {
  if (!modelOverride) return extraArgs;
  if (!/^[A-Za-z0-9._:/-]+$/.test(modelOverride)) {
    throw new Error(`Invalid model name: ${modelOverride}`);
  }
  const stripped = extraArgs
    .replace(/--model[= ]\S+/g, '')
    .replace(/\s{2,}/g, ' ')
    .trim();
  return stripped ? `${stripped} --model ${modelOverride}` : `--model ${modelOverride}`;
}

function safeUnlink(file) {
  try {
    if (file && fs.existsSync(file)) fs.unlinkSync(file);
  } catch (_err) {
    /* ignore */
  }
}

function launchAgent(config, slug, model = '', cliName = '') {
  const { hub, dryRun, _cliJson } = config;
  const cliJson = _cliJson || {};
  const lock = lockDir(hub, slug);
  const agentLog = path.join(hub, 'logs', `dispatch-${slug}.log`);
  const agentStderr = path.join(hub, 'logs', `dispatch-${slug}.stderr`);
  // Ensure standing .dispatch.md exists; launch uses ephemeral turn with mail inject.
  ensureDispatchPrompt(hub, slug, config.registry);
  logEvent(hub, {
    event: 'dispatch_start',
    slug: slug,
    t: nowIso()
  });

  if (dryRun) {
    fs.rmSync(lock, { recursive: true, force: true });
    logEvent(hub, {
      event: 'dispatch_dry_run',
      slug: slug,
      type: 'agent'
    });
    return;
  }

  let promptFile;
  try {
    promptFile = buildAgentTurnPrompt(hub, slug);
  } catch (err) {
    // Never leave the just-created lock behind: tryLock wrote the control
    // plane's own pid as a placeholder, and a lock holding a live CP pid can
    // never be reclaimed (tryLock + recovery sweep both refuse) — the slug's
    // light stuck on and its dispatch queue wedged until a CP restart.
    fs.rmSync(lock, { recursive: true, force: true });
    logEvent(hub, {
      event: 'agent_launch_error',
      slug: slug,
      message: err.message,
      status: 'error',
    });
    recordAgentError(hub, slug, 1, err.message, null);
    return;
  }
  fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
  let cliSettings;
  try {
    cliSettings = getCliSettings(hub, cliJson, config, cliName, model);
  } catch (err) {
    fs.rmSync(lock, { recursive: true, force: true });
    try { fs.unlinkSync(promptFile); } catch (_e) { /* ignore */ }
    logEvent(hub, {
      event: 'cli_config_error',
      slug: slug,
      cliName: cliName || config.cli || '',
      error: err.message,
      status: 'error',
    });
    recordAgentError(hub, slug, 1, err.message, null);
    return;
  }
  const cmdPreview = compileAgentCommand(cliSettings, promptFile);
  logEvent(hub, {
    event: 'cli_spawn',
    slug: slug,
    turn: path.basename(promptFile),
    cmd: cmdPreview,
    model: model || 'default'
  });

  // Timing + exit log live in the shell wrapper: detached+unref children do not
  // reliably deliver Node 'exit' events to a long-running control plane.
  // Delete ephemeral turn prompt on exit (same pattern as hub).
  // Ensure API keys from .bizagent/env are in this process (and thus children).
  loadHubEnv(hub);

  const script = [
    'HUB="$1"; slug="$2"; cli="$3"; pflag="$4"; extra="$5"; pfile="$6"; agentlog="$7"; stderrlog="$8"',
    'lockdir="$HUB/agents/$slug/.lock"',
    'cplog="$HUB/logs/control-plane.log"',
    'ts() { date -u +%Y-%m-%dT%H:%M:%S.%3NZ 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ; }',
    // Source hub env so CLI always sees XAI_API_KEY even if parent missed it.
    'if [ -f "$HUB/.bizagent/env" ]; then set -a; . "$HUB/.bizagent/env" 2>/dev/null || true; set +a; fi',
    'printf "%s\\n" "$$" > "$lockdir/.pid.tmp" 2>/dev/null && mv "$lockdir/.pid.tmp" "$lockdir/pid" 2>/dev/null',
    // Atomic write (tmp+mv): the plain `> start` truncate left an empty-file
    // window that a concurrent /api/state read rendered as the epoch
    // (2026-11-21 "running 29921391m" incident).
    'date +%s > "$lockdir/.start.tmp" 2>/dev/null && mv "$lockdir/.start.tmp" "$lockdir/start" 2>/dev/null',
    // Per-run tmpdir for the stderr FIFO (2026-12-26 hub incident): a FIFO
    // created directly in logs/ lingers when the wrapper is killed hard, and
    // any later recursive grep over logs/ then blocks forever on it. FIFOs
    // now live in a per-run tmpdir that the EXIT trap removes.
    'runtmp=""',
    'trap \'[ -n "${runtmp:-}" ] && rm -rf "$runtmp" 2>/dev/null; rm -rf "$lockdir"; rm -f "$pfile"\' EXIT',
    'cd "$HUB" || exit 1',
    'mkdir -p "$(dirname "$agentlog")" "$(dirname "$stderrlog")" 2>/dev/null || true',
    'runtmp="$(mktemp -d "$HUB/logs/.dispatch-$$.XXXXXX" 2>/dev/null || mktemp -d)"',
    // Turn banners (not every stdout line — model chatter stays readable).
    'printf "%s === dispatch start slug=%s cli=%s ===\\n" "$(ts)" "$slug" "$cli" >> "$agentlog"',
    'printf "%s === dispatch start slug=%s cli=%s ===\\n" "$(ts)" "$slug" "$cli" >> "$stderrlog"',
    'start_ms=$(date +%s%3N 2>/dev/null || python3 -c "import time;print(int(time.time()*1000))")',
    'set +e',
    // stderr: timestamp each line via a FIFO pump we own (NOT a procsub).
    // A turn-spawned background process that outlives the cli (defer sleep,
    // dev server, orphaned daemon) inherits the pipe write end; with a
    // procsub the pump then never sees EOF and lingers forever after the
    // turn ended (observed 2026-12-07/08: stuck pumps holding dead turns'
    // stderr pipes for days). With a FIFO we own the pump pid and stop it
    // after a short drain grace; orphaned writers are unaffected.
    'errfifo="$runtmp/stderr.fifo"',
    'if mkfifo "$errfifo" 2>/dev/null; then',
    '  (while IFS= read -r line || [ -n "$line" ]; do printf "%s %s\\\\n" "$(ts)" "$line"; done) < "$errfifo" >> "$stderrlog" &',
    '  pump_pid=$!',
    '  stderr_target="$errfifo"',
    'else',
    '  stderr_target="$stderrlog"',
    'fi',
    '"$cli" $pflag "$pfile" $extra >> "$agentlog" 2>"$stderr_target"',
    'code=$?',
    'if [ -n "$pump_pid" ]; then',
    '  rm -rf "$runtmp" 2>/dev/null || true',
    '  # Drain grace: let the pump flush what is already buffered, then stop it',
    '  # even if orphaned writers keep the fifo open.',
    '  sleep 0.3 2>/dev/null || true',
    '  kill "$pump_pid" 2>/dev/null || true',
    '  wait "$pump_pid" 2>/dev/null || true',
    'fi',
    'end_ms=$(date +%s%3N 2>/dev/null || python3 -c "import time;print(int(time.time()*1000))")',
    'dur=$((end_ms - start_ms))',
    'printf "%s === dispatch end slug=%s code=%s duration_ms=%s ===\\n" "$(ts)" "$slug" "$code" "$dur" >> "$agentlog"',
    'printf "%s === dispatch end slug=%s code=%s duration_ms=%s ===\\n" "$(ts)" "$slug" "$code" "$dur" >> "$stderrlog"',
    'printf "%s control-plane: cli_exit slug=%s code=%s duration_ms=%s t=%s\\n" "$(ts)" "$slug" "$code" "$dur" "$(ts)" >> "$cplog"',
    // Detached CP may miss Node 'exit'; notify operator (credits/auth/etc.)
    // from logs on failure, clear the provider queue on success.
    'if command -v node >/dev/null 2>&1; then',
    '  node -e "try{require(process.argv[1]).notifyAgentExitFromLogs(process.argv[2],process.argv[3],Number(process.argv[4]))}catch(e){}" "$HUB/control-plane/lib/dispatcher.js" "$HUB" "$slug" "$code" >>"$cplog" 2>&1 || true',
    'fi',
    'exit "$code"',
  ].join('\n');

  // Conversation context for in-turn tools (defer.sh): the chat that
  // dispatched this slug's outstanding work — same origin the resolver uses
  // for the agent's completion mail. Empty when no fresh pending work.
  const agentConversationId = getPendingAgentWorkConversationId(hub, slug) || '';

  const child = spawn('bash', ['-c', script, '_', hub, slug, cliSettings.cli, cliSettings.promptFlag, cliSettings.extraArgs, promptFile, agentLog, agentStderr], {
    detached: true,
    stdio: 'ignore',
    // BIZAGENT_HUB / BIZAGENT_AGENT_SLUG so hire_helper can attribute pool slots
    // (and agent-runtime can load settings.mcp from registry.json).
    // BIZAGENT_CONVERSATION_ID lets defer.sh thread wake mail back to the
    // dispatching chat (same origin rule as agent→hub completion mail).
    env: {
      ...process.env,
      BIZAGENT_HUB: hub,
      BIZAGENT_AGENT_SLUG: slug,
      BIZAGENT_CONVERSATION_ID: agentConversationId,
    },
  });

  // Spawn failure (e.g. bash missing): the wrapper never ran, so its EXIT
  // trap will never release the lock — drop it here or the placeholder CP
  // pid wedges the slug until the CP restarts.
  child.on('error', (err) => {
    try { fs.rmSync(lock, { recursive: true, force: true }); } catch (_e) { /* ignore */ }
    logEvent(hub, {
      event: 'agent_spawn_error',
      slug: slug,
      message: err.message,
      status: 'error',
    });
  });

  child.on('exit', (code) => {
    if (code === 0 || code === null) {
      // Success: clear this provider's queue backoff/hold (best-effort; the
      // shell wrapper's cold-path notify also covers detached exits).
      try {
        recordProviderSuccess(hub, agentProvider(loadRegistry(hub), slug));
      } catch (_err) { /* ignore */ }
      if (code === 0) {
        try { noteWatchdogRecovery(hub, slug); } catch (_err) { /* ignore */ }
        try { clearProviderRotation(hub, slug); } catch (_err) { /* ignore */ }
        try { noteCleanTurnExit(hub, slug); } catch (_err) { /* ignore */ }
      }
    }
    if (code !== 0 && code !== null && !wasOperatorStopped(hub, slug)) {
      const stderrTail = readStderrTail(agentStderr);
      const failedKind = recordAgentError(hub, slug, code, stderrTail, null);
      // Mirror the cold-path recovery: shorten dispatch markers to the
      // failure backoff so a crashed run retries instead of idling out
      // the full lease (operator report 2026-10-21). Non-transient
      // failures hold instead of retry-looping (2026-11-21 incident review).
      if (!isNonTransientKind(failedKind)) {
        let failedHold = false;
        try { failedHold = !!(noteFailedTurnExit(hub, slug) || {}).held; } catch (_err) { /* ignore */ }
        if (!failedHold) {
          try {
            backoffFailedDispatch(config.hub, slug, dispatchRetrySecs(config));
          } catch (_err) { /* ignore */ }
        }
      }
    }
  });

  // Agent turns never attach to the operator chat (2026-10-12 operator report):
  // no launch-ack, no thinking record, no conversation mutation. Only the hub
  // may own a thinking bubble in the conversation view; agent logs remain in
  // the fleet thinking viewer (/api/logs/stream), never in the chat pane.
  // (Previously this posted a launch-ack + recordThinking for the agent slug,
  // which rendered the agent's dispatch log as a chat thinking bubble that no
  // hub reply would ever strip.)

  child.unref();
  logEvent(hub, {
    event: 'cli_launched',
    slug: slug,
    turn: path.basename(promptFile)
  });
}

function preferWarmDaemon(config) {
  const tuning = (config.registry && config.registry.settings && config.registry.settings.tuning) || {};
  const hubTune = tuning.hub || {};
  if (hubTune.prefer_warm_daemon === false) return false;
  return true;
}

/**
 * Hub-daemon auto-restart escalation (2026-11-28 freeze review).
 *
 * The warm daemon's socket vanished mid-incident and every hub turn fell back
 * to a cold spawn — but nothing ever restarted the daemon while the control
 * plane stayed up (control-plane.sh start returns early when the CP is already
 * running, so the cron keep-alive never reaches the daemon step). Called from
 * the periodic recovery sweep: when warm daemon is preferred and no live
 * daemon is listening on the socket, start one (best-effort, detached) with a
 * cooldown so a broken install cannot spawn-loop. A daemon whose pid is alive
 * but whose socket is missing is reported, never killed — the scoped-kill rule
 * requires stronger evidence than a missing socket file.
 */
function ensureHubDaemon(config, io = {}) {
  const hub = config.hub;
  if (!preferWarmDaemon(config)) return { restarted: false, reason: 'warm_daemon_disabled' };
  const stateFile = path.join(appDir(hub), 'hub-daemon-ensure.json');
  const cooldownSecs = 300;
  let lastAttempt = 0;
  try {
    lastAttempt = Number(JSON.parse(fs.readFileSync(stateFile, 'utf8')).lastAttempt || 0);
  } catch (_err) { /* no state yet */ }
  const now = Math.floor(Date.now() / 1000);
  if (now - lastAttempt < cooldownSecs) return { restarted: false, reason: 'cooldown' };

  const sock = hubDaemonSock(hub);
  const pidFile = path.join(appDir(hub), 'hub-daemon.pid');
  let pid = '';
  try { pid = fs.readFileSync(pidFile, 'utf8').trim(); } catch (_err) { /* absent */ }
  const alive = !!pid && pidAlive(pid);
  if (alive && (io.socketPresent ? io.socketPresent(sock) : fs.existsSync(sock))) {
    return { restarted: false, reason: 'daemon_healthy' };
  }
  if (alive) {
    try {
      logEvent(hub, { event: 'hub_daemon_socket_missing', status: 'warn', pid: Number(pid), t: nowIso() });
    } catch (_err) { /* ignore */ }
    return { restarted: false, reason: 'pid_alive_socket_missing' };
  }
  const script = path.join(hub, 'scripts', 'hub-daemon.sh');
  if (!fs.existsSync(script)) return { restarted: false, reason: 'no_script' };
  try {
    writeJsonAtomic(stateFile, { lastAttempt: now });
    const child = spawn('bash', [script, 'start'], {
      cwd: hub,
      env: { ...process.env, BIZAGENT_HUB: hub },
      detached: true,
      stdio: 'ignore',
    });
    child.unref();
    try {
      logEvent(hub, { event: 'hub_daemon_auto_restart', status: 'ok', t: nowIso() });
    } catch (_err) { /* ignore */ }
    return { restarted: true };
  } catch (err) {
    try {
      logEvent(hub, { event: 'hub_daemon_auto_restart', status: 'error', message: err.message });
    } catch (_err2) { /* ignore */ }
    return { restarted: false, reason: 'spawn_error' };
  }
}

function launchHub(config, opts = {}) {
  const { hub, dryRun, hubModel, hubCliName, _cliJson } = config;
  const cliJson = _cliJson || {};
  const lock = lockDir(hub, 'hub');
  const agentLog = path.join(hub, 'logs', 'dispatch-hub.log');
  const agentStderr = path.join(hub, 'logs', 'dispatch-hub.stderr');
  logEvent(hub, { event: 'dispatch_start', slug: 'hub', t: nowIso() });

  // Always refresh base hub.md for tools that still open it; launch uses turn file.
  ensureHubRuntimePrompt(hub);
  const runtimeCwd = ensureHubRuntimeCwd(hub);

  // ALWAYS-WARM: conversation_id is guaranteed — never null.
  // Silent-retry drain (2026-12-18): opts.conversationId forces the queued
  // retry's conversation (its inbox mail may already be archived).
  const conversationId = (opts && opts.conversationId) || getHubConversationId(hub);
  const startedAt = nowIso();
  const logOffset = logByteOffset(agentLog);
  const stderrOffset = logByteOffset(agentStderr);

  if (conversationId) {
    // CP-owned first byte: deterministic status line before CLI boot.
    // One ack per spawn (postLaunchAck is idempotent if ack still visible).
    try {
      postLaunchAck(hub, conversationId);
      logEvent(hub, { event: 'launch_ack', conversation_id: conversationId, t: startedAt });
      // Track the in-flight turn so the UI can stream its thinking live.
      recordThinking(hub, conversationId, 'hub', agentLog, logOffset);
      // Push "Working. Stand by..." over WS/SSE (hook no-ops outside main CP process).
      notifyConversationMutated(hub, conversationId);
    } catch (err) {
      logEvent(hub, { event: 'warn', type: 'launch_ack_failed', message: err.message });
    }
  }

  if (dryRun) {
    fs.rmSync(lock, { recursive: true, force: true });
    logEvent(hub, { event: 'dispatch_dry_run', slug: 'hub', type: 'hub' });
    // No CLI → no safety-net pending (would false-fail with empty log).
    // Still build turn prompt so reserved path + delivery instructions are exercised.
    try { buildHubTurnPrompt(hub, { conversationId }); } catch (_err) { /* optional in dry-run */ }
    return;
  }

  // Prefer warm hub-daemon when available (Makeover Phase 1). Cold spawn is fallback.
  if (preferWarmDaemon(config)) {
    const tuning = (config.registry && config.registry.settings && config.registry.settings.tuning) || {};
    const hubTune = tuning.hub || {};
    // Fire-and-forget async: lock is held by tryLock; daemon or we release.
    requestWarmHubTurn(hub, {
      connectTimeoutMs: hubTune.warm_connect_timeout_ms || 500,
      turnTimeoutMs: hubTune.warm_turn_timeout_ms || 600000,
      conversationId,
    }).then((result) => {
      // Only fall back to cold spawn when the daemon is unreachable / timed out.
      // If the daemon ran the turn (success or failure), do not double-launch.
      const unreachable = !result.via || [
        'no_socket',
        'connect_timeout',
        'socket_error',
        'turn_timeout',
        'busy',
      ].includes(result.error);
      if (!unreachable) {
        logEvent(hub, {
          event: 'hub_turn_completed',
          via: 'warm_daemon',
          ok: !!result.ok,
          action: result.action || '',
          exit_code: result.exitCode,
          duration_ms: result.duration_ms,
          conversation_id: conversationId || result.conversationId || '',
          error: result.error || undefined,
        });
        // Warm-path clean-exit note (2026-12-20 duplicate-reply fix): the
        // cold path's child 'exit' handler calls noteCleanTurnExit, but the
        // warm-daemon path never did — a clean warm turn that left its inbox
        // mail unarchived kept noop=0, so the recovery sweep re-armed the
        // mail and the hub answered the same operator message twice. Mirror
        // the cold path here so the sweep's noop guard covers warm turns.
        if (result.ok) {
          try { noteCleanTurnExit(hub, 'hub'); } catch (_err) { /* ignore */ }
        }
        // Hard-fail: allow the same unarchived inbox mail to re-dispatch.
        // Skip after operator stop (markers must keep holding the mail).
        if (
          !result.ok
          && !result.operator_stop
          && result.action !== 'operator_stop'
          && (result.action === 'failed' || result.action === 'failed-retry-queued' || result.action === 'cli_config_error')
        ) {
          try { clearDispatchStateUnlessOperatorStop(hub, 'hub'); } catch (_e) { /* ignore */ }
        }
        // Daemon owns CLI lifecycle; drop CP lock when turn finishes.
        try { fs.rmSync(lock, { recursive: true, force: true }); } catch (_e) { /* ignore */ }
        return;
      }
      // Daemon is mid-turn for another request — do NOT cold-spawn a second hub CLI
      // (that double-delivered operator replies). Release lock; tick will retry.
      if (result.error === 'busy') {
        logEvent(hub, {
          event: 'hub_warm_busy',
          conversation_id: conversationId || '',
        });
        try { fs.rmSync(lock, { recursive: true, force: true }); } catch (_e) { /* ignore */ }
        return;
      }
      logEvent(hub, {
        event: 'hub_warm_fallback',
        reason: result.error || 'warm_failed',
        conversation_id: conversationId || '',
      });
      launchHubCold(config, {
        conversationId,
        startedAt,
        logOffset,
        stderrOffset,
        agentLog,
        agentStderr,
        runtimeCwd,
        lock,
        hubModel,
        hubCliName,
        cliJson,
      });
    }).catch((err) => {
      logEvent(hub, {
        event: 'hub_warm_fallback',
        reason: err.message || 'warm_exception',
        conversation_id: conversationId || '',
      });
      launchHubCold(config, {
        conversationId,
        startedAt,
        logOffset,
        stderrOffset,
        agentLog,
        agentStderr,
        runtimeCwd,
        lock,
        hubModel,
        hubCliName,
        cliJson,
      });
    });
    return;
  }

  launchHubCold(config, {
    conversationId,
    startedAt,
    logOffset,
    stderrOffset,
    agentLog,
    agentStderr,
    runtimeCwd,
    lock,
    hubModel,
    hubCliName,
    cliJson,
  });
}

function launchHubCold(config, ctx) {
  const {
    conversationId,
    startedAt,
    logOffset,
    stderrOffset,
    agentLog,
    agentStderr,
    runtimeCwd,
    lock,
    hubModel,
    hubCliName,
    cliJson,
  } = ctx;
  const { hub } = config;

  // Ollama fallback (hub-only): while the flag is active, retry this hub turn
  // against local Ollama. Launch-time override only — registry.json / cli.json
  // are never rewritten as the new default.
  let effectiveModel = hubModel || '';
  let effectiveCliName = hubCliName || '';
  const fbOverride = ollamaFallback.hubLaunchOverride(hub);
  if (fbOverride) {
    effectiveCliName = fbOverride.provider;
    effectiveModel = fbOverride.model;
    try {
      logEvent(hub, {
        event: 'hub_ollama_fallback_launch',
        provider: fbOverride.provider,
        model: fbOverride.model,
        conversation_id: conversationId || '',
      });
    } catch (_e) { /* ignore */ }
  }

  // Build turn prompt first (creates reserved body file when conversation_id present).
  let promptFile;
  let hubTurnPendingFiles = [];
  try {
    promptFile = buildHubTurnPrompt(hub, { conversationId });
    // Exact pending inbox files the prompt inlined — the exit hook archives
    // them once the reply is delivered (CP-guaranteed inbox drain).
    hubTurnPendingFiles = readHubTurnPendingFiles(hub, promptFile);
  } catch (err) {
    try { fs.rmSync(lock, { recursive: true, force: true }); } catch (_e) { /* ignore */ }
    logEvent(hub, {
      event: 'hub_turn_prompt_error',
      message: err.message,
      conversation_id: conversationId || '',
      status: 'error',
    });
    return;
  }
  const replyBodyFile = conversationId
    ? (reservedReplyBodyPath(hub, conversationId) || prepareReservedReplyBody(hub, conversationId))
    : '';

  if (conversationId) {
    recordPendingHubTurn(hub, {
      conversationId,
      logByteOffset: logOffset,
      stderrByteOffset: stderrOffset,
      startedAt,
      agentLog,
      agentStderr,
      replyBodyFile,
      pendingInboxFiles: hubTurnPendingFiles,
    });
  }

  fs.mkdirSync(path.join(hub, 'logs'), { recursive: true });
  // Ensure API keys from .bizagent/env are in this process (and thus children).
  const envLoad = loadHubEnv(hub);
  // Prefer settings.hub_agent.cliName (via config.hubCliName); empty falls back to .cli / default.
  let cliSettings;
  try {
    cliSettings = getCliSettings(hub, cliJson, config, effectiveCliName, effectiveModel);
  } catch (err) {
    fs.rmSync(lock, { recursive: true, force: true });
    try { fs.unlinkSync(promptFile); } catch (_e) { /* ignore */ }
    logEvent(hub, {
      event: 'cli_config_error',
      slug: 'hub',
      cliName: hubCliName || config.cli || '',
      error: err.message,
      status: 'error',
    });
    if (conversationId) {
      try {
        onHubCliExit(hub, {
          conversationId,
          logByteOffset: logOffset,
          stderrByteOffset: stderrOffset,
          startedAt,
          agentLog,
          agentStderr,
          replyBodyFile,
          pendingInboxFiles: hubTurnPendingFiles,
          exitCode: 1,
        });
      } catch (_e) { /* ignore */ }
    }
    return;
  }
  const cmdPreview = compileAgentCommand(cliSettings, promptFile);
  logEvent(hub, {
    event: 'cli_spawn',
    slug: 'hub',
    turn: path.basename(promptFile),
    cmd: cmdPreview,
    model: effectiveModel || 'default',
    cwd: path.relative(hub, runtimeCwd) || runtimeCwd,
    env_file_found: !!envLoad.found,
    env_keys_applied: envLoad.applied || 0,
    has_xai_key: !!(process.env.XAI_API_KEY && process.env.XAI_API_KEY.length > 0),
  });

  // Safety module path for EXIT trap (absolute so cwd isolation does not matter).
  const safetyModule = path.join(__dirname, 'hub-turn-safety.js');
  // turnjson is a template; shell substitutes exit code before node runs.
  const turnJsonBase = JSON.stringify({
    conversationId: conversationId || '',
    logByteOffset: logOffset,
    stderrByteOffset: stderrOffset,
    startedAt,
    agentLog,
    agentStderr,
    replyBodyFile,
  });

  const script = [
    'HUB="$1"; cli="$2"; pflag="$3"; extra="$4"; pfile="$5"; agentlog="$6"; stderrlog="$7"; cwd="$8"; safemod="$9"; turnjson="${10}"',
    'lockdir="$HUB/.bizagent/hub.lock"',
    'cplog="$HUB/logs/control-plane.log"',
    'ts() { date -u +%Y-%m-%dT%H:%M:%S.%3NZ 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ; }',
    'mkdir -p "$HUB/.bizagent" "$HUB/logs"',
    // Source hub env so CLI always sees XAI_API_KEY even if parent missed it.
    'if [ -f "$HUB/.bizagent/env" ]; then set -a; . "$HUB/.bizagent/env" 2>/dev/null || true; set +a; fi',
    'printf "%s\\n" "$$" > "$lockdir/.pid.tmp" 2>/dev/null && mv "$lockdir/.pid.tmp" "$lockdir/pid" 2>/dev/null',
    // Atomic write (tmp+mv): the plain `> start` truncate left an empty-file
    // window that a concurrent /api/state read rendered as the epoch
    // (2026-11-21 "running 29921391m" incident).
    'date +%s > "$lockdir/.start.tmp" 2>/dev/null && mv "$lockdir/.start.tmp" "$lockdir/start" 2>/dev/null',
    'code=0',
    // On exit: drop lock + ephemeral prompt, then outbox safety net (if console turn).
    'cleanup() {',
    '  rm -rf "$lockdir"',
    '  rm -f "$pfile"',
    '  [ -n "${runtmp:-}" ] && rm -rf "$runtmp" 2>/dev/null || true',
    '  if [ -n "$turnjson" ] && [ "$turnjson" != "{}" ] && command -v node >/dev/null 2>&1; then',
    // Merge exit code in Node (safer than sed on JSON).
    '    node -e "const m=require(process.argv[1]); const t=JSON.parse(process.argv[3]||\\"{}\\"); t.exitCode=Number(process.argv[4]); if(t.conversationId) m.onHubCliExit(process.argv[2], t);" "$safemod" "$HUB" "$turnjson" "$code" >>"$cplog" 2>&1 || true',
    '  fi',
    '}',
    'trap cleanup EXIT',
    'cd "$cwd" || exit 1',
    'printf "%s === dispatch start slug=hub cli=%s ===\\n" "$(ts)" "$cli" >> "$agentlog"',
    'printf "%s === dispatch start slug=hub cli=%s ===\\n" "$(ts)" "$cli" >> "$stderrlog"',
    'start_ms=$(date +%s%3N 2>/dev/null || python3 -c "import time;print(int(time.time()*1000))")',
    'set +e',
    // stderr: timestamp each line via a FIFO pump we own (NOT a procsub) —
    // same orphan-holds-the-pipe fix as the agent wrapper above. The FIFO
    // lives in a per-run tmpdir (removed by cleanup()/trap) so a hard-killed
    // wrapper can never leave a stale FIFO in logs/ (2026-12-26 incident).
    'runtmp="$(mktemp -d "$HUB/logs/.dispatch-$$.XXXXXX" 2>/dev/null || mktemp -d)"',
    'errfifo="$runtmp/stderr.fifo"',
    'if mkfifo "$errfifo" 2>/dev/null; then',
    '  (while IFS= read -r line || [ -n "$line" ]; do printf "%s %s\\\\n" "$(ts)" "$line"; done) < "$errfifo" >> "$stderrlog" &',
    '  pump_pid=$!',
    '  stderr_target="$errfifo"',
    'else',
    '  stderr_target="$stderrlog"',
    'fi',
    '"$cli" $pflag "$pfile" $extra >> "$agentlog" 2>"$stderr_target"',
    'code=$?',
    'if [ -n "$pump_pid" ]; then',
    '  rm -rf "$runtmp" 2>/dev/null || true',
    '  sleep 0.3 2>/dev/null || true',
    '  kill "$pump_pid" 2>/dev/null || true',
    '  wait "$pump_pid" 2>/dev/null || true',
    'fi',
    'end_ms=$(date +%s%3N 2>/dev/null || python3 -c "import time;print(int(time.time()*1000))")',
    'dur=$((end_ms - start_ms))',
    'printf "%s === dispatch end slug=hub code=%s duration_ms=%s ===\\n" "$(ts)" "$code" "$dur" >> "$agentlog"',
    'printf "%s === dispatch end slug=hub code=%s duration_ms=%s ===\\n" "$(ts)" "$code" "$dur" >> "$stderrlog"',
    'printf "%s control-plane: cli_exit slug=hub code=%s duration_ms=%s t=%s\\n" "$(ts)" "$code" "$dur" "$(ts)" >> "$cplog"',
    'if [ "$code" -ne 0 ] && command -v node >/dev/null 2>&1; then',
    '  node -e "try{require(process.argv[1]).notifyAgentExitFromLogs(process.argv[2],process.argv[3],Number(process.argv[4]))}catch(e){}" "$HUB/control-plane/lib/dispatcher.js" "$HUB" hub "$code" >>"$cplog" 2>&1 || true',
    'fi',
    'exit "$code"',
  ].join('\n');

  const child = spawn('bash', [
    '-c', script, '_', hub, cliSettings.cli, cliSettings.promptFlag, cliSettings.extraArgs,
    promptFile, agentLog, agentStderr, runtimeCwd, safetyModule, turnJsonBase,
  ], {
    detached: true,
    stdio: 'ignore',
    // BIZAGENT_HUB / BIZAGENT_AGENT_SLUG so hire_helper can attribute pool slots
    // (and agent-runtime can load settings.mcp from registry.json).
    // BIZAGENT_CONVERSATION_ID lets in-turn tools (defer.sh) thread follow-up
    // mail back to this chat instead of the pinned-General fallback
    // (2026-11-28 defer-wake escalation misrouted to General).
    env: {
      ...process.env,
      BIZAGENT_HUB: hub,
      BIZAGENT_AGENT_SLUG: 'hub',
      BIZAGENT_CONVERSATION_ID: conversationId || '',
    },
  });

  child.on('exit', (code) => {
    const opStop = wasOperatorStopped(hub, 'hub');
    if (code === 0 || code === null) {
      try {
        recordProviderSuccess(hub, agentProvider(loadRegistry(hub), 'hub'));
      } catch (_err) { /* ignore */ }
    }
    if (code !== 0 && code !== null && !opStop) {
      const stderrTail = readStderrTail(agentStderr);
      recordAgentError(hub, 'hub', code, stderrTail, conversationId);
    }
    // Backup if shell EXIT hook did not clear the pending turn (tick also drains).
    let action = opStop ? 'operator_stop' : '';
    if (!opStop && conversationId) {
      const stillPending = readPendingHubTurns(hub).some(
        (t) => t.conversationId === conversationId && t.startedAt === startedAt,
      );
      if (stillPending) {
        try {
          const result = onHubCliExit(hub, {
            conversationId,
            logByteOffset: logOffset,
            stderrByteOffset: stderrOffset,
            startedAt,
            agentLog,
            agentStderr,
            replyBodyFile,
            pendingInboxFiles: hubTurnPendingFiles,
            exitCode: code,
          });
          action = (result && result.action) || '';
        } catch (_err) {
          /* tick drain will retry */
        }
      }
    }
    logEvent(hub, {
      event: 'hub_turn_completed',
      via: 'cold',
      ok: code === 0,
      exit_code: code,
      action,
      conversation_id: conversationId || '',
    });
    if (
      action !== 'operator_stop'
      && (action === 'failed'
        || action === 'failed-retry-queued'
        || (code !== 0 && code !== null && action !== 'reserved-body' && action !== 'ok-existing'))
    ) {
      try { clearDispatchStateUnlessOperatorStop(hub, 'hub'); } catch (_e) { /* ignore */ }
    }
  });

  child.unref();
  logEvent(hub, {
    event: 'cli_launched',
    slug: 'hub',
    via: 'cold',
    turn: path.basename(promptFile),
    cwd: path.basename(runtimeCwd),
  });
}

function dispatchPendingAgents(config) {
  const agents = agentsFromRegistry(config.registry);
  // Per-provider buckets (2026-10-22): pending agents are grouped by the
  // provider resolved from their registry model/provider fields instead of
  // one global agent pool, and each provider has its own slot cap and
  // rate-limit cooldown. A Venice 429 no longer idles agents on other
  // providers. The hub keeps its own bucket (hub_slots, default 1); its
  // cooldown is keyed by the hub's provider so a hub 429 freezes that
  // provider's product-agent bucket too. Agents whose provider cannot be
  // identified share the '' bucket, gated by the fleet-wide cooldown file.
  // If a turn retries/falls back onto a different provider (registry change),
  // it simply re-queues into that provider's bucket on the next tick — the
  // failed provider's cooldown does not follow it.
  const allowConcurrency = config.allowConcurrency !== false;
  // Safe mode (health emergency, 2026-11-01 operator request): suspend ONLY
  // product-agent dispatches. The hub PTL keeps its turns so it can run
  // cleanup (e.g. free disk space) and message the operator. The emergency
  // trigger itself is untouched (lib/health.js mitigate); this is only the
  // "what gets stopped" side. Centralized here so every dispatch entry point
  // (server tick, dispatch-once cron) behaves identically.
  const suspendProductAgents = config.suspendProductAgents === true
    || safeMode.isSafeMode(config.hub);
  // allow_concurrency=false (or BIZAGENT_ALLOW_CONCURRENCY=0): at most one
  // live turn at a time across hub + product agents (serial; local CPU).
  const hubSlots = allowConcurrency ? Math.max(1, Number(config.hubSlots || 1)) : 1;
  const agentSlots = allowConcurrency ? Math.max(1, Number(config.agentSlots || config.maxConcurrency || 8)) : 1;
  // Default cap for providers not listed in the agent_slots map (or when
  // agent_slots is still a plain number — legacy config stays valid).
  const slotsByProvider = allowConcurrency ? (config.agentSlotsByProvider || {}) : {};
  const slotCapFor = (provider) => {
    if (!allowConcurrency) return 1;
    const mapped = slotsByProvider[provider];
    return Math.max(1, Number(mapped || agentSlots));
  };
  let hubRunning = liveHubCount(config.hub, config.lockLeaseSecs);
  // Per-provider live counts for product agents (buckets come from the registry).
  const runningByProvider = {};
  let agentRunning = 0;
  for (const agent of agents) {
    if (!isAgentActive(config.hub, agent.slug, config.lockLeaseSecs)) continue;
    const provider = agentProvider(config.registry, agent.slug);
    runningByProvider[provider] = (runningByProvider[provider] || 0) + 1;
    agentRunning += 1;
  }
  let launched = 0;
  let skippedLocked = 0;
  let skippedCap = 0;
  let skippedCooldown = 0;
  let skippedQueue = 0;
  let skippedSpacing = 0;
  let skippedSuspended = 0;
  let skippedRepeat = 0;
  let skippedPreflight = 0;
  const retrySecs = dispatchRetrySecs(config);
  const serialBusy = () => !allowConcurrency && (hubRunning + agentRunning) >= 1;
  // Fleet-wide fallback cooldown (unnamed file): gates every launch, for
  // providers we cannot identify from the model string and as a hard stop.
  const fleetCooldownSecs = rateLimitCooldownRemaining(config.hub);
  // API queue (2026-10-23): minimum spacing between two launches on the same
  // provider (default 500ms) so calls to one provider are serialized. Tick
  // granularity is coarser than 500ms, so the first launch in a tick always
  // goes and the next same-provider launch waits for a later tick.
  const minIntervalMs = apiMinIntervalMs(config.registry);
  const lastLaunchAtByProvider = new Map();
  const apiQueueOpen = (provider) => {
    if (minIntervalMs <= 0) return true;
    const last = lastLaunchAtByProvider.get(provider) || 0;
    return Date.now() - last >= minIntervalMs;
  };
  const noteLaunch = (provider) => lastLaunchAtByProvider.set(provider, Date.now());
  // Provider queue (2026-10-23): a provider with consecutive failures backs
  // off exponentially; past the max-retry limit its pending mail is HELD
  // (no automatic retries until the operator/hub resumes the queue, or the
  // hold auto-resumes after settings.dispatch.hold_cooldown_secs — 2026-11-14:
  // a hold must never latch forever).
  const queueGate = (provider) => {
    const gate = providerQueueGate(config.hub, provider);
    return { ...gate, open: !gate.held && gate.backoffRemaining <= 0 };
  };

  const hubNew = pendingUndispatchedMail(config.hub, 'hub', retrySecs, config.lockLeaseSecs);
  if (hubNew.length > 0) {
    const hubProvider = agentProvider(config.registry, 'hub');
    // Repeat-loop hold (2026-11-21): the hub repeated the same useless turn
    // 3× — dispatch is held until the operator picks Skip / Retry / Leave.
    const hubRepeat = readRepeatLoopState(config.hub, 'hub');
    if (hubRepeat && hubRepeat.held) {
      skippedRepeat += 1;
    } else if (fleetCooldownSecs > 0 || rateLimitCooldownRemaining(config.hub, hubProvider) > 0) {
      skippedCooldown += 1;
    } else {
      const hubQueue = queueGate(hubProvider);
      if (!hubQueue.open) {
        skippedQueue += 1;
        if (hubQueue.held) noteQueueHoldSkip(config.hub, hubProvider);
        noteProviderBackoffSkip(config.hub, hubProvider, hubQueue, 'hub');
      } else if (preflight.preflightGate(config.hub, hubProvider, config.hubModel || '').block) {
        skippedPreflight += 1;
      } else if (serialBusy() || hubRunning >= hubSlots) {
        skippedCap += 1;
      } else if (!apiQueueOpen(hubProvider)) {
        skippedSpacing += 1;
      } else if (tryLock(config.hub, 'hub', config.lockLeaseSecs)) {
        markMailDispatched(config.hub, 'hub', hubNew, retrySecs, config.lockLeaseSecs);
        try {
          launchHub(config);
          launched += 1;
          hubRunning += 1;
          noteLaunch(hubProvider);
        } catch (err) {
          try { fs.rmSync(lockDir(config.hub, 'hub'), { recursive: true, force: true }); } catch (_e) { /* ignore */ }
          logEvent(config.hub, {
            event: 'hub_launch_error',
            message: err.message,
            status: 'error',
          });
        }
      } else {
        skippedLocked += 1;
      }
    }
  }

  // Silent-retry drain (2026-12-18 framework bug): a hub turn that silently
  // stopped queues a retry in hub-turn-retries.json and re-arms the SAME
  // unarchived inbox mail — but the agent often archives its mail before it
  // dies, leaving the queued retry with nothing to re-dispatch (observed live:
  // the retry only fired when the operator's next message piggybacked a
  // dispatch). Drain queued retries on the tick itself: launch a fresh turn
  // for the recorded conversation, independent of any new mail. Same gates as
  // a mail dispatch (repeat hold, cooldowns, queue hold, preflight, spacing,
  // slots, lock); pending hub mail always wins the hub slot first. The ladder
  // stays bounded: each failed retry re-queues while attempt ≤
  // MAX_SILENT_RETRIES, and the exhausted ladder posts the operator fallback
  // and marks the entry 'failed', so the drain stops on its own.
  if (hubNew.length === 0 && hubRunning < hubSlots && !serialBusy()) {
    const retryConv = peekHubTurnRetry(config.hub);
    if (retryConv && !getConversation(config.hub, retryConv)) {
      // Conversation deleted since the failure — drop the stale retry so it
      // cannot head-of-line-block other queued conversations.
      clearHubTurnRetry(config.hub, retryConv);
      logEvent(config.hub, { event: 'hub_retry_dropped', conversation_id: retryConv, reason: 'conversation_missing' });
    } else if (retryConv && !wasOperatorStopped(config.hub, 'hub')) {
      const hubProvider = agentProvider(config.registry, 'hub');
      const hubRepeat = readRepeatLoopState(config.hub, 'hub');
      if (hubRepeat && hubRepeat.held) {
        skippedRepeat += 1;
      } else if (fleetCooldownSecs > 0 || rateLimitCooldownRemaining(config.hub, hubProvider) > 0) {
        skippedCooldown += 1;
      } else {
        const hubQueue = queueGate(hubProvider);
        if (!hubQueue.open) {
          skippedQueue += 1;
          if (hubQueue.held) noteQueueHoldSkip(config.hub, hubProvider);
        } else if (preflight.preflightGate(config.hub, hubProvider, config.hubModel || '').block) {
          skippedPreflight += 1;
        } else if (!apiQueueOpen(hubProvider)) {
          skippedSpacing += 1;
        } else if (tryLock(config.hub, 'hub', config.lockLeaseSecs)) {
          // Consume the queued retry BEFORE launching so a crash between the
          // two can never double-fire it; a failed retry attempt re-queues.
          markHubTurnRetryDispatched(config.hub, retryConv);
          try {
            launchHub(config, { conversationId: retryConv });
            launched += 1;
            hubRunning += 1;
            noteLaunch(hubProvider);
            logEvent(config.hub, {
              event: 'hub_retry_drained',
              conversation_id: retryConv,
              t: nowIso(),
            });
          } catch (err) {
            try { fs.rmSync(lockDir(config.hub, 'hub'), { recursive: true, force: true }); } catch (_e) { /* ignore */ }
            logEvent(config.hub, {
              event: 'hub_launch_error',
              message: err.message,
              status: 'error',
            });
          }
        } else {
          skippedLocked += 1;
        }
      }
    }
  }

  for (const agent of agents) {
    const pending = pendingMail(config.hub, agent.slug);
    if (pending.length === 0) continue;
    if (suspendProductAgents) {
      skippedSuspended += 1;
      continue;
    }
    const fresh = pendingUndispatchedMail(config.hub, agent.slug, retrySecs, config.lockLeaseSecs);
    if (fresh.length === 0) {
      continue;
    }
    // Repeat-loop hold (2026-11-21): 3 identical consecutive no-op turns —
    // dispatch held until the operator picks Skip / Retry / Leave pending.
    const repeatState = readRepeatLoopState(config.hub, agent.slug);
    if (repeatState && repeatState.held) {
      skippedRepeat += 1;
      continue;
    }
    const provider = agentProvider(config.registry, agent.slug);
    if (fleetCooldownSecs > 0 || rateLimitCooldownRemaining(config.hub, provider) > 0) {
      skippedCooldown += 1;
      continue;
    }
    const agentQueue = queueGate(provider);
    if (!agentQueue.open) {
      skippedQueue += 1;
      if (agentQueue.held) noteQueueHoldSkip(config.hub, provider);
      noteProviderBackoffSkip(config.hub, provider, agentQueue, agent.slug);
      continue;
    }
    const launchModel = agent.model || config.agentDefaultModel || '';
    // Model-availability preflight (2026-11-21): a cached live check confirmed
    // this model is missing from the endpoint — hold the launch + card instead
    // of burning a turn on a guaranteed 404.
    if (preflight.preflightGate(config.hub, provider, launchModel).block) {
      skippedPreflight += 1;
      continue;
    }
    const running = runningByProvider[provider] || 0;
    if (serialBusy() || running >= slotCapFor(provider)) {
      skippedCap += 1;
      continue;
    }
    if (!apiQueueOpen(provider)) {
      skippedSpacing += 1;
      continue;
    }
    if (tryLock(config.hub, agent.slug, config.lockLeaseSecs)) {
      markMailDispatched(config.hub, agent.slug, fresh, retrySecs, config.lockLeaseSecs);
      // Provider rotation (2026-11-21): a transient-failure override launches
      // this turn on the next configured provider instead of the failing one.
      const rotation = providerRotationOverride(config.hub, agent.slug);
      if (rotation) {
        try {
          logEvent(config.hub, {
            event: 'provider_rotation_launch',
            slug: agent.slug,
            from_provider: provider,
            to_provider: rotation.provider,
            model: rotation.model || '',
            t: nowIso(),
          });
        } catch (_err) { /* ignore */ }
      }
      launchAgent(
        config,
        agent.slug,
        rotation ? rotation.model : launchModel,
        rotation ? rotation.provider : (agent.cliName || ''),
      );
      launched += 1;
      runningByProvider[provider] = running + 1;
      agentRunning += 1;
      noteLaunch(provider);
    } else {
      skippedLocked += 1;
    }
  }

  return {
    launched,
    skippedLocked,
    skippedCap,
    skippedCooldown,
    skippedQueue,
    skippedSpacing,
    skippedSuspended,
    skippedRepeat,
    skippedPreflight,
    suspendProductAgents,
    running: hubRunning + agentRunning,
    hubRunning,
    agentRunning,
    hubSlots,
    agentSlots,
    agentSlotsByProvider: slotsByProvider,
    runningByProvider,
    allowConcurrency,
    rateLimitCooldownSecs: maxRateLimitCooldownRemaining(config.hub),
  };
}

/** Tick backup: finish safety net for hub turns whose CLI has exited. */
function drainHubTurnSafety(config) {
  return drainPendingHubTurns(config.hub, () =>
    isAgentActive(config.hub, 'hub', config.lockLeaseSecs),
  );
}

// --- Incident-driven resilience (2026-11-21 hub work order) ------------------
// Hung-turn watchdog, repeat-loop detection, stale-lock surfacing, quarantine
// surfacing and provider rotation. All best-effort: never block a dispatch
// tick on a resilience failure.

/**
 * settings.dispatch.turn_timeout_secs — hung-turn watchdog timeout.
 * Default 45 min (incident review), clamp 60 s–24 h.
 */
function turnTimeoutSecs(registry) {
  const dispatch = (registry && registry.settings && registry.settings.dispatch) || {};
  const n = Number(dispatch.turn_timeout_secs);
  if (!Number.isFinite(n)) return 45 * 60;
  return Math.max(60, Math.min(24 * 3600, Math.floor(n)));
}

function watchdogStatePath(hub, slug) {
  return path.join(appDir(hub), 'watchdog', `${slug}.json`);
}

function readWatchdogState(hub, slug) {
  try {
    const s = JSON.parse(fs.readFileSync(watchdogStatePath(hub, slug), 'utf8'));
    return s && typeof s === 'object' ? s : {};
  } catch (_err) {
    return {};
  }
}

function writeWatchdogState(hub, slug, state) {
  try {
    fs.mkdirSync(path.dirname(watchdogStatePath(hub, slug)), { recursive: true });
    writeJsonAtomic(watchdogStatePath(hub, slug), state);
  } catch (_err) { /* best-effort */ }
}

/** A turn for this slug finished cleanly — reset the watchdog strike counter. */
function noteWatchdogRecovery(hub, slug) {
  const prev = readWatchdogState(hub, slug);
  if (!prev.consecutive) return;
  writeWatchdogState(hub, slug, { slug, consecutive: 0, recoveredAt: nowIso() });
}

/**
 * Relax a slug's dispatch markers so its still-unarchived pending mail
 * re-dispatches on the next tick (used by the watchdog after auto-stopping a
 * hung turn). No-op after a recent operator stop (those markers must hold).
 */
function requeueDispatchMarkers(hub, slug, retrySecs) {
  if (wasOperatorStopped(hub, slug)) return false;
  const target = dispatchStateFile(hub, slug);
  let state;
  try {
    state = JSON.parse(fs.readFileSync(target, 'utf8'));
  } catch (_err) {
    return false; // no markers — next tick decides fresh anyway
  }
  if (!state || !Array.isArray(state.handled) || state.handled.length === 0) return false;
  const now = Math.floor(Date.now() / 1000);
  const inboxDir = slug === 'hub' ? path.join(hub, 'inbox') : path.join(hub, 'agents', slug, 'inbox');
  const shifted = now - Math.max(1, Number(retrySecs || 0)) - 1;
  let changed = false;
  state.handled = state.handled.map((item) => {
    if (item && fs.existsSync(path.join(inboxDir, item.file))) {
      changed = true;
      return { ...item, dispatchedAt: shifted };
    }
    return item;
  });
  if (!changed) return false;
  try {
    writeJsonAtomic(target, state);
  } catch (_err) {
    return false;
  }
  return true;
}

/**
 * Hung-turn watchdog sweep: any turn (hub or product agent) whose lock is
 * older than turn_timeout_secs while a live process still holds it is
 * SIGKILLed (process group), its lock dropped, and its pending mail re-queued
 * so the next tick retries — self-healing instead of a lock held forever.
 * After 3 consecutive watchdog stops without a clean turn, the mail is HELD
 * (repeat-loop hold) instead of re-firing the same hang forever.
 * Returns the list of stopped slugs.
 */
function watchdogSweep(config) {
  const hub = config.hub;
  const timeoutSecs = turnTimeoutSecs(config.registry);
  let agentSlugs = [];
  try {
    const agentsDir = path.join(hub, 'agents');
    agentSlugs = fs.existsSync(agentsDir)
      ? fs.readdirSync(agentsDir).filter((s) => s !== 'hub')
      : [];
  } catch (_err) { /* best-effort */ }
  const stopped = [];
  for (const slug of ['hub', ...agentSlugs]) {
    const lock = lockDir(hub, slug);
    if (!fs.existsSync(lock)) continue;
    const ageSecs = lockAgeSecs(lock);
    if (ageSecs < timeoutSecs) continue;
    // Only act when a live process actually holds the lock — plain stale
    // locks (dead pid) belong to the recovery sweep / tryLock reclaim.
    if (!isAgentActive(hub, slug, config.lockLeaseSecs)) continue;
    const killed = killLockProcessGroup(hub, lock) || killLeftoverAgentCli(hub, slug);
    try { fs.rmSync(lock, { recursive: true, force: true }); } catch (_err) { /* ignore */ }
    const prev = readWatchdogState(hub, slug);
    const consecutive = Number(prev.consecutive || 0) + 1;
    writeWatchdogState(hub, slug, {
      slug,
      consecutive,
      last_stop_at: Math.floor(Date.now() / 1000),
      last_age_secs: ageSecs,
      t: nowIso(),
    });
    const mins = Math.max(1, Math.round(ageSecs / 60));
    const limitMins = Math.round(timeoutSecs / 60);
    let requeued = false;
    if (consecutive >= 3) {
      // Same turn hung three times in a row — hold and ask the operator
      // instead of burning dispatch slots on a guaranteed hang.
      setRepeatLoopHold(hub, slug, `watchdog:${consecutive}`);
    } else {
      requeued = requeueDispatchMarkers(hub, slug, dispatchRetrySecs(config));
    }
    try {
      recordRecentError(hub, {
        ts: Date.now(),
        slug,
        kind: 'watchdog_stop',
        title: `Turn stopped automatically after ${mins} min`,
        summary: `The ${slug} turn ran ${mins} minutes without finishing — over the ${limitMins} min watchdog limit — so it was stopped.`,
        fix: requeued
          ? 'The pending mail was re-queued and runs again on the next dispatch tick.'
          : 'The pending mail is held — use Skip / Retry on the repeat card.',
        conversationId: '',
      });
    } catch (_err) { /* ignore */ }
    try {
      logEvent(hub, {
        event: 'turn_watchdog_stop',
        slug,
        age_secs: ageSecs,
        timeout_secs: timeoutSecs,
        killed: !!killed,
        requeued,
        consecutive,
        t: nowIso(),
      });
    } catch (_err) { /* ignore */ }
    stopped.push({ slug, age_secs: ageSecs, killed: !!killed, requeued, consecutive });
  }
  return stopped;
}

// --- Repeat-loop detection ----------------------------------------------------
// An agent that exits cleanly but repeats the same useless turn forever is not
// caught by any exit-code logic. After 3 consecutive clean turns over the same
// still-unarchived pending mail, dispatch is held and the operator is asked:
// Skip / Retry / Leave pending.

function repeatLoopStatePath(hub, slug) {
  return path.join(appDir(hub), 'repeat-loop', `${slug}.json`);
}

// Clean exits over pending mail younger than this are not "no-op turns" —
// multi-turn tasks legitimately leave mail pending across turns.
const REPEAT_LOOP_GRACE_MSECS = 30 * 60 * 1000;

function readRepeatLoopState(hub, slug) {
  try {
    const s = JSON.parse(fs.readFileSync(repeatLoopStatePath(hub, slug), 'utf8'));
    return s && typeof s === 'object' ? s : null;
  } catch (_err) {
    return null;
  }
}

function writeRepeatLoopState(hub, slug, state) {
  try {
    fs.mkdirSync(path.dirname(repeatLoopStatePath(hub, slug)), { recursive: true });
    writeJsonAtomic(repeatLoopStatePath(hub, slug), state);
  } catch (_err) { /* best-effort */ }
}

function clearRepeatLoopState(hub, slug) {
  try {
    fs.rmSync(repeatLoopStatePath(hub, slug), { force: true });
  } catch (_err) { /* ignore */ }
}

/** Set/refresh a repeat-loop hold (also used by the watchdog after 3 hangs). */
function setRepeatLoopHold(hub, slug, reason) {
  const prev = readRepeatLoopState(hub, slug) || {};
  const state = {
    slug,
    key: prev.key || reason || 'repeat',
    count: Math.max(Number(prev.count || 0), 3),
    reason: reason || prev.reason || 'repeat',
    held: true,
    acknowledged: false,
    updatedAt: nowIso(),
  };
  writeRepeatLoopState(hub, slug, state);
  try {
    recordRecentError(hub, {
      ts: Date.now(),
      slug,
      kind: 'repeat_loop',
      title: `Agent ${slug} is repeating the same turn`,
      summary: `${Math.max(3, Number(prev.count || 0))} consecutive turns over the same pending mail finished without archiving it — dispatch is held so it stops looping.`,
      fix: 'Choose an action on this card: Skip (archive the mail), Retry (run it once more), or Leave pending.',
      conversationId: '',
    });
  } catch (_err) { /* ignore */ }
  try {
    logEvent(hub, { event: 'repeat_loop_hold', slug, reason: state.reason, t: nowIso() });
  } catch (_err) { /* ignore */ }
  return state;
}

/**
 * Called after a CLEAN exit (code 0). When the slug's pending inbox mail is
 * exactly the set that was dispatched (still unarchived), the turn produced
 * no observable progress — count consecutive no-op turns and hold at 3.
 */
function noteCleanTurnExit(hub, slug) {
  let pending = [];
  try { pending = pendingMail(hub, slug); } catch (_err) { return null; }
  if (!pending.length) {
    clearRepeatLoopState(hub, slug);
    return null;
  }
  const handled = readDispatchState(hub, slug);
  const allDispatched = pending.every((file) => {
    try {
      const fp = dispatchFingerprint(file);
      return handled.some((item) => sameFingerprint(item, fp));
    } catch (_err) {
      return false;
    }
  });
  if (!allDispatched) {
    // Fresh/changed mail — not a repeat of the same turn.
    clearRepeatLoopState(hub, slug);
    return null;
  }
  // Progress signal (2026-12-06 ternary-test relaunch loop): a clean turn that
  // archived SOME of its dispatched mail made progress — the remainder is a new
  // situation, not a repeat. Markers for archived mail are only dropped at the
  // next markMailDispatched, so a stale marker for a now-gone file here means
  // this turn did archive something. Clear the counters so the recovery sweep
  // may still re-dispatch the remainder quickly.
  const pendingBasenames = new Set(pending.map((f) => path.basename(f)));
  if (handled.some((item) => item && item.file && !pendingBasenames.has(item.file))) {
    clearRepeatLoopState(hub, slug);
    return null;
  }
  const key = pending.map((f) => path.basename(f)).sort().join('|');
  const prev = readRepeatLoopState(hub, slug);
  // No-op counter: consecutive clean exits over this exact unchanged pending
  // set, counted regardless of mail age. The periodic recovery sweep
  // (startup-recovery.js) stops re-queueing a slug once noop >= 1 — a
  // completed clean turn over unchanged mail must not be re-fired every sweep
  // (2026-12-06: 22 relaunches in 50 min on one unarchived mail). The
  // count/hold logic below keeps its own mail-age grace.
  const noop = prev && prev.key === key && !prev.held ? Number(prev.noop || 0) + 1 : 1;
  // CR 2026-11-21 exemption: supported flows deliberately leave mail pending
  // across clean turns — multi-turn tasks and defer-wake reminders. Don't
  // count a clean exit as a repeat while every pending mail is still young
  // (default 30 min) or explicitly carries a defer marker; a genuinely stuck
  // loop on older, non-deferred mail still trips after 3 turns.
  const allExempt = pending.every((file) => {
    try {
      if (isDeferWakeMail(file)) return true;
      return Date.now() - fs.statSync(file).mtimeMs < REPEAT_LOOP_GRACE_MSECS;
    } catch (_err) {
      return false;
    }
  });
  if (prev && prev.held) {
    // Already held — keep the hold, just note the continued repetition.
    const state = { ...prev, count: Number(prev.count || 0) + 1, updatedAt: nowIso() };
    writeRepeatLoopState(hub, slug, state);
    return state;
  }
  if (allExempt) {
    // Exempt from the hold counter, but still record the no-op so the
    // recovery sweep will not re-fire this completed turn.
    const state = { slug, key, count: 0, noop, held: false, acknowledged: false, updatedAt: nowIso() };
    writeRepeatLoopState(hub, slug, state);
    return null;
  }
  const count = prev && prev.key === key ? Number(prev.count || 0) + 1 : 1;
  if (count >= 3) {
    return setRepeatLoopHold(hub, slug, key);
  }
  const state = { slug, key, count, noop, held: false, acknowledged: false, updatedAt: nowIso() };
  writeRepeatLoopState(hub, slug, state);
  return state;
}

/**
 * Called after a FAILED exit (code !== 0) whose failure kind is retryable —
 * the dispatcher is about to re-dispatch the same pending mail after the
 * failure backoff. Count consecutive failed turns over the same unchanged
 * pending set and trip the same repeat-loop hold at 3. This closes the last
 * unbounded relaunch loop (2026-12-06 ternary-test: 17 relaunches on one mail;
 * the clean-exit detector only sees code-0 turns, and a turn that crashes or
 * is loop-guarded out exits non-zero and retried forever at ~1/min). Strong-
 * model agents are unaffected: three consecutive failed turns over the same
 * mail is a broken loop under any model, and the hold asks the operator
 * instead of burning launches. defer-wake mail is exempt (deliberate re-fire
 * fuel); mail-age grace does NOT apply — a fast crash loop burns launches no
 * matter how young the mail is.
 */
const REPEAT_LOOP_FAIL_LIMIT = 3;
// The in-CP child 'exit' handler and the wrapper's log-based notify can both
// report the SAME failed turn within seconds — count one turn, not two.
const REPEAT_FAIL_DEDUP_MSECS = 30 * 1000;

function noteFailedTurnExit(hub, slug) {
  let pending = [];
  try { pending = pendingMail(hub, slug); } catch (_err) { return null; }
  if (!pending.length) {
    clearRepeatLoopState(hub, slug);
    return null;
  }
  const handled = readDispatchState(hub, slug);
  const allDispatched = pending.every((file) => {
    try {
      const fp = dispatchFingerprint(file);
      return handled.some((item) => sameFingerprint(item, fp));
    } catch (_err) {
      return false;
    }
  });
  if (!allDispatched) {
    // Fresh/changed mail — not a repeat of the same failing turn.
    clearRepeatLoopState(hub, slug);
    return null;
  }
  const allDeferred = pending.every((file) => isDeferWakeMail(file));
  if (allDeferred) return null;
  const key = pending.map((f) => path.basename(f)).sort().join('|');
  const prev = readRepeatLoopState(hub, slug);
  if (prev && prev.held) {
    // Already held — keep the hold, just note the continued repetition.
    const state = { ...prev, count: Number(prev.count || 0) + 1, updatedAt: nowIso() };
    writeRepeatLoopState(hub, slug, state);
    return state;
  }
  const now = Date.now();
  if (
    prev && prev.key === key && prev.lastFailTs
    && now - Number(prev.lastFailTs) < REPEAT_FAIL_DEDUP_MSECS
  ) {
    return null; // duplicate notification of the same failed turn
  }
  const fails = prev && prev.key === key ? Number(prev.fails || 0) + 1 : 1;
  if (fails >= REPEAT_LOOP_FAIL_LIMIT) {
    const state = setRepeatLoopHold(hub, slug, key);
    writeRepeatLoopState(hub, slug, { ...state, fails, lastFailTs: now });
    return state;
  }
  const state = {
    slug,
    key,
    count: 0,
    fails,
    noop: prev && prev.key === key ? Number(prev.noop || 0) : 0,
    held: false,
    acknowledged: false,
    lastFailTs: now,
    updatedAt: nowIso(),
  };
  writeRepeatLoopState(hub, slug, state);
  return state;
}

/**
 * Operator resolution for a repeat-loop hold:
 *   skip  — archive the pending mail (the loop stops; work is discarded)
 *   retry — clear the hold + markers so the mail re-dispatches once more
 *   leave — keep the mail pending and dispatch held (acknowledged)
 */
function resolveRepeatLoop(hub, slug, action) {
  const state = readRepeatLoopState(hub, slug);
  if (action === 'skip') {
    const inboxDir = slug === 'hub' ? path.join(hub, 'inbox') : path.join(hub, 'agents', slug, 'inbox');
    const archiveDir = path.join(inboxDir, 'archive');
    let moved = 0;
    for (const file of pendingMail(hub, slug)) {
      try {
        fs.mkdirSync(archiveDir, { recursive: true });
        const dest = path.join(archiveDir, path.basename(file));
        try { fs.renameSync(file, dest); } catch (_err) {
          fs.copyFileSync(file, dest);
          fs.unlinkSync(file);
        }
        moved += 1;
      } catch (_err) { /* best-effort */ }
    }
    clearRepeatLoopState(hub, slug);
    clearDispatchState(hub, slug);
    try { logEvent(hub, { event: 'repeat_loop_resolved', slug, action, moved, t: nowIso() }); } catch (_err) { /* ignore */ }
    return { ok: true, action, moved };
  }
  if (action === 'retry') {
    clearRepeatLoopState(hub, slug);
    clearDispatchState(hub, slug);
    try { logEvent(hub, { event: 'repeat_loop_resolved', slug, action, t: nowIso() }); } catch (_err) { /* ignore */ }
    return { ok: true, action };
  }
  // 'leave' (default): keep the hold, mark acknowledged so the card quiets down.
  if (state) {
    writeRepeatLoopState(hub, slug, { ...state, acknowledged: true, updatedAt: nowIso() });
  }
  try { logEvent(hub, { event: 'repeat_loop_resolved', slug, action: 'leave', t: nowIso() }); } catch (_err) { /* ignore */ }
  return { ok: true, action: 'leave' };
}

/** Age of the slug's current agent lock in seconds (0 when no lock is held). */
function turnAgeSecs(hub, slug) {
  const lock = lockDir(hub, slug);
  if (!fs.existsSync(lock)) return 0;
  const age = lockAgeSecs(lock);
  // Server-side sanity clamp (2026-11-21 incident): a live turn can never
  // outlive the hung-turn watchdog (settings.dispatch.turn_timeout_secs) by
  // more than the kill grace, so anything beyond that bound is bogus data —
  // e.g. an epoch leaking through a zeroed start file. Report unknown (0)
  // instead of letting the console render "running 29921391m".
  let bound = 45 * 60;
  try {
    bound = turnTimeoutSecs(loadRegistry(hub));
  } catch (_err) { /* default bound */ }
  if (age > bound + 300) return 0;
  return age;
}

// --- Stale-lock surfacing (card-resolvable, no SSH) ---------------------------
// tryLock refuses to reclaim a lock whose wrapper pid is dead while an
// orphaned bizagent-agent CLI child still exists — exactly the state that left
// a hub.lock stuck in the incident. Surface those so the console card can
// clear them with one click.

function staleLockList(hub) {
  const out = [];
  const check = (slug) => {
    const lock = lockDir(hub, slug);
    if (!fs.existsSync(lock)) return;
    let pid = '';
    try { pid = fs.readFileSync(path.join(lock, 'pid'), 'utf8').trim(); } catch (_err) { /* none */ }
    if (pidAlive(pid)) return; // live owner — the watchdog's domain
    if (!findAgentCliPid(hub, slug)) return; // plain stale — tryLock reclaims it
    out.push({ slug, age_secs: lockAgeSecs(lock) });
  };
  check('hub');
  try {
    const agentsDir = path.join(hub, 'agents');
    for (const slug of fs.existsSync(agentsDir) ? fs.readdirSync(agentsDir) : []) {
      if (slug === 'hub') continue;
      check(slug);
    }
  } catch (_err) { /* best-effort */ }
  return out;
}

/**
 * One-click stale-lock clear (console card): kill the orphaned CLI child and
 * drop the lock so dispatch can proceed. Returns true when something was cleared.
 */
function forceClearStaleLock(hub, slug) {
  const lock = lockDir(hub, slug);
  const killed = killLeftoverAgentCli(hub, slug);
  let cleared = false;
  try {
    if (fs.existsSync(lock)) {
      fs.rmSync(lock, { recursive: true, force: true });
      cleared = true;
    }
  } catch (_err) { /* ignore */ }
  try { logEvent(hub, { event: 'stale_lock_cleared', slug, killed: !!killed, t: nowIso() }); } catch (_err) { /* ignore */ }
  return killed || cleared;
}

// --- Quarantined-mail surfacing ------------------------------------------------
// Operator stops quarantine pending inbox mail (2026-11-21); until now the
// only discovery path was the PTL notice mail. Surface counts in the console.

function quarantinedMailSummary(hub) {
  const out = [];
  const check = (slug) => {
    const inboxDir = slug === 'hub' ? path.join(hub, 'inbox') : path.join(hub, 'agents', slug, 'inbox');
    const dir = path.join(inboxDir, 'quarantine');
    let files = [];
    try { files = fs.readdirSync(dir).filter((f) => f.endsWith('.md')); } catch (_err) { return; }
    if (!files.length) return;
    let subject = '';
    try {
      subject = mailSubjectFrom(
        fs.readFileSync(path.join(dir, files[files.length - 1]), 'utf8'),
        files[files.length - 1]
      );
    } catch (_err) { /* ignore */ }
    out.push({ slug, count: files.length, newest_subject: subject });
  };
  check('hub');
  try {
    const agentsDir = path.join(hub, 'agents');
    for (const slug of fs.existsSync(agentsDir) ? fs.readdirSync(agentsDir) : []) {
      if (slug === 'hub') continue;
      check(slug);
    }
  } catch (_err) { /* best-effort */ }
  return out;
}

/**
 * Operator-stop follow-up actions from the console card:
 *   redispatch — move quarantined mail back to the inbox and clear markers
 *   discard    — archive the quarantined mail (work is dropped)
 */
function resolveQuarantinedMail(hub, slug, action) {
  const inboxDir = slug === 'hub' ? path.join(hub, 'inbox') : path.join(hub, 'agents', slug, 'inbox');
  const quarantineDir = path.join(inboxDir, 'quarantine');
  const destDir = action === 'discard' ? path.join(inboxDir, 'archive') : inboxDir;
  let moved = 0;
  let files = [];
  try { files = fs.readdirSync(quarantineDir).filter((f) => f.endsWith('.md')); } catch (_err) { /* none */ }
  for (const name of files) {
    try {
      fs.mkdirSync(destDir, { recursive: true });
      const dest = path.join(destDir, name);
      try { fs.renameSync(path.join(quarantineDir, name), dest); } catch (_err) {
        fs.copyFileSync(path.join(quarantineDir, name), dest);
        fs.unlinkSync(path.join(quarantineDir, name));
      }
      moved += 1;
    } catch (_err) { /* best-effort */ }
  }
  if (action === 'redispatch') {
    clearDispatchState(hub, slug);
  }
  try { logEvent(hub, { event: 'quarantine_resolved', slug, action, moved, t: nowIso() }); } catch (_err) { /* ignore */ }
  return { ok: true, action, moved };
}

// --- Provider rotation (transient provider flakiness) --------------------------
// After 2 consecutive transient failures (rate limit / network / parse) on an
// agent's provider, its next launch is overridden onto the next configured
// provider (cli.json order) that has a usable key. The override expires after
// 30 minutes and clears on the next clean exit, so the agent falls home.

function providerRotationFile(hub, slug) {
  return path.join(appDir(hub), 'provider-rotation', `${slug}.json`);
}

function providerRotationOverride(hub, slug) {
  try {
    const s = JSON.parse(fs.readFileSync(providerRotationFile(hub, slug), 'utf8'));
    if (!s || !s.provider) return null;
    if (Date.now() - Number(s.setAtMs || 0) > 30 * 60 * 1000) return null;
    return s;
  } catch (_err) {
    return null;
  }
}

function clearProviderRotation(hub, slug) {
  try { fs.rmSync(providerRotationFile(hub, slug), { force: true }); } catch (_err) { /* ignore */ }
}

/**
 * Pick the next rotation provider after `failingProvider` in cli.json order
 * that has a usable key (or is keyless by design). Returns {provider, model}
 * or null when there is nothing to rotate to.
 */
function nextRotationProvider(hub, cliJson, failingProvider) {
  let entries;
  try { entries = providerEntries(cliJson || {}); } catch (_err) { return null; }
  const keys = Object.keys(entries || {});
  if (keys.length < 2) return null;
  const fail = String(failingProvider || '').toLowerCase();
  const idx = keys.indexOf(fail); // -1 → rotation starts from the beginning
  for (let i = 1; i <= keys.length; i += 1) {
    const key = keys[(idx + i + keys.length) % keys.length];
    if (key === fail) continue;
    const entry = entries[key];
    if (!entry) continue;
    try {
      const keyEnv = String(entry.keyEnv || '').trim();
      if (keyEnv && !entry.optionalKey && !providerApiKey(hub, entry)) continue;
    } catch (_err) { /* assume usable */ }
    const model = String(entry.model || (Array.isArray(entry.models) && entry.models[0]) || '').trim();
    return { provider: key, model };
  }
  return null;
}

/**
 * Record a transient provider failure and arm a rotation override for the
 * slug's next launch (after 2 consecutive failures on the same provider).
 */
function maybeArmProviderRotation(hub, slug, provider, consecutive) {
  if (Number(consecutive || 0) < 2) return null;
  const existing = providerRotationOverride(hub, slug);
  if (existing && existing.provider && existing.provider !== String(provider || '').toLowerCase()) return existing;
  let cliJson = {};
  try { cliJson = JSON.parse(fs.readFileSync(path.join(hub, 'cli.json'), 'utf8')); } catch (_err) { /* none */ }
  const next = nextRotationProvider(hub, cliJson, provider);
  if (!next) return null;
  const state = {
    slug,
    from_provider: provider || '',
    provider: next.provider,
    model: next.model,
    setAtMs: Date.now(),
    t: nowIso(),
  };
  try {
    fs.mkdirSync(path.dirname(providerRotationFile(hub, slug)), { recursive: true });
    writeJsonAtomic(providerRotationFile(hub, slug), state);
  } catch (_err) { /* best-effort */ }
  try {
    logEvent(hub, {
      event: 'provider_rotation_armed',
      slug,
      from_provider: provider || '',
      to_provider: next.provider,
      model: next.model,
      t: nowIso(),
    });
  } catch (_err) { /* ignore */ }
  return state;
}

// --- Auth failure loops ---------------------------------------------------------
// On an auth failure the turn must not retry-loop (it burns dispatch slots and
// can lock the account). Hold the mail (non-transient path) and ask the
// operator for a fresh key via a DGen form-request — once per slug per day.

function authFormRequestStatePath(hub, slug) {
  return path.join(appDir(hub), 'auth-form-request', `${slug}.json`);
}

function maybeEmitAuthFormRequest(hub, slug, provider) {
  const statePath = authFormRequestStatePath(hub, slug);
  try {
    const prev = JSON.parse(fs.readFileSync(statePath, 'utf8'));
    if (prev && prev.slug === slug && Date.now() - Number(prev.ts || 0) < 24 * 60 * 60 * 1000) {
      return false;
    }
  } catch (_err) { /* first request */ }
  try {
    fs.mkdirSync(path.dirname(statePath), { recursive: true });
    writeJsonAtomic(statePath, { slug, ts: Date.now(), t: nowIso() });
  } catch (_err) { /* best-effort */ }
  const prov = provider || 'the provider';
  try {
    writeOutboxMessage(hub, {
      from: slug,
      to: 'hub',
      kind: 'form-request',
      subject: `API key needed for ${prov} (${slug})`,
      body: [
        `<{Update the ${prov} API key for ${slug}}`,
        `  ${prov} API key [P:api_key,256]`,
        `  <{[B:cancel,Cancel][B:submit,Save key]}>`,
      ].join('\n'),
    });
  } catch (_err) { /* best-effort */ }
  try {
    logEvent(hub, { event: 'auth_form_request', slug, provider: prov, t: nowIso() });
  } catch (_err) { /* ignore */ }
  return true;
}

// --- Context-overflow auto-compact + single retry (hub turns) -------------------

function contextOverflowRetryPath(hub) {
  return path.join(appDir(hub), 'context-overflow-retry.json');
}

/**
 * Hub turn hit a context overflow: compact the conversation's session history
 * and allow exactly one re-dispatch (guarded for 1 h per conversation).
 * Returns true when a retry was armed.
 */
function armContextOverflowRetry(hub, conversationId) {
  if (!conversationId) return false;
  let retries = {};
  try { retries = JSON.parse(fs.readFileSync(contextOverflowRetryPath(hub), 'utf8')); } catch (_err) { /* none */ }
  const prev = Number((retries && retries[conversationId]) || 0);
  if (prev && Date.now() - prev < 60 * 60 * 1000) return false; // already retried once recently
  try {
    compactHubSession(hub, getConversation(hub, conversationId));
  } catch (_err) { /* best-effort */ }
  try {
    retries = retries && typeof retries === 'object' ? retries : {};
    retries[conversationId] = Date.now();
    fs.mkdirSync(path.dirname(contextOverflowRetryPath(hub)), { recursive: true });
    writeJsonAtomic(contextOverflowRetryPath(hub), retries);
  } catch (_err) { /* best-effort */ }
  try {
    // CR 2026-11-21 minor: clearDispatchState(hub, 'hub') dropped EVERY hub
    // dispatch marker, re-dispatching all pending hub mail — not just the
    // conversation that overflowed. Clear only markers for mail bound to the
    // affected conversation (mail without a conversation_id stays held).
    clearDispatchStateForConversation(hub, 'hub', conversationId);
    logEvent(hub, {
      event: 'context_overflow_compact_retry',
      conversation_id: conversationId,
      t: nowIso(),
    });
  } catch (_err) { /* best-effort */ }
  return true;
}

/** Drop dispatch markers only for pending mail stamped with `conversationId`. */
function clearDispatchStateForConversation(hub, slug, conversationId) {
  if (!conversationId) return;
  const target = dispatchStateFile(hub, slug);
  try {
    const handled = readDispatchState(hub, slug);
    const mailDir = slug === 'hub' ? path.join(hub, 'inbox') : path.join(hub, 'agents', slug, 'inbox');
    const kept = handled.filter((item) => {
      let cid = '';
      try {
        cid = (fs.readFileSync(path.join(mailDir, item.file), 'utf8')
          .match(/^conversation_id:\s*(.+?)\s*$/m) || [])[1] || '';
      } catch (_err) { /* mail gone — keep the marker */ }
      return cid !== conversationId;
    });
    if (kept.length === handled.length) return; // nothing bound to this conversation
    writeJsonAtomic(target, { handled: kept.slice(-200) });
  } catch (_err) { /* best-effort */ }
}

/** Run-now (console button): clear everything that idles an agent's dispatch. */
function runAgentNow(hub, slug) {
  clearDispatchState(hub, slug);
  clearRepeatLoopState(hub, slug);
  writeWatchdogState(hub, slug, { slug, consecutive: 0, recoveredAt: nowIso() });
  try { fs.rmSync(operatorStopStampPath(hub, slug), { force: true }); } catch (_err) { /* ignore */ }
  try { logEvent(hub, { event: 'agent_run_now', slug, t: nowIso() }); } catch (_err) { /* ignore */ }
}

/** All repeat-loop holds (held or recently active) for the console banner. */
function listRepeatLoopHolds(hub) {
  const out = [];
  const check = (slug) => {
    const s = readRepeatLoopState(hub, slug);
    if (s && (s.held || s.count >= 2)) {
      out.push({
        slug,
        count: Number(s.count || 0),
        held: !!s.held,
        acknowledged: !!s.acknowledged,
        reason: String(s.reason || 'repeat').startsWith('watchdog') ? 'watchdog' : 'repeat',
        updated_at: s.updatedAt || '',
      });
    }
  };
  check('hub');
  try {
    const agentsDir = path.join(hub, 'agents');
    for (const slug of fs.existsSync(agentsDir) ? fs.readdirSync(agentsDir) : []) {
      if (slug === 'hub') continue;
      check(slug);
    }
  } catch (_err) { /* best-effort */ }
  return out;
}


module.exports = {
  dispatchPendingAgents,
  dispatchFingerprint,
  dispatchRetrySecs,
  drainHubTurnSafety,
  agentProvider,
  apiMinIntervalMs,
  ensureDispatchPrompt,
  ensureHubDaemon,
  failureBackoffLadder,
  holdCooldownSecs,
  autoResumeProviderQueue,
  listHeldProviderQueues,
  listProviderQueueBackoffs,
  noteProviderBackoffSkip,
  noteQueueHoldSkip,
  maxProviderFailures,
  providerQueueGate,
  recordProviderFailure,
  recordProviderSuccess,
  resumeProviderQueue,
  findAgentCliPid,
  getHubConversationId,
  getRecentHubInboxMessage,
  hubDaemonSock,
  isAgentActive,
  killLeftoverAgentCli,
  launchAgent,
  launchHub,
  launchHubCold,
  liveAgentCount,
  liveHubCount,
  liveRunCount,
  clearDispatchState,
  clearDispatchStateUnlessOperatorStop,
  backoffFailedDispatch,
  bannerErrorKey,
  agentRetrySecs,
  isProtectedStopPid,
  iterationCapTaskHint,
  markMailDispatched,
  markOperatorStop,
  markRateLimitCooldown,
  maxRateLimitCooldownRemaining,
  lastDistinctToolCalls,
  notifyAgentExitFromLogs,
  notifyIterationCap,
  pendingUndispatchedMail,
  preferWarmDaemon,
  promptFileFor,
  rateLimitCooldownRemaining,
  rateLimitCooldownSecs,
  recentErrorTtlSecs,
  readRecentErrors,
  readStderrTail,
  recordAgentError,
  requestHubDaemon,
  requestWarmHubCancel,
  requestWarmHubTurn,
  shouldNotifyIterationCap,
  stopAgentTurn,
  quarantineInboxAfterOperatorStop,
  suppressRedispatchAfterStop,
  tryLock,
  wasOperatorStopped,
  turnTimeoutSecs,
  watchdogSweep,
  noteWatchdogRecovery,
  requeueDispatchMarkers,
  readRepeatLoopState,
  setRepeatLoopHold,
  noteCleanTurnExit,
  noteFailedTurnExit,
  resolveRepeatLoop,
  staleLockList,
  forceClearStaleLock,
  turnAgeSecs,
  quarantinedMailSummary,
  resolveQuarantinedMail,
  providerRotationOverride,
  clearProviderRotation,
  maybeArmProviderRotation,
  maybeEmitAuthFormRequest,
  armContextOverflowRetry,
  runAgentNow,
  listRepeatLoopHolds,
};
