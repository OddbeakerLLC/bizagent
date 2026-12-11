/**
 * mail-format.js — filename-is-the-envelope mail format ("v2").
 *
 * Operator decisions (2026-12-08, docs/2026-12-08-framework-rework-plan.md;
 * timestamp format revised 2026-12-11, operator decision):
 *  - Filename: `<utc-stamp>--<from>--<to>.md` where `<utc-stamp>` is a
 *    human-readable UTC timestamp, `YYYY-MM-DDTHHMMSSZ` (e.g.
 *    `2026-12-11T214653Z`). Fixed width, so lexicographic filename sort is
 *    chronological; the `Z` makes UTC unambiguous; no `--` inside the stamp so
 *    the field separator stays parseable. (Originally plain Unix epoch-ms;
 *    switched so filenames read at a glance without a conversion step.)
 *    Legacy epoch-ms v2 filenames still parse (see parseMailFilename) and are
 *    renamed to the stamp format at CP boot (migrateEpochMailFilenames).
 *    EMISSION of stamps is flag-gated (`settings.mail_filename_stamp`) so the
 *    format switch rides the operator's CP-restart window: while the flag is
 *    off, writers emit epoch-ms names the running pre-restart CP still parses.
 *  - Body: subject line, blank line, message body. Nothing else.
 *  - One hub-wide outbox for the entire hub; the filename carries from/to and
 *    the send path just writes there (routing still happens in the router).
 *  - No `kind: defer-wake` mail — deferred mail lives in `.bizagent/deferred/`
 *    with the future send timestamp in the filename; the CP poller moves due
 *    files into the right inbox.
 *  - Form requests are not messages — they live in `.bizagent/form-requests/`
 *    (see forms.js), never in the mail path.
 *  - Cutover assumes empty mailboxes: no legacy-format parsing window.
 *
 * Room mail (multi-agent chat rooms) keeps its metadata in the filename:
 * `<utc-stamp>--<from>--room--<roomId>--<roomKind>.md` — `to` is the literal
 * `room`, followed by the room's conversation id and the room kind.
 *
 * Conversation threading: the v2 body/filename has no conversation_id home.
 * Route-time resolution (resolveConversationForMail) and explicit ids known to
 * writers are recorded in a small sidecar map (`.bizagent/mail-cids.json`,
 * keyed by mail basename) that the CP consumers read. Agents never see it.
 */

const fs = require('fs');
const path = require('path');
const { appDir, ensureDir, loadRegistry } = require('./config');
const { logEvent } = require('./log');

const SEP = '--';
const ROOM_TO = 'room';
const VALID_SLUG = /^[A-Za-z0-9_-]+$/;

/** Human-readable UTC filename stamp: `YYYY-MM-DDTHHMMSSZ` (fixed width). */
const STAMP_RE = /^(\d{4})-(\d{2})-(\d{2})T(\d{2})(\d{2})(\d{2})Z$/;

/**
 * Format an epoch-ms value as the UTC filename stamp (truncated to whole
 * seconds — the stamp is deliberately second-precision so it stays readable;
 * collision bumps move whole seconds, see writeMailFile).
 */
function formatStamp(ms) {
  const t = Number.isFinite(ms) ? Math.floor(ms) : Date.now();
  const d = new Date(Math.floor(t / 1000) * 1000);
  const p = (n) => String(n).padStart(2, '0');
  return `${d.getUTCFullYear()}-${p(d.getUTCMonth() + 1)}-${p(d.getUTCDate())}` +
    `T${p(d.getUTCHours())}${p(d.getUTCMinutes())}${p(d.getUTCSeconds())}Z`;
}

/** Inverse of formatStamp. Strict: rejects out-of-calendar values. Returns ms. */
function parseStamp(str) {
  const m = STAMP_RE.exec(String(str || ''));
  if (!m) return null;
  const ms = Date.UTC(Number(m[1]), Number(m[2]) - 1, Number(m[3]), Number(m[4]), Number(m[5]), Number(m[6]));
  if (!Number.isFinite(ms)) return null;
  // Round-trip guard: rejects e.g. month 13 / Feb 30 that Date.UTC would roll over.
  return formatStamp(ms) === m[0] ? ms : null;
}

/** Registry settings flag that activates the v2 mail machinery. */
function mailV2Enabled(hub) {
  try {
    const registry = loadRegistry(hub);
    return Boolean(registry && registry.settings && registry.settings.mail_v2 === true);
  } catch (_err) {
    return false;
  }
}

/**
 * Registry settings flag that switches filename timestamps from epoch-ms to
 * the human-readable UTC stamp (2026-12-11 operator decision). Emission is
 * gated so the switch can ride the operator's CP-restart window: while the
 * flag is off every writer keeps emitting epoch-ms names, which the running
 * (pre-restart) control plane still parses. The parser accepts BOTH formats
 * unconditionally, so flipping the flag never orphans in-flight mail — the
 * boot migration renames leftover epoch names once stamps are active.
 */
function stampFilenamesEnabled(hub) {
  try {
    const registry = loadRegistry(hub);
    return Boolean(registry && registry.settings && registry.settings.mail_filename_stamp === true);
  } catch (_err) {
    return false;
  }
}

/**
 * Build a v2 mail filename. `to: room` room mail carries roomId + roomKind.
 * `opts.stamp` selects the UTC-stamp timestamp (default: epoch-ms — emission
 * format is flag-gated, see stampFilenamesEnabled).
 */
function buildMailFilename(opts = {}) {
  const ts = Number.isFinite(opts.timestampMs) ? Math.floor(opts.timestampMs) : Date.now();
  const tsField = opts.stamp ? formatStamp(ts) : String(Math.floor(ts));
  const parts = [tsField, opts.from, opts.to];
  if (opts.to === ROOM_TO) parts.push(opts.roomId || '', opts.roomKind || '');
  return `${parts.join(SEP)}.md`;
}

/**
 * Parse a v2 mail filename. Returns null for anything that is not exactly the
 * v2 envelope (legacy `YYYY-MM-DD-from-slug.md` files parse as null — under
 * v2 they are quarantined by the router, per the empty-mailbox cutover).
 * The timestamp field is the UTC stamp (`2026-12-11T214653Z`); the original
 * epoch-ms form (`1797025622028`) is still accepted so v2 mail written before
 * the 2026-12-11 stamp switch keeps routing — boot migrates those names.
 */
function parseMailFilename(name) {
  const base = String(name || '');
  if (!base.endsWith('.md')) return null;
  const stem = base.slice(0, -3);
  const sep1 = stem.indexOf(SEP);
  if (sep1 <= 0) return null;
  const tsRaw = stem.slice(0, sep1);
  let timestampMs = parseStamp(tsRaw);
  if (timestampMs === null && /^\d+$/.test(tsRaw)) timestampMs = Number(tsRaw); // legacy epoch-ms
  if (timestampMs === null) return null;
  const parts = stem.slice(sep1 + SEP.length).split(SEP);
  if (parts.length < 2) return null;
  const from = parts[0];
  let to = '';
  let roomId = '';
  let roomKind = '';
  if (parts[1] === ROOM_TO) {
    if (parts.length !== 4 || !parts[2] || !parts[3]) return null;
    to = ROOM_TO;
    roomId = parts[2];
    roomKind = parts[3];
  } else {
    if (parts.length !== 2) return null;
    to = parts[1];
  }
  if (!VALID_SLUG.test(from) || !VALID_SLUG.test(to)) return null;
  if ((roomId && !VALID_SLUG.test(roomId)) || (roomKind && !VALID_SLUG.test(roomKind))) return null;
  return { timestampMs, from, to, roomId, roomKind };
}

/** Subject line + blank line + body (trailing newline normalized). */
function buildMailBody(subject, body) {
  const subj = String(subject || '').replace(/\r?\n/g, ' ').trim();
  const text = String(body || '').replace(/^\uFEFF/, '').replace(/\s+$/, '');
  return `${subj}\n\n${text}\n`;
}

/** Inverse of buildMailBody: first line is the subject, then one blank line. */
function parseMailBody(text) {
  const raw = String(text || '').replace(/^\uFEFF/, '');
  const nl = raw.indexOf('\n');
  const subject = (nl === -1 ? raw : raw.slice(0, nl)).trim();
  let body = nl === -1 ? '' : raw.slice(nl + 1);
  body = body.replace(/^\r?\n/, '').replace(/\s+$/, '');
  return { subject, body };
}

/**
 * Write a v2 mail file. Uniqueness comes from bumping the timestamp by one
 * second on collision (no random suffix — the filename stays fully parseable).
 * `opts.stamp` selects the UTC-stamp filename format (flag-gated emission).
 */
function writeMailFile(dir, opts = {}) {
  ensureDir(dir);
  let ts = Number.isFinite(opts.timestampMs) ? Math.floor(opts.timestampMs) : Date.now();
  let file = path.join(dir, buildMailFilename({ ...opts, timestampMs: ts }));
  for (let attempt = 0; attempt < 100; attempt += 1) {
    try {
      fs.writeFileSync(file, buildMailBody(opts.subject, opts.body), { flag: 'wx' });
      return { file, basename: path.basename(file), timestampMs: ts };
    } catch (err) {
      if (!err || err.code !== 'EEXIST') throw err;
      ts += 1000;
      file = path.join(dir, buildMailFilename({ ...opts, timestampMs: ts }));
    }
  }
  throw new Error(`could not allocate unique v2 mail filename in ${dir}`);
}

/**
 * One-time rollout migration (2026-12-11 operator decision): rename legacy
 * epoch-ms v2 mail filenames (`<epoch-ms>--<from>--<to>.md`) to the
 * human-readable UTC stamp format, preserving each file's timestamp (the
 * scheduled send time of deferred mail survives). Only live pending surfaces
 * are migrated — archive/ and quarantine/ are historical record and stay as
 * written. Idempotent: stamp-named files never match the legacy pattern.
 * Returns the number of renames.
 */
function migrateEpochMailFilenames(dirs) {
  let renamed = 0;
  for (const dir of Array.isArray(dirs) ? dirs : [dirs]) {
    let names = [];
    try {
      names = fs.readdirSync(dir);
    } catch (_err) {
      continue; // directory does not exist yet — nothing to migrate
    }
    for (const name of names) {
      if (!name.endsWith('.md') || !/^\d+--/.test(name)) continue;
      const parsed = parseMailFilename(name);
      if (!parsed) continue;
      const file = path.join(dir, name);
      let ts = parsed.timestampMs;
      let dest = path.join(dir, buildMailFilename({ ...parsed, timestampMs: ts, stamp: true }));
      while (fs.existsSync(dest)) {
        ts += 1000;
        dest = path.join(dir, buildMailFilename({ ...parsed, timestampMs: ts, stamp: true }));
      }
      try {
        fs.renameSync(file, dest);
        renamed += 1;
      } catch (_err) { /* vanished mid-scan or transient — retried next boot */ }
    }
  }
  return renamed;
}

/** Read + parse a v2 mail file. Returns null when missing or not v2. */
function readMailFile(file) {
  const parsed = parseMailFilename(path.basename(String(file || '')));
  if (!parsed) return null;
  let text = '';
  try {
    text = fs.readFileSync(file, 'utf8');
  } catch (_err) {
    return null;
  }
  const { subject, body } = parseMailBody(text);
  return { ...parsed, subject, body, text, file };
}

/** Subject of a mail file in either format (v2: first body line). */
function mailSubjectFrom(text, name) {
  if (parseMailFilename(name)) return parseMailBody(text).subject;
  const match = String(text || '').match(/^subject:\s*(.+?)\s*$/m);
  return match ? match[1].trim() : '';
}

// --- Conversation-id sidecar -------------------------------------------------
// The v2 format has no frontmatter, so route-time / writer-known conversation
// ids are recorded here, keyed by mail basename. Consumers (user-inbox relay,
// hub turn prompt, completion notices) look the id up by basename. Capped FIFO.

const MAIL_CIDS_CAP = 500;

function mailCidsFile(hub) {
  return path.join(appDir(hub), 'mail-cids.json');
}

function recordMailConversationId(hub, basename, cid) {
  const key = String(basename || '');
  const id = String(cid || '').trim();
  if (!key || !id) return;
  const file = mailCidsFile(hub);
  let map = {};
  try {
    map = JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch (_err) {
    map = {};
  }
  map[key] = id;
  const keys = Object.keys(map);
  if (keys.length > MAIL_CIDS_CAP) {
    for (const stale of keys.slice(0, keys.length - MAIL_CIDS_CAP)) delete map[stale];
  }
  try {
    ensureDir(path.dirname(file));
    fs.writeFileSync(file, `${JSON.stringify(map, null, 2)}\n`);
  } catch (_err) { /* best-effort */ }
}

function lookupMailConversationId(hub, basename) {
  const key = String(basename || '');
  if (!key) return '';
  try {
    const map = JSON.parse(fs.readFileSync(mailCidsFile(hub), 'utf8'));
    return String(map[key] || '');
  } catch (_err) {
    return '';
  }
}

// --- Deferred mail -----------------------------------------------------------

/** Directory holding scheduled-but-not-yet-due mail (v2; no defer-wake kind). */
function deferredDir(hub) {
  return path.join(appDir(hub), 'deferred');
}

/**
 * CP poller: move every due deferred mail file into its recipient's inbox.
 * Filenames carry the future send timestamp; a file is due when that timestamp
 * is <= now. Recipient validation reuses the router's safeInboxFor. Returns
 * the number of files delivered.
 */
function deliverDueDeferredMail(hub, nowMs = Date.now()) {
  const dir = deferredDir(hub);
  const stamp = stampFilenamesEnabled(hub);
  let names = [];
  try {
    names = fs.readdirSync(dir).filter((n) => n.endsWith('.md')).sort();
  } catch (_err) {
    return 0;
  }
  if (!names.length) return 0;
  // Lazy require: mail.js requires this module at load time.
  const { safeInboxFor, quarantineOutboxFile } = require('./mail');
  let delivered = 0;
  for (const name of names) {
    const file = path.join(dir, name);
    const parsed = parseMailFilename(name);
    if (!parsed) {
      quarantineOutboxFile(hub, file, 'deferred:unparseable-filename');
      continue;
    }
    if (parsed.timestampMs > nowMs) continue;
    const dest = safeInboxFor(hub, parsed.to);
    if (!dest) {
      quarantineOutboxFile(hub, file, 'deferred:unknown-recipient');
      continue;
    }
    ensureDir(dest);
    // Rebuild the destination name in the ACTIVE format (a legacy epoch-ms
    // deferred name normalizes to the UTC stamp on delivery once stamps are
    // enabled); bump on collision.
    let ts = parsed.timestampMs;
    let destName = buildMailFilename({ ...parsed, timestampMs: ts, stamp });
    let destFile = path.join(dest, destName);
    while (fs.existsSync(destFile)) {
      ts += 1000;
      destName = buildMailFilename({ ...parsed, timestampMs: ts, stamp });
      destFile = path.join(dest, destName);
    }
    try {
      fs.renameSync(file, destFile);
    } catch (err) {
      if (err && err.code === 'ENOENT') continue; // vanished mid-scan
      try {
        fs.copyFileSync(file, destFile);
        fs.unlinkSync(file);
      } catch (copyErr) {
        logEvent(hub, { event: 'deferred_deliver_failed', file: name, error: copyErr.message });
        continue;
      }
    }
    if (destName !== name) {
      const cid = lookupMailConversationId(hub, name);
      if (cid) recordMailConversationId(hub, destName, cid);
    }
    delivered += 1;
    logEvent(hub, {
      event: 'deferred_delivered',
      file: name,
      to: parsed.to,
      delivered_as: destName,
    });
  }
  return delivered;
}

module.exports = {
  MAIL_CIDS_CAP,
  ROOM_TO,
  SEP,
  VALID_SLUG,
  buildMailBody,
  buildMailFilename,
  deferredDir,
  deliverDueDeferredMail,
  formatStamp,
  lookupMailConversationId,
  mailCidsFile,
  mailSubjectFrom,
  mailV2Enabled,
  migrateEpochMailFilenames,
  parseMailBody,
  parseMailFilename,
  parseStamp,
  readMailFile,
  recordMailConversationId,
  stampFilenamesEnabled,
  writeMailFile,
};
