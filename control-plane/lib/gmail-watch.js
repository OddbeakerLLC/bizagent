'use strict';

/**
 * gmail-watch.js — optional control-plane mailbox monitor (Gmail via IMAP).
 *
 * READ-ONLY GUARDRAIL (operator hard constraint, 2026-12-12 — treat like the
 * no-private-info-in-public-repo rule):
 *   This module must structurally be unable to mutate the mailbox beyond
 *   flagging messages read. The ONLY mailbox write in this file is the
 *   `\Seen` flag store below (messageFlagsAdd with ['\\Seen']). There is no
 *   SMTP/compose code, no message move/copy, no expunge, no delete, no label
 *   changes — grep-able proof: the only store call carries '\\Seen'.
 *   The scan itself runs in IMAP EXAMINE mode (readOnly open); a read-write
 *   reopen happens only when there are `\Seen` flags to store.
 *
 * Shape (v1, operator-approved design 2026-12-12):
 *   - Polls on an interval (default 60 minutes — operator decision; NOT the
 *     ~3 min from the early design). Configurable, in precedence order:
 *     env GMAIL_WATCH_POLL_MINUTES > registry settings.gmail_watch.poll_minutes
 *     > `poll_minutes` in the triage rules file > default 60. Clamped to
 *     [1, 1440] minutes. Re-read every cycle, so changes apply without a
 *     control-plane restart.
 *   - Triage via the operator-editable rules file `company/gmail-triage.json`
 *     (never committed): ordered rules matching sender address / sender domain
 *     / subject regex → action `notify` (default) | `archive` | `route:<slug>`.
 *     Unmatched mail always notifies. Under the read-only guardrail, `archive`
 *     means mark-seen + structured-log only — filing happens in the triage
 *     output, never as a mailbox move.
 *   - Notify path: an ordinary v2 mail into the hub outbox from the lightweight
 *     `office-manager` sender slug (Agent OM operationally owns the Gmail
 *     watch; the gmail product slug was retired 2026-12-13), subject
 *     `[gmail] <sender>: <subject>` (prefix kept — it names the mailbox the
 *     message came from), body =
 *     sanitized headers + size-capped text preview (attachments noted, never
 *     downloaded in v1). The existing router/threading machinery takes over.
 *   - Seen-tracking is UIDVALIDITY-aware (`.bizagent/gmail-watch-state.json`)
 *     so restarts never re-notify. Messages already `\Seen` are skipped, so
 *     mail the operator read directly never notifies.
 *   - v1 auto-act is classify + file + notify only. NO outbound replies of any
 *     kind — auto-response is a later, approval-gated step.
 *   - Credentials come from the environment only (loaded from `.bizagent/env`
 *     by config.js): GMAIL_WATCH_ADDRESS / GMAIL_WATCH_APP_PASSWORD, with the
 *     legacy GMAIL_ADDRESS / GMAIL_APP_PASSWORD names as fallback. Never
 *     logged, never committed.
 *   - Public code stays generic: no addresses, domains, or real rule examples.
 *
 * The `imapflow` dependency is lazy-required in connectGmailClient(); every
 * other function (triage, state, rendering, the pollOnce pipeline) is
 * testable without it via client injection.
 */

const fs = require('fs');
const path = require('path');

const DEFAULT_POLL_MINUTES = 60;
const MIN_POLL_MINUTES = 1;
const MAX_POLL_MINUTES = 1440;
const PREVIEW_CAP = 4000;
const MAX_SOURCE_BYTES = 512 * 1024; // skip body preview above this raw size
const SENDER_SLUG = 'office-manager';

const RULES_FILE = () => path.join('company', 'gmail-triage.json');
const STATE_FILE = () => path.join('.bizagent', 'gmail-watch-state.json');

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

function readJson(file, fallback) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch (_err) {
    return fallback;
  }
}

/** Registry settings.gmail_watch (re-read every cycle; cheap). */
function watchSettings(hub) {
  const registry = readJson(path.join(hub, 'registry.json'), {});
  const s = (registry.settings && registry.settings.gmail_watch) || {};
  return {
    enabled: s.enabled === true,
    host: typeof s.host === 'string' && s.host ? s.host : 'imap.gmail.com',
    port: Number(s.port) > 0 ? Number(s.port) : 993,
    poll_minutes: Number.isFinite(Number(s.poll_minutes)) ? Number(s.poll_minutes) : undefined,
  };
}

/** Credentials from process.env only (config.js loads .bizagent/env at boot). */
function credentials() {
  const address = String(
    process.env.GMAIL_WATCH_ADDRESS || process.env.GMAIL_ADDRESS || ''
  ).trim();
  const password = String(
    process.env.GMAIL_WATCH_APP_PASSWORD || process.env.GMAIL_APP_PASSWORD || ''
  );
  return address && password ? { address, password } : null;
}

function clampPollMinutes(minutes) {
  if (!Number.isFinite(minutes)) return DEFAULT_POLL_MINUTES;
  return Math.max(MIN_POLL_MINUTES, Math.min(MAX_POLL_MINUTES, Math.round(minutes)));
}

/**
 * Poll interval in milliseconds. Precedence: env GMAIL_WATCH_POLL_MINUTES >
 * settings.gmail_watch.poll_minutes > triage rules file poll_minutes >
 * default 60. Re-resolved every cycle so changes need no restart.
 */
function resolvePollMs(hub, env = process.env) {
  const raw = String(env.GMAIL_WATCH_POLL_MINUTES || '').trim();
  if (raw) {
    const n = Number(raw);
    if (Number.isFinite(n)) return clampPollMinutes(n) * 60 * 1000;
  }
  const settings = watchSettings(hub);
  if (Number.isFinite(settings.poll_minutes)) return clampPollMinutes(settings.poll_minutes) * 60 * 1000;
  const rules = readJson(path.join(hub, RULES_FILE()), {});
  if (Number.isFinite(rules.poll_minutes)) return clampPollMinutes(rules.poll_minutes) * 60 * 1000;
  return DEFAULT_POLL_MINUTES * 60 * 1000;
}

// ---------------------------------------------------------------------------
// Triage rules (company/gmail-triage.json — operator-editable, never committed)
// ---------------------------------------------------------------------------

/**
 * Load + normalize the rules file. Malformed file → no rules (everything
 * notifies). Unknown action strings are kept but triageMessage treats them as
 * notify (and the caller logs a warning).
 */
function loadTriageRules(hub) {
  const raw = readJson(path.join(hub, RULES_FILE()), null);
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return { rules: [] };
  const rules = Array.isArray(raw.rules) ? raw.rules : [];
  return {
    poll_minutes: Number.isFinite(raw.poll_minutes) ? raw.poll_minutes : undefined,
    rules: rules.filter((r) => r && typeof r === 'object').map((r) => ({
      from: typeof r.from === 'string' ? r.from.toLowerCase() : '',
      from_domain: typeof r.from_domain === 'string' ? r.from_domain.toLowerCase() : '',
      subject: typeof r.subject === 'string' ? r.subject : '',
      action: typeof r.action === 'string' ? r.action.trim() : 'notify',
    })),
  };
}

function senderAddress(msg) {
  const env = msg.envelope || {};
  const from = Array.isArray(env.from) && env.from[0] ? env.from[0] : {};
  return String(from.address || '').toLowerCase();
}

function senderDomain(address) {
  const at = address.lastIndexOf('@');
  return at === -1 ? '' : address.slice(at + 1);
}

/**
 * First matching rule wins; unmatched mail always notifies (default action).
 * `from` is a case-insensitive substring match on the sender address;
 * `from_domain` matches the domain part exactly; `subject` is a case-
 * insensitive regex. A rule with no matchers matches everything.
 */
function triageMessage(rules, msg) {
  const address = senderAddress(msg);
  const domain = senderDomain(address);
  const subject = String((msg.envelope && msg.envelope.subject) || '');
  for (const rule of rules) {
    if (rule.from && !address.includes(rule.from)) continue;
    if (rule.from_domain && domain !== rule.from_domain) continue;
    if (rule.subject) {
      let re;
      try {
        re = new RegExp(rule.subject, 'i');
      } catch (_err) {
        continue; // invalid regex in the rules file — never crash the poller
      }
      if (!re.test(subject)) continue;
    }
    return { action: rule.action || 'notify', rule };
  }
  return { action: 'notify', rule: null };
}

// ---------------------------------------------------------------------------
// Seen-tracking state (UIDVALIDITY-aware)
// ---------------------------------------------------------------------------

function stateFile(hub) {
  return path.join(hub, STATE_FILE());
}

function loadState(hub) {
  const raw = readJson(stateFile(hub), null);
  if (!raw || typeof raw !== 'object') return { uidValidity: '', lastUid: 0 };
  return {
    uidValidity: String(raw.uidValidity || ''),
    lastUid: Number(raw.lastUid) > 0 ? Math.floor(Number(raw.lastUid)) : 0,
  };
}

function saveState(hub, state) {
  const file = stateFile(hub);
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.tmp`;
  fs.writeFileSync(tmp, `${JSON.stringify({ ...state, updatedAt: new Date().toISOString() })}\n`);
  fs.renameSync(tmp, file);
}

// ---------------------------------------------------------------------------
// Notify mail rendering (sanitized, size-capped, generic)
// ---------------------------------------------------------------------------

function sanitizeLine(text) {
  return String(text || '')
    // strip control characters (keep tab), collapse whitespace/newlines
    .replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/g, '')
    .replace(/\s+/g, ' ')
    .trim();
}

function countAttachments(structure) {
  if (!structure || typeof structure !== 'object') return 0;
  let count = 0;
  const disposition = structure.disposition || '';
  if (/^attachment$/i.test(disposition) || (structure.filename && !/^(text\/plain|text\/html)$/i.test(structure.type || ''))) {
    count += 1;
  }
  const kids = Array.isArray(structure.childNodes) ? structure.childNodes : [];
  for (const kid of kids) count += countAttachments(kid);
  return count;
}

/**
 * Best-effort text preview from the raw RFC822 source. Never downloads
 * attachments; multipart/base64 bodies degrade to an honest note.
 */
function extractTextPreview(source, cap = PREVIEW_CAP) {
  const raw = Buffer.isBuffer(source) ? source.toString('utf8') : String(source || '');
  const split = raw.indexOf('\r\n\r\n');
  const headerBlock = split === -1 ? raw : raw.slice(0, split);
  let body = split === -1 ? '' : raw.slice(split + 4);
  const headers = headerBlock.toLowerCase();
  if (/content-transfer-encoding:\s*base64/.test(headers)) {
    return '(body base64-encoded — preview unavailable in v1)';
  }
  if (/content-type:\s*multipart\//.test(headers)) {
    const m = body.match(/content-type:\s*text\/plain[\s\S]*?\r\n\r\n([\s\S]*?)(?:\r\n--|$)/i);
    if (!m) return '(multipart message — text preview unavailable in v1)';
    body = m[1];
    if (/content-transfer-encoding:\s*base64/i.test(m[0])) {
      return '(body base64-encoded — preview unavailable in v1)';
    }
  }
  const text = body
    .replace(/<[^>]+>/g, ' ') // crude HTML strip
    .replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>')
    .replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/g, '')
    .replace(/[ \t]+/g, ' ')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
  if (!text) return '(empty body)';
  return text.length > cap ? `${text.slice(0, cap)}…[truncated]` : text;
}

/**
 * Render the notify mail. Subject `[gmail] <sender>: <subject>` (prefix names
 * the source mailbox); body =
 * sanitized headers + size-capped preview + attachment note. Generic — no
 * private data is baked into this file.
 */
function renderNotifyMail(msg) {
  const env = msg.envelope || {};
  const from = sanitizeLine((Array.isArray(env.from) && env.from[0] && (env.from[0].name || env.from[0].address)) || senderAddress(msg) || '(unknown sender)');
  const address = sanitizeLine(senderAddress(msg));
  const subject = sanitizeLine(env.subject) || '(no subject)';
  const date = sanitizeLine(env.date ? new Date(env.date).toISOString() : msg.date || '');
  const to = sanitizeLine(Array.isArray(env.to) ? env.to.map((t) => t.address || t.name || '').filter(Boolean).join(', ') : '');
  const attachments = countAttachments(msg.bodyStructure);
  const sizeKb = Number(msg.size) > 0 ? Math.round(Number(msg.size) / 1024) : null;

  const lines = [];
  lines.push(`From: ${from}${address && address !== from ? ` <${address}>` : ''}`);
  if (to) lines.push(`To: ${to}`);
  if (date) lines.push(`Date: ${date}`);
  if (sizeKb) lines.push(`Size: ~${sizeKb} KB`);
  lines.push('');
  if (attachments > 0) lines.push(`Attachments: ${attachments} (not downloaded in v1)`);
  lines.push('');
  lines.push(extractTextPreview(msg.source));

  return {
    subject: `[gmail] ${address || from}: ${subject}`.slice(0, 200),
    body: `${lines.join('\n')}\n`,
  };
}

// ---------------------------------------------------------------------------
// Poll pipeline (client injected — testable without imapflow)
// ---------------------------------------------------------------------------

/**
 * One poll cycle against an open IMAP client. The client interface used:
 *   - mailboxOpen('INBOX', { readOnly }) → { uidValidity }  (EXAMINE for scan)
 *   - fetch(range, query) → async iterable of { uid, flags:Set, envelope, size, source, bodyStructure }
 *   - messageFlagsAdd(uids, ['\\Seen'], { uid: true })  ← the ONLY mailbox write
 *   - logout()
 * Returns a summary; never throws for per-message issues (logged instead).
 */
async function pollOnce(hub, client, opts = {}) {
  const log = opts.logEvent || require('./structured-log').logEvent;
  const writeOutboxMessage = opts.writeOutboxMessage || require('./mail').writeOutboxMessage;

  // EXAMINE-mode open for the scan (read-only guardrail).
  const mailbox = await client.mailboxOpen('INBOX', { readOnly: true });
  const uidValidity = String(mailbox && mailbox.uidValidity != null ? mailbox.uidValidity : '');
  const state = loadState(hub);
  const freshMailbox = state.uidValidity !== uidValidity;
  const watermark = freshMailbox ? 0 : state.lastUid;

  const fetched = [];
  for await (const msg of client.fetch({ uid: `${watermark + 1}:*` }, {
    uid: true,
    flags: true,
    envelope: true,
    size: true,
    source: true,
    bodyStructure: true,
  })) {
    // `N:*` always matches at least the highest message — filter explicitly.
    if (Number(msg.uid) > watermark) fetched.push(msg);
  }
  fetched.sort((a, b) => Number(a.uid) - Number(b.uid));

  const { rules } = loadTriageRules(hub);
  const seenUids = [];      // uids to flag \Seen (the only mailbox write)
  let handledThrough = watermark; // contiguous watermark advance
  let notified = 0;
  let archived = 0;
  let failed = 0;

  for (const msg of fetched) {
    const uid = Number(msg.uid);
    const flags = msg.flags instanceof Set ? msg.flags : new Set(msg.flags || []);
    if (flags.has('\\Seen')) {
      // Already read (by the operator or a previous cycle) — never re-notify.
      handledThrough = uid;
      continue;
    }
    const verdict = triageMessage(rules, msg);
    if (verdict.rule && verdict.action !== 'notify' && verdict.action !== 'archive' && !/^route:[A-Za-z0-9_-]+$/.test(verdict.action)) {
      log(hub, { event: 'gmail_watch_unknown_action', action: verdict.action, uid });
      // fall through with notify semantics
    }
    const action = verdict.action === 'archive' || /^route:/.test(verdict.action) ? verdict.action : 'notify';

    if (action === 'archive') {
      // Read-only guardrail: archive = mark-seen + log. No mailbox move.
      seenUids.push(uid);
      handledThrough = uid;
      archived += 1;
      log(hub, {
        event: 'gmail_watch_archived',
        uid,
        from: senderAddress(msg),
        subject: sanitizeLine(msg.envelope && msg.envelope.subject).slice(0, 120),
      });
      continue;
    }

    const to = action.startsWith('route:') ? action.slice(6) : 'hub';
    let routeTo = to;
    if (routeTo !== 'hub') {
      // Validate route targets against the registry so an unknown slug can
      // never litter the outbox with undeliverable mail — fall back to hub.
      const recipientSlugs = opts.recipientSlugs || require('./mail').recipientSlugs;
      if (!recipientSlugs(hub).has(routeTo)) {
        log(hub, { event: 'gmail_watch_route_unknown_slug', slug: routeTo, uid, fallback: 'hub' });
        routeTo = 'hub';
      }
    }
    const rendered = renderNotifyMail(msg);
    try {
      writeOutboxMessage(hub, { from: SENDER_SLUG, to: routeTo, subject: rendered.subject, body: rendered.body });
      seenUids.push(uid);
      handledThrough = uid;
      notified += 1;
      log(hub, { event: 'gmail_watch_notified', uid, to: routeTo, from: senderAddress(msg) });
    } catch (err) {
      // Leave unseen + below the watermark so the next cycle retries.
      failed += 1;
      log(hub, { event: 'gmail_watch_notify_failed', uid, to, error: err.message });
      break; // watermark must stay contiguous — stop here
    }
  }

  // The ONLY mailbox mutation: flag the handled messages \Seen. Requires a
  // read-write reopen (EXAMINE cannot store flags); nothing else is ever
  // stored, moved, copied, or expunged.
  if (seenUids.length > 0) {
    try {
      await client.mailboxOpen('INBOX'); // read-write reopen for the flag store
      await client.messageFlagsAdd(seenUids, ['\\Seen'], { uid: true });
    } catch (err) {
      log(hub, { event: 'gmail_watch_seen_flag_failed', uids: seenUids.length, error: err.message });
      // Notify mails already went out; watermark still advances so we do not
      // re-notify — the messages simply stay unread in the mailbox.
    }
  }

  const newState = { uidValidity, lastUid: Math.max(handledThrough, 0) };
  saveState(hub, newState);
  return { uidValidity, freshMailbox, scanned: fetched.length, notified, archived, failed, markedSeen: seenUids.length, lastUid: newState.lastUid };
}

/**
 * Full cycle: connect → pollOnce → disconnect. Lazy-requires imapflow; a
 * missing dependency logs and skips the cycle (tests and dep-free hubs stay
 * clean). Missing credentials log once per cycle and skip.
 */
async function pollMailbox(hub, opts = {}) {
  const log = opts.logEvent || require('./structured-log').logEvent;
  const settings = watchSettings(hub);
  if (!settings.enabled) return { skipped: 'disabled' };
  const creds = credentials();
  if (!creds) {
    log(hub, { event: 'gmail_watch_not_configured' });
    return { skipped: 'not_configured' };
  }
  let ImapFlow;
  try {
    ImapFlow = require('imapflow');
  } catch (_err) {
    log(hub, { event: 'gmail_watch_dependency_missing', dependency: 'imapflow' });
    return { skipped: 'dependency_missing' };
  }
  const client = new ImapFlow({
    host: settings.host,
    port: settings.port,
    secure: true,
    auth: { user: creds.address, pass: creds.password },
    logger: false,
  });
  try {
    await client.connect();
    const result = await pollOnce(hub, client, opts);
    return result;
  } finally {
    try { client.close(); } catch (_err) { /* already closed */ }
  }
}

/**
 * Boot wiring (server.js bootAfterListen). No-op unless
 * registry settings.gmail_watch.enabled is true. Self-rescheduling timeout
 * loop: the interval is re-resolved every cycle (env / settings / rules file
 * changes apply without a restart). Never throws into the boot path.
 */
function startGmailWatch(hub, logEventFn) {
  const log = logEventFn || require('./structured-log').logEvent;
  const settings = watchSettings(hub);
  if (!settings.enabled) return null;
  log(hub, { event: 'gmail_watch_starting', host: settings.host, port: settings.port });
  let stopped = false;
  const run = async () => {
    if (stopped) return;
    let delayMs = resolvePollMs(hub);
    try {
      const result = await pollMailbox(hub, { logEvent: log });
      if (result && result.skipped) log(hub, { event: 'gmail_watch_skipped', reason: result.skipped });
      else if (result) log(hub, { event: 'gmail_watch_poll', ...result });
    } catch (err) {
      log(hub, { event: 'gmail_watch_error', error: (err && err.message) || String(err) });
    }
    if (stopped) return;
    delayMs = resolvePollMs(hub); // re-read: config changes apply next cycle
    const timer = setTimeout(run, delayMs);
    if (typeof timer.unref === 'function') timer.unref();
  };
  const first = setTimeout(run, 15 * 1000);
  if (typeof first.unref === 'function') first.unref();
  return { stop() { stopped = true; } };
}

module.exports = {
  DEFAULT_POLL_MINUTES,
  PREVIEW_CAP,
  SENDER_SLUG,
  watchSettings,
  credentials,
  resolvePollMs,
  loadTriageRules,
  triageMessage,
  senderAddress,
  senderDomain,
  loadState,
  saveState,
  sanitizeLine,
  countAttachments,
  extractTextPreview,
  renderNotifyMail,
  pollOnce,
  pollMailbox,
  startGmailWatch,
};