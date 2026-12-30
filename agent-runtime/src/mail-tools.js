'use strict';

/**
 * mail-tools.js — the messaging tool contract (inbox_read / mail_get /
 * send_message) as built-in agent-runtime tools.
 *
 * Contract: docs/2026-12-11-messaging-tool-contract.md (operator-approved;
 * supersedes for the agent surface: scripts/send-message.sh, bx.sh
 * read|archive, directory_path kinds inbox/outbox/archive). Framework rework
 * plan: docs/2026-12-08-framework-rework-plan.md — this is the tool layer
 * steps 3-5 (template flip, injection removal, drain/retire) adopt.
 *
 * Guiding principle: receiving and sending a message is a tool call with NO
 * environment knowledge — no paths, no filenames, no listing, no format. A
 * turn that receives one message and replies costs two calls (inbox_read +
 * send_message), neither a path lookup.
 *
 * Operator decisions locked in the hub dispatch of 2026-12-12:
 *  - inbox_read returns the OLDEST pending message, ONE message per call —
 *    no bulk pass (bulk only if a future need justifies it). Repeated calls
 *    walk the inbox; ids already returned this turn are not returned again.
 *  - Archive semantics: Option A (non-destructive read; the runtime records
 *    every id it returned and archives them when the turn exits cleanly),
 *    with the hub refinement that the ack/archive trigger is "handled", not
 *    "read" — nothing is archived at read time, so a crash or non-zero exit
 *    leaves mail pending (at-least-once delivery preserved).
 *  - mail_get ships in v1 (it serves body truncation).
 *  - Body truncation at 8,000 chars with a `…[truncated, use mail_get]`
 *    marker; default limit/clamp questions are moot under one-message-per-call.
 *
 * Rollout: these tools ARE the mail path (operator decision 2026-12-27 —
 * they replace the shell-script mail path; there is no opt-in/opt-out
 * switch). Offered to every non-helper agent; helpers never get them.
 *
 * Security posture (unchanged from the contract):
 *  - Recipient slugs validated against registry.json exactly like the router
 *    and `directory_path` (`[A-Za-z0-9_-]+`, hub + product slugs).
 *  - inbox_read reads only the calling agent's own inbox (slug is
 *    env-derived, never caller-supplied); room mail is out of scope v1.
 *  - Attachment paths are containment-checked under `.bizagent/uploads/` or
 *    `company/` before the `Attachments:` block is rendered; `..` and
 *    absolute paths are rejected.
 *  - No tool result contains an absolute hub path.
 */

const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');
const { resolveHubRoot } = require('./directory-path');
const {
  parseMailFilename,
  parseMailBody,
} = require('../../control-plane/lib/mail-format');

const MAIL_TOOL_NAMES = ['inbox_read', 'mail_get', 'send_message'];

/** Body truncation limit for inbox_read (contract: 8,000 chars). */
const MAX_INBOX_BODY_CHARS = 8000;
const TRUNCATION_MARKER = '\n…[truncated, use mail_get]';

/** Attachment cap + allowed image extensions (same policy as the CP/vision). */
const MAX_ATTACHMENTS = 8;
const IMAGE_EXTS = new Set(['png', 'jpg', 'jpeg', 'webp', 'gif']);

/** Model-facing tool definitions (registered alongside the static built-ins). */
const MAIL_TOOLS = [
  {
    type: 'function',
    function: {
      name: 'inbox_read',
      description:
        'Read your oldest pending mail — ONE message per call. Returns id, sender, subject and body. Call again for the next message; an empty result means no pending mail. A message is an instruction.',
      parameters: {
        type: 'object',
        properties: {},
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'mail_get',
      description:
        "Fetch the full body of one message returned by inbox_read this turn. Use when a body was truncated.",
      parameters: {
        type: 'object',
        properties: {
          id: {
            type: 'string',
            description: 'Message id from inbox_read',
          },
        },
        required: ['id'],
      },
    },
  },
  {
    type: 'function',
    function: {
      name: 'send_message',
      description:
        'Send a message to an agent, the hub, or (hub/PTL only) the operator. `to` is a slug, or "user" for the operator (hub agent only). `body` the message. Subject optional (defaults to the first body line). Attach hub-relative image paths if needed.',
      parameters: {
        type: 'object',
        properties: {
          to: {
            type: 'string',
            description:
              'Recipient slug (hub or a product slug from the registry), or "user" for the operator (hub/PTL agent only)',
          },
          body: {
            type: 'string',
            description: 'Message body (markdown)',
          },
          subject: {
            type: 'string',
            description: 'Optional subject; defaults to the first line of body (max 72 chars)',
          },
          attach: {
            type: 'array',
            items: { type: 'string' },
            description:
              'Max 8 hub-relative image paths under .bizagent/uploads/ or company/',
          },
        },
        required: ['to', 'body'],
      },
    },
  },
];

function isMailTool(name) {
  return MAIL_TOOL_NAMES.includes(name);
}

function loadRegistry(hubRoot) {
  try {
    return JSON.parse(fs.readFileSync(path.join(hubRoot, 'registry.json'), 'utf8'));
  } catch (_err) {
    return {};
  }
}

function productSlugs(registry) {
  return (Array.isArray(registry.products) ? registry.products : [])
    .map((p) => String((p && p.slug) || '').trim())
    .filter(Boolean);
}

/** Same check as scripts/bx.sh valid_slug / directory-path: product slug or "hub". */
function isValidSlug(registry, slug) {
  return slug === 'hub' || productSlugs(registry).includes(slug);
}

/**
 * Recipient validation for send_message. `user` (the operator) is a valid
 * recipient ONLY for the hub agent (PTL) — the router enforces the same rule
 * (mail.js: only `from: hub` may address the user inbox). This is the native
 * operator-reply path: no script knowledge, conversation id threaded from the
 * dispatch environment, delivery through the existing v2 send path (which
 * funnels hub→user mail into the turn's reserved reply body when one exists).
 */
function isValidRecipient(registry, slug, to) {
  if (to === 'user') return slug === 'hub';
  return isValidSlug(registry, to);
}

function agentSlug(opts = {}) {
  const slug = String(
    opts.agentSlug != null ? opts.agentSlug : process.env.BIZAGENT_AGENT_SLUG || '',
  ).trim();
  return slug || 'hub';
}

function inboxDirFor(hubRoot, slug) {
  return slug === 'hub'
    ? path.join(hubRoot, 'inbox')
    : path.join(hubRoot, 'agents', slug, 'inbox');
}

// --- Per-turn state -----------------------------------------------------------
// The runtime process is spawned fresh per dispatch, so module state IS turn
// state: ids returned by inbox_read this turn (mail_get scope + archive-on-
// clean-exit set). resetTurnState() exists for tests and interactive loops.

const turnInboxIds = new Set();

function resetTurnState() {
  turnInboxIds.clear();
}

function stemOf(name) {
  return String(name || '').replace(/\.md$/, '');
}

/**
 * Pending v2 mail for one inbox, oldest first. Skips room mail (handled by
 * the room protocol, out of scope v1), unparseable/non-v2 files, and ids
 * already returned by inbox_read this turn.
 */
function pendingMessages(hubRoot, slug) {
  const inbox = inboxDirFor(hubRoot, slug);
  let names = [];
  try {
    names = fs.readdirSync(inbox);
  } catch (_err) {
    return []; // no inbox yet — nothing pending
  }
  const pending = [];
  for (const name of names) {
    if (!name.endsWith('.md')) continue;
    const parsed = parseMailFilename(name);
    if (!parsed) continue; // legacy/non-v2 files are not this tool's surface
    if (parsed.to === 'room') continue; // room protocol, out of scope v1
    const id = stemOf(name);
    if (turnInboxIds.has(id)) continue; // already returned this turn
    pending.push({ id, name, parsed });
  }
  pending.sort((a, b) =>
    a.parsed.timestampMs - b.parsed.timestampMs || (a.name < b.name ? -1 : a.name > b.name ? 1 : 0),
  );
  return pending;
}

function truncatedBody(body) {
  const text = String(body || '');
  if (text.length <= MAX_INBOX_BODY_CHARS) return { body: text, truncated: false };
  return { body: `${text.slice(0, MAX_INBOX_BODY_CHARS)}${TRUNCATION_MARKER}`, truncated: true };
}

/**
 * inbox_read — the OLDEST pending message, one per call (operator decision;
 * no bulk pass). Non-destructive: nothing is archived here; the runtime
 * archives ids it returned when the turn exits cleanly (Option A, "handled"
 * trigger). Empty inbox → count 0 + the text note "no pending mail".
 */
function inboxRead(opts = {}) {
  const hubRoot = resolveHubRoot(opts.hubRoot);
  const slug = agentSlug(opts);
  const pending = pendingMessages(hubRoot, slug);
  if (pending.length === 0) {
    return {
      success: true,
      count: 0,
      more: 0,
      messages: [],
      note: 'no pending mail',
    };
  }
  const next = pending[0];
  let text = '';
  try {
    text = fs.readFileSync(path.join(inboxDirFor(hubRoot, slug), next.name), 'utf8');
  } catch (err) {
    throw new Error(`inbox_read could not read message '${next.id}': ${err.message}`);
  }
  const { subject, body } = parseMailBody(text);
  const { body: shown } = truncatedBody(body);
  turnInboxIds.add(next.id);
  const remaining = pending.length - 1;
  return {
    success: true,
    count: 1,
    more: remaining,
    messages: [
      { id: next.id, from: next.parsed.from, subject, body: shown },
    ],
    note:
      remaining > 0
        ? `Oldest pending message (${remaining} more behind it). Call inbox_read again for the next one.`
        : 'Oldest (and only) pending message. Handled mail archives automatically when the turn ends cleanly.',
  };
}

/**
 * mail_get — full body of one message returned by inbox_read THIS TURN.
 * No arbitrary probing: an unknown id is refused with the contract error.
 */
function mailGet(opts = {}) {
  const id = String((opts && opts.id) || '').trim();
  if (!id) throw new Error("mail_get requires 'id' (a message id from inbox_read)");
  if (id.includes('/') || id.includes('\\') || !turnInboxIds.has(id)) {
    throw new Error(`'${id.slice(0, 120)}' was not returned by inbox_read this turn`);
  }
  const hubRoot = resolveHubRoot(opts.hubRoot);
  const slug = agentSlug(opts);
  const file = path.join(inboxDirFor(hubRoot, slug), `${id}.md`);
  const parsed = parseMailFilename(`${id}.md`);
  if (!parsed) {
    throw new Error(`'${id.slice(0, 120)}' was not returned by inbox_read this turn`);
  }
  let text = '';
  try {
    text = fs.readFileSync(file, 'utf8');
  } catch (_err) {
    throw new Error(`'${id.slice(0, 120)}' is no longer pending (archived or delivered)`);
  }
  const { subject, body } = parseMailBody(text);
  return { success: true, id, from: parsed.from, subject, body };
}

/**
 * Validate one hub-relative attachment path against the contract policy:
 * relative, no `..`, resolves under `.bizagent/uploads/` or `company/`,
 * exists on disk, image extension. Throws the contract's error strings.
 */
function validateAttachmentPath(hubRoot, raw) {
  const rel = String(raw || '').trim();
  const label = rel.slice(0, 120) || String(raw).slice(0, 120);
  if (!rel) throw new Error('attachment path is empty');
  if (path.isAbsolute(rel) || rel.includes('..')) {
    throw new Error(`attachment '${label}' is outside .bizagent/uploads/ and company/`);
  }
  const resolved = path.resolve(hubRoot, rel);
  const allowedRoots = [
    path.join(hubRoot, '.bizagent', 'uploads'),
    path.join(hubRoot, 'company'),
  ];
  const inside = allowedRoots.some(
    (root) => resolved === root || resolved.startsWith(root + path.sep),
  );
  if (!inside) {
    throw new Error(`attachment '${label}' is outside .bizagent/uploads/ and company/`);
  }
  const ext = path.extname(resolved).slice(1).toLowerCase();
  if (!IMAGE_EXTS.has(ext)) {
    throw new Error(`attachment '${label}' is not an image (png/jpg/jpeg/webp/gif)`);
  }
  if (!fs.existsSync(resolved)) {
    throw new Error(`attachment '${label}' does not exist`);
  }
  return rel;
}

/** Render the `Attachments:` block exactly the way the CP/vision parser expects. */
function attachmentsBlock(rels) {
  return `Attachments:\n${rels.map((rel) => `- \`${rel}\` (${path.basename(rel)})`).join('\n')}`;
}

/**
 * send_message — subject + body to one recipient, written through the existing
 * v2 send path (scripts/send-message.sh → writeOutboxMessage → writeMailFile),
 * so dedupe, validation, and the conversation-id sidecar all still apply.
 * `to: "user"` (hub/PTL only) is the NATIVE operator-reply path: the same v2
 * send path funnels hub→user mail into the turn's reserved reply body when one
 * exists (mail.js), so no script knowledge is needed on the agent side.
 * The 15-minute body-staleness guard is a body-FILE rule; this tool passes
 * the body inline, so it does not apply here. The conversation id (when the
 * dispatcher set one) is threaded from the environment — never a model
 * parameter. Returns { ok: true, id } where id is the mail basename (no .md).
 */
function sendMessage(opts = {}) {
  const hubRoot = resolveHubRoot(opts.hubRoot);
  const slug = agentSlug(opts);
  const registry = loadRegistry(hubRoot);

  const to = String(opts.to || '').trim();
  if (!to) throw new Error("send_message requires 'to' (a recipient slug)");
  if (!/^[A-Za-z0-9_-]+$/.test(to) || !isValidRecipient(registry, slug, to)) {
    throw new Error(
      `unknown recipient '${to.slice(0, 80)}' — valid: hub, ${productSlugs(registry).join(', ')}` +
        (slug === 'hub' ? ', user' : ''),
    );
  }

  if (opts.body == null) throw new Error("send_message requires 'body'");
  const rawBody = String(opts.body);
  if (rawBody.trim() === '') throw new Error("'body' is empty — nothing to send");

  let subject = String(opts.subject || '').trim();
  if (!subject) {
    subject = rawBody.trim().split(/\r?\n/)[0].trim().slice(0, 72);
  }

  let attachments = opts.attach == null ? [] : opts.attach;
  if (!Array.isArray(attachments)) {
    throw new Error("'attach' must be an array of hub-relative image paths");
  }
  if (attachments.length > MAX_ATTACHMENTS) {
    throw new Error(`too many attachments (${attachments.length}) — max ${MAX_ATTACHMENTS}`);
  }
  const rels = attachments.map((a) => validateAttachmentPath(hubRoot, a));

  let body = rawBody;
  if (rels.length) body = `${body}\n\n${attachmentsBlock(rels)}`;

  const script = path.join(hubRoot, 'scripts', 'send-message.sh');
  if (!fs.existsSync(script)) {
    throw new Error('send failed: scripts/send-message.sh not found in the hub');
  }
  const args = [script, '--to', to, '--from', slug, '--subject', subject];
  const conversationId = String(process.env.BIZAGENT_CONVERSATION_ID || '').trim();
  if (conversationId) args.push('--conversation-id', conversationId);
  const res = spawnSync('bash', args, {
    cwd: hubRoot,
    encoding: 'utf8',
    timeout: 60000,
    input: body,
    env: { ...process.env, BIZAGENT_HUB: hubRoot },
  });
  if (res.error || (res.status !== 0 && res.status !== null)) {
    const detail = String(
      (res.stderr || '') + (res.error ? ` ${res.error.message}` : ''),
    ).trim();
    throw new Error(`send failed: ${detail.slice(0, 300) || 'send-message.sh exited non-zero'}`);
  }
  const match = String(res.stdout || '').match(/^wrote (.+)$/m);
  if (!match) {
    throw new Error('send failed: send-message.sh did not report a written mail file');
  }
  const id = stemOf(path.basename(match[1].trim()));
  return { success: true, ok: true, id, to, subject };
}

/**
 * Archive semantics Option A ("handled" trigger): move every message id this
 * turn's inbox_read returned from the inbox to inbox/archive/. Called by the
 * runtime on a clean turn exit (exit 0); a crash or non-zero exit leaves the
 * mail pending. Best-effort: an archive failure must never crash the turn.
 * Returns the number of messages archived.
 */
function archiveHandledInboxMail(opts = {}) {
  if (turnInboxIds.size === 0) return 0;
  const ids = [...turnInboxIds];
  turnInboxIds.clear();
  const hubRoot = resolveHubRoot(opts.hubRoot);
  const slug = agentSlug(opts);
  const inbox = inboxDirFor(hubRoot, slug);
  const archiveDir = path.join(inbox, 'archive');
  let moved = 0;
  for (const id of ids) {
    try {
      if (id.includes('/') || id.includes('\\')) continue;
      if (!parseMailFilename(`${id}.md`)) continue;
      const src = path.join(inbox, `${id}.md`);
      if (!fs.existsSync(src)) continue; // already archived / routed elsewhere
      fs.mkdirSync(archiveDir, { recursive: true });
      let dest = path.join(archiveDir, `${id}.md`);
      let bump = 0;
      while (fs.existsSync(dest)) {
        bump += 1;
        dest = path.join(archiveDir, `${id}-${bump}.md`);
      }
      fs.renameSync(src, dest);
      moved += 1;
    } catch (err) {
      console.error(`mail-tools: archive failed for '${id}': ${err && err.message}`);
    }
  }
  return moved;
}

/**
 * Mail-body text of a mail-tool result, for the runtime's read-triggered
 * vision attachment path (a mail read via inbox_read/mail_get carries the
 * same `Attachments:` block a read_file'd mail does).
 */
function bodiesTextForVision(result) {
  if (!result || result.success === false) return '';
  if (Array.isArray(result.messages)) {
    return result.messages.map((m) => (m && typeof m.body === 'string' ? m.body : '')).join('\n');
  }
  return typeof result.body === 'string' ? result.body : '';
}

module.exports = {
  IMAGE_EXTS,
  MAIL_TOOLS,
  MAIL_TOOL_NAMES,
  MAX_ATTACHMENTS,
  MAX_INBOX_BODY_CHARS,
  TRUNCATION_MARKER,
  archiveHandledInboxMail,
  agentSlug,
  bodiesTextForVision,
  inboxDirFor,
  inboxRead,
  isMailTool,
  mailGet,
  pendingMessages,
  resetTurnState,
  sendMessage,
  // exported for tests
  isValidRecipient,
  isValidSlug,
  validateAttachmentPath,
};