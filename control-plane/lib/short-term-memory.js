'use strict';

/**
 * short-term-memory.js — two-tier memory, short-term tier (operator-approved
 * 2026-12-13). Machine-generated recency memory for the hub PTL:
 *
 *   Store:    `knowledge-stack/short-term/` — one small card per event under
 *             `cards/`, plus a recency-ordered `INDEX.md`. Cards are
 *             machine-generated and never hand-written.
 *   Indexer:  a control-plane background pass every 60 seconds driven by a
 *             persistent cursor (`.bizagent/short-term-cursor.json`) — no
 *             re-scanning of already-seen content, no model calls. Sources:
 *               1. every agent→hub summary mail (hub inbox + archive),
 *               2. every journal entry at write time (hub `journal/` and each
 *                  registry project's `.agent/journal/`),
 *               3. operator decisions captured in chat (session memory
 *                  appends under `.bizagent/sessions/`).
 *   Read path: hub PTL lookup order is session memory → short-term index
 *             (recency-first) → long-term knowledge stack → only then query
 *             an agent (wired into deriveHubRuntimePrompt in hub-memory.js).
 *   Nightly:  `promoteAndWipeShortTerm` promotes cards still inside the
 *             retention window into the long-term stack
 *             (`knowledge-stack/promotions/<YYYY-MM>.md`) and wipes the
 *             short-term store, so short-term stays small and fast while
 *             long-term stays curated. Wired into scripts/nightly.sh.
 *
 * Card shape (frontmatter + gist + source pointer):
 *
 *     ---
 *     kind: short-term-card
 *     timestamp: <ISO>
 *     source: mail | journal | session
 *     agent: <slug>
 *     ---
 *     <one-or-two-line gist>
 *
 *     Source: <hub-relative pointer to the source file>
 *
 * Session files are re-rendered wholesale by the CP on every turn (the
 * sliding recent-turns window shifts earlier bytes each time), so session
 * indexing does NOT use byte offsets: operator turns are deduped by turn
 * identity (timestamp key, content-hash fallback) and indexed at most once
 * per file, which is robust to appends, re-renders, and compaction alike.
 *
 * Everything here is dependency-free and safe to run against a temp hub in
 * tests. The background loop never throws into the boot path.
 */

const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { appDir, ensureDir, loadRegistry } = require('./config');
const { formatStamp, mailSubjectFrom, parseMailFilename } = require('./mail-format');

const DEFAULT_INTERVAL_SECONDS = 60;
const DEFAULT_MAX_CARDS = 400;
const DEFAULT_RETENTION_DAYS = 7;
/** Per-source-file cap on cards emitted in one pass (burst guard). */
const MAX_CARDS_PER_FILE = 20;
/** Bounded dedupe set for mail filenames seen in both inbox and archive. */
const SEEN_MAIL_CAP = 600;
const GIST_MAX_CHARS = 240;

const STORE_DIR = path.join('knowledge-stack', 'short-term');
const CARDS_DIR = path.join(STORE_DIR, 'cards');
const INDEX_FILE = path.join(STORE_DIR, 'INDEX.md');
const PROMOTIONS_DIR = path.join('knowledge-stack', 'promotions');
const CURSOR_FILE = path.join('.bizagent', 'short-term-cursor.json');

// ---------------------------------------------------------------------------
// Settings + paths
// ---------------------------------------------------------------------------

function shortTermSettings(hub) {
  let s = {};
  try {
    const registry = loadRegistry(hub);
    s = (registry.settings && registry.settings.short_term_memory) || {};
  } catch (_err) {
    s = {};
  }
  const num = (v, dflt, min, max) => {
    const n = Number(v);
    if (!Number.isFinite(n)) return dflt;
    return Math.max(min, Math.min(max, Math.round(n)));
  };
  return {
    // Core memory behavior — on by default (operator decision 2026-12-13);
    // settings.short_term_memory.enabled = false is the escape hatch.
    enabled: s.enabled !== false,
    interval_seconds: num(s.interval_seconds, DEFAULT_INTERVAL_SECONDS, 10, 3600),
    max_cards: num(s.max_cards, DEFAULT_MAX_CARDS, 1, 5000),
    retention_days: num(s.retention_days, DEFAULT_RETENTION_DAYS, 1, 365),
  };
}

function storeDir(hub) {
  return path.join(hub, STORE_DIR);
}

function cardsDir(hub) {
  return path.join(hub, CARDS_DIR);
}

function indexFile(hub) {
  return path.join(hub, INDEX_FILE);
}

function promotionsDir(hub) {
  return path.join(hub, PROMOTIONS_DIR);
}

function cursorFile(hub) {
  return path.join(appDir(hub), 'short-term-cursor.json');
}

function loadCursor(hub) {
  try {
    const raw = JSON.parse(fs.readFileSync(cursorFile(hub), 'utf8'));
    return {
      mailCursorTs: Number(raw.mailCursorTs) > 0 ? Number(raw.mailCursorTs) : 0,
      mailCursorName: typeof raw.mailCursorName === 'string' ? raw.mailCursorName : '',
      seenMail: Array.isArray(raw.seenMail) ? raw.seenMail.filter((n) => typeof n === 'string') : [],
      files: raw.files && typeof raw.files === 'object' ? raw.files : {},
    };
  } catch (_err) {
    return { mailCursorTs: 0, mailCursorName: '', seenMail: [], files: {} };
  }
}

function saveCursor(hub, cursor) {
  const file = cursorFile(hub);
  ensureDir(path.dirname(file));
  const tmp = `${file}.tmp`;
  fs.writeFileSync(tmp, `${JSON.stringify({ ...cursor, updatedAt: new Date().toISOString() })}\n`);
  fs.renameSync(tmp, file);
}

// ---------------------------------------------------------------------------
// Gist + card helpers
// ---------------------------------------------------------------------------

function clip(text, max = GIST_MAX_CHARS) {
  const s = String(text || '').replace(/\s+/g, ' ').trim();
  if (s.length <= max) return s;
  return `${s.slice(0, max - 20)}…[truncated]`;
}

function safeSlug(slug) {
  return String(slug || 'unknown').replace(/[^A-Za-z0-9_-]/g, '').slice(0, 40) || 'unknown';
}

function firstMeaningfulLine(text) {
  for (const line of String(text || '').split(/\r?\n/)) {
    const t = line.trim();
    if (t) return t;
  }
  return '';
}

function writeCard(hub, { timestampMs, source, agent, gist, sourcePath }) {
  const dir = cardsDir(hub);
  ensureDir(dir);
  const name = `${formatStamp(timestampMs)}-${source}-${safeSlug(agent)}-${Math.random().toString(16).slice(2, 6)}.md`;
  const body = [
    '---',
    'kind: short-term-card',
    `timestamp: ${new Date(timestampMs).toISOString()}`,
    `source: ${source}`,
    `agent: ${safeSlug(agent)}`,
    '---',
    '',
    clip(gist),
    '',
    `Source: ${sourcePath}`,
    '',
  ].join('\n');
  fs.writeFileSync(path.join(dir, name), body);
  return name;
}

/** Parse the `Source:` pointer back out of a card file. */
function cardSourcePointer(body) {
  const match = String(body || '').match(/^Source:\s*(.+?)\s*$/m);
  return match ? match[1].trim() : '';
}

/** Card gist = body between the closing `---` and the `Source:` line. */
function cardGist(body) {
  const text = String(body || '');
  const endFence = text.indexOf('---', text.indexOf('---') + 3);
  if (endFence === -1) return clip(firstMeaningfulLine(text));
  const rest = text.slice(endFence + 3);
  const srcIdx = rest.search(/^Source:\s*/m);
  return clip((srcIdx === -1 ? rest : rest.slice(0, srcIdx)).trim());
}

// ---------------------------------------------------------------------------
// Source 1: agent→hub summary mail (hub inbox + archive, cursor by filename)
// ---------------------------------------------------------------------------

function listMailFiles(dir) {
  try {
    return fs.readdirSync(dir).filter((f) => f.endsWith('.md') && !f.startsWith('.'));
  } catch (_err) {
    return [];
  }
}

function mailTimestampMs(name) {
  const parsed = parseMailFilename(name);
  if (parsed) return parsed.timestampMs;
  // Legacy `YYYY-MM-DD-from-slug.md` archive names: date-only sort key.
  const m = name.match(/^(\d{4}-\d{2}-\d{2})-/);
  if (m) return Date.parse(`${m[1]}T00:00:00Z`) || 0;
  return 0;
}

function registeredSlugs(hub) {
  const slugs = new Set();
  try {
    for (const p of loadRegistry(hub).products || []) {
      if (p && p.slug) slugs.add(String(p.slug));
    }
  } catch (_err) { /* no registry — no agent mail to index */ }
  return slugs;
}

/**
 * One agent→hub summary mail → one card. Only mail addressed to hub from a
 * registered product slug counts (operator/hub/office-manager notify traffic
 * is not an
 * agent summary). Returns the number of cards written.
 */
function indexMailSource(hub, cursor, slugs, nextTs) {
  const inbox = listMailFiles(path.join(hub, 'inbox'));
  const archive = listMailFiles(path.join(hub, 'inbox', 'archive'));
  const names = [...new Set([...inbox, ...archive])];
  const candidates = names
    .filter((name) => {
      if (cursor.seenMail.includes(name)) return false;
      const ts = mailTimestampMs(name);
      if (ts > cursor.mailCursorTs) return true;
      return ts === cursor.mailCursorTs && name > cursor.mailCursorName;
    })
    .sort((a, b) => (mailTimestampMs(a) - mailTimestampMs(b)) || a.localeCompare(b));

  let cards = 0;
  let maxTs = cursor.mailCursorTs;
  let maxName = cursor.mailCursorName;
  for (const name of candidates) {
    const ts = mailTimestampMs(name);
    if (ts > maxTs || (ts === maxTs && name > maxName)) { maxTs = ts; maxName = name; }
    cursor.seenMail.push(name);
    const file = fs.existsSync(path.join(hub, 'inbox', name))
      ? path.join(hub, 'inbox', name)
      : path.join(hub, 'inbox', 'archive', name);
    let body = '';
    try {
      body = fs.readFileSync(file, 'utf8');
    } catch (_err) {
      continue; // vanished between listing and read — skip, cursor still advances
    }
    const parsed = parseMailFilename(name);
    const from = parsed ? parsed.from : frontmatterField(body, 'from');
    const to = parsed ? parsed.to : frontmatterField(body, 'to');
    if (String(to).toLowerCase() !== 'hub' || !slugs.has(String(from))) continue;
    const subject = mailSubjectFrom(body, name);
    const gist = subject ? `${subject} — ${firstMeaningfulLine(mailBodyText(body))}` : firstMeaningfulLine(body);
    writeCard(hub, {
      timestampMs: mailTimestampMs(name) || nextTs(),
      source: 'mail',
      agent: from,
      gist,
      sourcePath: path.relative(hub, file),
    });
    cards += 1;
  }
  if (cursor.seenMail.length > SEEN_MAIL_CAP) {
    cursor.seenMail = cursor.seenMail.slice(-SEEN_MAIL_CAP);
  }
  cursor.mailCursorTs = maxTs;
  cursor.mailCursorName = maxName;
  return cards;
}

function frontmatterField(body, field) {
  const match = String(body || '').match(new RegExp(`^${field}:\\s*(.+?)\\s*$`, 'm'));
  return match ? match[1].trim() : '';
}

/** v2 mail body = subject line + blank line + body; legacy keeps frontmatter. */
function mailBodyText(body) {
  const text = String(body || '');
  if (/^---\s*$/m.test(text.slice(0, 4))) {
    const end = text.indexOf('---', 4);
    if (end !== -1) return text.slice(text.indexOf('\n', end) + 1);
  }
  const nl = text.indexOf('\n');
  return nl === -1 ? '' : text.slice(nl + 1).replace(/^\r?\n/, '');
}

// ---------------------------------------------------------------------------
// Sources 2 + 3: append-tracked files (journals, session memory)
// ---------------------------------------------------------------------------

/**
 * Append-tracking read for one file. Returns the new content to index (or ''
 * when nothing new / a rewrite was detected). Updates `entry` in place.
 * Rewrite detection: session files are rewritten wholesale by CP compaction —
 * a boundary mismatch or a shrunken file means the offset is meaningless, so
 * the rewrite is skipped (never re-indexed) and the cursor resets to EOF.
 * The boundary check hashes the 64 bytes just before the stored offset: an
 * append never touches them, a rewrite almost always does (and works even
 * for files smaller than the hash window, where a head hash would false-
 * positive on every append).
 */
const BOUNDARY_BYTES = 64;

function hashBuf(buf) {
  return crypto.createHash('sha256').update(buf).digest('hex').slice(0, 16);
}

function readSlice(fd, start, length) {
  const buf = Buffer.alloc(length);
  const read = fs.readSync(fd, buf, 0, length, start);
  return buf.subarray(0, read);
}

function consumeAppends(absFile, entry) {
  let st;
  try {
    st = fs.statSync(absFile);
  } catch (_err) {
    return '';
  }
  const size = st.size;
  let fd;
  try {
    fd = fs.openSync(absFile, 'r');
  } catch (_err) {
    return '';
  }
  try {
    if (!entry || typeof entry.offset !== 'number') {
      entry.offset = 0;
      entry.tail = '';
    }
    if (size < entry.offset) {
      // Shrunken — rewritten (compaction). Skip, reset to EOF.
      entry.offset = size;
      entry.tail = hashBuf(readSlice(fd, Math.max(0, size - BOUNDARY_BYTES), Math.min(BOUNDARY_BYTES, size)));
      return '';
    }
    if (entry.offset > 0) {
      const back = Math.min(BOUNDARY_BYTES, entry.offset);
      const boundary = hashBuf(readSlice(fd, entry.offset - back, back));
      if (boundary !== entry.tail) {
        // Boundary mismatch — rewritten (compaction). Skip, reset to EOF.
        entry.offset = size;
        entry.tail = hashBuf(readSlice(fd, Math.max(0, size - BOUNDARY_BYTES), Math.min(BOUNDARY_BYTES, size)));
        return '';
      }
    }
    if (size <= entry.offset) return '';
    const content = readSlice(fd, entry.offset, size - entry.offset).toString('utf8');
    entry.offset = size;
    entry.tail = hashBuf(readSlice(fd, Math.max(0, size - BOUNDARY_BYTES), Math.min(BOUNDARY_BYTES, size)));
    return content;
  } finally {
    try {
      fs.closeSync(fd);
    } catch (_err) { /* already closed */ }
  }
}

function journalSources(hub) {
  const dirs = [path.join(hub, 'journal')];
  try {
    for (const p of loadRegistry(hub).products || []) {
      for (const proj of (p && p.projects) || []) {
        const rel = String((proj && proj.path) || '').trim();
        if (!rel) continue;
        const expanded = rel.startsWith('~') ? path.join(process.env.HOME || '', rel.slice(1)) : rel;
        const abs = path.isAbsolute(expanded) ? expanded : path.join(hub, expanded);
        dirs.push(path.join(abs, '.agent', 'journal'));
      }
    }
  } catch (_err) { /* registry unreadable — hub journal only */ }
  return dirs;
}

function listJournalFiles(dir) {
  try {
    return fs.readdirSync(dir)
      .filter((f) => f.endsWith('.md') && !f.startsWith('.'))
      .map((f) => path.join(dir, f));
  } catch (_err) {
    return [];
  }
}

/** Journal bullets → cards (new content only, capped per file per pass). */
function cardsFromJournalContent(content) {
  const bullets = String(content || '')
    .split(/\r?\n/)
    .map((l) => l.trim())
    .filter((l) => /^-\s+\S/.test(l));
  if (bullets.length === 0) {
    const first = firstMeaningfulLine(content);
    return first ? [first] : [];
  }
  return bullets.slice(-MAX_CARDS_PER_FILE);
}

/** Operator turns (`### <role> - <ts>` sections) in appended session content. */
function cardsFromSessionContent(content) {
  return sessionTurnsFromBody(content).map((t) => t.gist).slice(-MAX_CARDS_PER_FILE);
}

/**
 * Parse operator turns out of a (re-)rendered session file. Returns one entry
 * per non-Hub `### <role> - <timestamp>` section with a stable dedupe key:
 * the turn timestamp when parseable, else a content hash. Hub turns are not
 * operator decisions and never produce cards.
 */
function sessionTurnsFromBody(body) {
  const text = String(body || '');
  const sections = text.split(/^### /m).slice(1);
  const turns = [];
  for (const section of sections) {
    // Section = "<role> - <timestamp>\n<body>" (renderRecentTurns shape). The
    // operator role label is the profile display name (varies per hub) — any
    // non-Hub role is an operator turn; Hub turns are not operator decisions.
    const nl = section.indexOf('\n');
    const heading = nl === -1 ? section : section.slice(0, nl);
    const role = heading.replace(/\s*-.*$/, '').trim();
    if (!role || /^hub$/i.test(role)) continue;
    // Turn content sits inside a ```text fence — keep its lines, drop markers.
    const secBody = nl === -1 ? '' : section.slice(nl + 1);
    const lines = [];
    for (const line of secBody.split(/\r?\n/)) {
      const t = line.trim();
      if (!t || /^```/.test(t)) continue;
      lines.push(t);
    }
    const gist = lines.join(' ');
    if (!gist) continue;
    const tsMatch = heading.match(/-\s*(\d{4}-\d{2}-\d{2}T[0-9:.]+Z?)\s*$/);
    const ts = tsMatch ? Date.parse(tsMatch[1]) : NaN;
    turns.push({
      key: Number.isFinite(ts) ? `ts:${tsMatch[1]}` : `hash:${crypto.createHash('sha256').update(section).digest('hex').slice(0, 16)}`,
      ts: Number.isFinite(ts) ? ts : 0,
      gist,
    });
  }
  return turns;
}

function journalAgentForDir(hub, dir) {
  if (path.resolve(dir) === path.resolve(path.join(hub, 'journal'))) return 'hub';
  // <project>/.agent/journal → the project directory name.
  return path.basename(path.dirname(path.dirname(dir)));
}

/** `YYYY-MM-DD.md` journal filename → its date at noon UTC (event time). */
function fileDateTs(name) {
  const m = String(name).match(/^(\d{4}-\d{2}-\d{2})\.md$/);
  if (!m) return 0;
  const ms = Date.parse(`${m[1]}T12:00:00Z`);
  return Number.isFinite(ms) ? ms : 0;
}

function indexAppendSources(hub, cursor, dirs, extraFiles, sourceKind, nextTs) {
  let cards = 0;
  const files = [];
  for (const dir of dirs) files.push(...listJournalFiles(dir));
  for (const f of extraFiles || []) files.push(f);
  for (const absFile of files) {
    const key = absFile;
    const entry = cursor.files[key] || (cursor.files[key] = {});
    const content = consumeAppends(absFile, entry);
    if (!content) continue;
    const gists = sourceKind === 'session' ? cardsFromSessionContent(content) : cardsFromJournalContent(content);
    // Event time when the source carries one (journal file date); discovery
    // time otherwise (sessions). Keeps baseline backfill of historical
    // journals from masquerading as fresh events at promote-and-wipe time.
    const eventTs = sourceKind === 'journal' ? fileDateTs(path.basename(absFile)) : 0;
    for (const gist of gists.slice(-MAX_CARDS_PER_FILE)) {
      writeCard(hub, {
        timestampMs: eventTs || nextTs(),
        source: sourceKind,
        agent: sourceKind === 'session' ? 'operator' : journalAgentForDir(hub, path.dirname(absFile)),
        gist,
        sourcePath: path.relative(hub, absFile),
      });
      cards += 1;
    }
  }
  // Drop cursor entries for files that no longer exist (bounded state).
  for (const key of Object.keys(cursor.files)) {
    try {
      fs.statSync(key);
    } catch (_err) {
      delete cursor.files[key];
    }
  }
  return cards;
}

/** Bounded per-file dedupe set for session turns. */
const SEEN_TURNS_CAP = 400;

/**
 * Session source. Session files are re-rendered WHOLESALE by the CP on every
 * turn (compactHubSession runs on every saveConversation), and the sliding
 * recent-turns window changes the Rolling Summary length each turn — so bytes
 * before any stored offset shift constantly and a byte-offset/boundary-hash
 * cursor misclassifies every normal turn rewrite as a compaction, skipping it
 * (the 2026-12-15 "short-term tier stays empty" bug: session cards were never
 * produced after the baseline). Sessions are therefore deduped by turn
 * identity instead of offsets: each operator turn is indexed at most once per
 * file (timestamp key, content-hash fallback), so appends, re-renders, and
 * compactions all converge to "new turns only". Card event time is the turn's
 * own timestamp, not discovery time.
 */
function indexSessionSource(hub, cursor, dirs, extraFiles, nextTs) {
  let cards = 0;
  const files = [];
  for (const dir of dirs) files.push(...listJournalFiles(dir));
  for (const f of extraFiles || []) files.push(f);
  for (const absFile of files) {
    let body = '';
    try {
      body = fs.readFileSync(absFile, 'utf8');
    } catch (_err) {
      continue; // vanished or unreadable — nothing to index this pass
    }
    const entry = cursor.files[absFile] || (cursor.files[absFile] = {});
    // Take over legacy offset-based session entries (pre-2026-12-15 cursor).
    delete entry.offset;
    delete entry.tail;
    if (!Array.isArray(entry.seenTurns)) entry.seenTurns = [];
    const seen = new Set(entry.seenTurns);
    for (const turn of sessionTurnsFromBody(body)) {
      if (seen.has(turn.key)) continue;
      seen.add(turn.key);
      writeCard(hub, {
        timestampMs: turn.ts || nextTs(),
        source: 'session',
        agent: 'operator',
        gist: turn.gist,
        sourcePath: path.relative(hub, absFile),
      });
      cards += 1;
    }
    entry.seenTurns = [...seen].slice(-SEEN_TURNS_CAP);
  }
  return cards;
}

// ---------------------------------------------------------------------------
// INDEX.md (recency-ordered, rebuilt every pass) + store cap
// ---------------------------------------------------------------------------

const INDEX_HEADER = [
  '# Short-term memory index',
  '',
  'Machine-generated by the control-plane short-term indexer — cards and this index are never hand-written.',
  'Recency-first (newest at top). Hub PTL lookup order: session memory → this index → long-term `knowledge-stack/` → only then query an agent.',
  '',
].join('\n');

function cardTimestampMs(name, body) {
  // Frontmatter ISO timestamp first (millisecond precision — several cards
  // can share one filename stamp second); filename stamp as fallback.
  const fm = String(body || '').match(/^timestamp:\s*(.+?)\s*$/m);
  if (fm) {
    const ms = Date.parse(fm[1]);
    if (Number.isFinite(ms)) return ms;
  }
  const m = String(name).match(/^(\d{4}-\d{2}-\d{2}T\d{6}Z)-/);
  if (m) {
    const ms = Date.parse(`${m[1].slice(0, 11)}${m[1].slice(11, 13)}:${m[1].slice(13, 15)}:${m[1].slice(15, 17)}Z`);
    if (Number.isFinite(ms)) return ms;
  }
  return 0;
}

/**
 * Rebuild INDEX.md newest-first from the cards directory and enforce the
 * max_cards cap (oldest card files beyond the cap are deleted).
 */
function rebuildIndex(hub, maxCards) {
  const dir = cardsDir(hub);
  ensureDir(dir);
  const cards = [];
  for (const name of listMailFiles(dir)) {
    let body = '';
    try {
      body = fs.readFileSync(path.join(dir, name), 'utf8');
    } catch (_err) {
      continue;
    }
    cards.push({ name, ts: cardTimestampMs(name, body), body });
  }
  cards.sort((a, b) => b.ts - a.ts || a.name.localeCompare(b.name));
  for (const card of cards.slice(maxCards)) {
    try {
      fs.unlinkSync(path.join(dir, card.name));
    } catch (_err) { /* best-effort cap enforcement */ }
  }
  const kept = cards.slice(0, maxCards);
  const lines = kept.map((card) => {
    const agent = frontmatterField(card.body, 'agent');
    const source = frontmatterField(card.body, 'source');
    return `- ${new Date(card.ts).toISOString()} | ${source} | ${agent} | ${cardGist(card.body)} | cards/${card.name}`;
  });
  const body = kept.length
    ? `${INDEX_HEADER}${lines.join('\n')}\n`
    : `${INDEX_HEADER}_Empty — no short-term cards yet (or the nightly promote-and-wipe cleared them)._`;
  fs.writeFileSync(indexFile(hub), body);
  return kept.length;
}

// ---------------------------------------------------------------------------
// One indexer pass + boot wiring
// ---------------------------------------------------------------------------

/**
 * One indexing pass over all three sources. Never throws for per-file issues;
 * returns a summary. `opts.nowMs` is injectable for tests.
 */
function indexShortTerm(hub, opts = {}) {
  const settings = shortTermSettings(hub);
  if (!settings.enabled) return { skipped: 'disabled' };
  const nowMs = Number.isFinite(opts.nowMs) ? opts.nowMs : Date.now();
  // Monotonic per-pass clock: cards indexed in the same pass get strictly
  // increasing timestamps so recency order reflects discovery order.
  const clock = { n: 0 };
  const nextTs = () => nowMs + clock.n++;
  const cursor = loadCursor(hub);
  const log = opts.logEvent || require('./structured-log').logEvent;
  let mail = 0;
  let journal = 0;
  let session = 0;
  try {
    mail = indexMailSource(hub, cursor, registeredSlugs(hub), nextTs);
  } catch (err) {
    log(hub, { event: 'short_term_error', source: 'mail', error: (err && err.message) || String(err) });
  }
  try {
    journal = indexAppendSources(hub, cursor, journalSources(hub), [], 'journal', nextTs);
  } catch (err) {
    log(hub, { event: 'short_term_error', source: 'journal', error: (err && err.message) || String(err) });
  }
  try {
    const sessionDirs = [path.join(appDir(hub), 'sessions')];
    const sessionFiles = [path.join(appDir(hub), 'hub-session.md')]; // fallback file
    session = indexSessionSource(hub, cursor, sessionDirs, sessionFiles, nextTs);
  } catch (err) {
    log(hub, { event: 'short_term_error', source: 'session', error: (err && err.message) || String(err) });
  }
  let total = 0;
  try {
    total = rebuildIndex(hub, settings.max_cards);
  } catch (err) {
    log(hub, { event: 'short_term_error', source: 'index', error: (err && err.message) || String(err) });
  }
  saveCursor(hub, cursor);
  const summary = { mail, journal, session, cards_total: total };
  log(hub, { event: 'short_term_index', ...summary });
  return summary;
}

/**
 * Boot wiring (server.js bootAfterListen). No-op when disabled. Self-
 * rescheduling timeout loop; the interval is re-resolved every cycle so
 * settings changes apply without a restart. Never throws into the boot path.
 */
function startShortTermMemory(hub, logEventFn) {
  const log = logEventFn || require('./structured-log').logEvent;
  const settings = shortTermSettings(hub);
  if (!settings.enabled) return null;
  log(hub, { event: 'short_term_starting', interval_seconds: settings.interval_seconds });
  let stopped = false;
  const run = async () => {
    if (stopped) return;
    try {
      indexShortTerm(hub, { logEvent: log });
    } catch (err) {
      log(hub, { event: 'short_term_error', error: (err && err.message) || String(err) });
    }
    if (stopped) return;
    let delayMs = DEFAULT_INTERVAL_SECONDS * 1000;
    try {
      delayMs = shortTermSettings(hub).interval_seconds * 1000;
    } catch (_err) { /* keep default delay */ }
    const timer = setTimeout(run, delayMs);
    if (typeof timer.unref === 'function') timer.unref();
  };
  const first = setTimeout(run, 20 * 1000);
  if (typeof first.unref === 'function') first.unref();
  return { stop() { stopped = true; } };
}

// ---------------------------------------------------------------------------
// Nightly promote-and-wipe
// ---------------------------------------------------------------------------

/**
 * Promote short-term cards still inside the retention window into the
 * long-term stack (`knowledge-stack/promotions/<YYYY-MM>.md`), then wipe the
 * short-term store (cards + INDEX reset). The cursor is untouched — sources
 * keep streaming after the wipe. Idempotent: a second run over an empty
 * store promotes and drops nothing.
 */
function promoteAndWipeShortTerm(hub, opts = {}) {
  const settings = shortTermSettings(hub);
  if (!settings.enabled) return { skipped: 'disabled' };
  const nowMs = Number.isFinite(opts.nowMs) ? opts.nowMs : Date.now();
  const log = opts.logEvent || require('./structured-log').logEvent;
  const dir = cardsDir(hub);
  const cutoff = nowMs - settings.retention_days * 24 * 60 * 60 * 1000;
  const promote = [];
  let dropped = 0;
  for (const name of listMailFiles(dir)) {
    let body = '';
    try {
      body = fs.readFileSync(path.join(dir, name), 'utf8');
    } catch (_err) {
      continue;
    }
    const ts = cardTimestampMs(name, body);
    if (ts >= cutoff) {
      promote.push({ name, ts, body });
    } else {
      try {
        fs.unlinkSync(path.join(dir, name));
        dropped += 1;
      } catch (_err) { /* best-effort */ }
    }
  }
  let promoted = 0;
  if (promote.length > 0) {
    ensureDir(promotionsDir(hub));
    const month = new Date(nowMs).toISOString().slice(0, 7);
    const promoFile = path.join(promotionsDir(hub), `${month}.md`);
    if (!fs.existsSync(promoFile)) {
      fs.writeFileSync(promoFile, '# Long-term promotions (from short-term memory)\n\nPromoted by the nightly promote-and-wipe; cards are absorbed into the curated stack by the weekly refresh.\n\n');
    }
    promote.sort((a, b) => a.ts - b.ts);
    const block = [
      `## ${new Date(nowMs).toISOString().slice(0, 10)} promote-and-wipe`,
      '',
      ...promote.map((card) => {
        const agent = frontmatterField(card.body, 'agent');
        const source = frontmatterField(card.body, 'source');
        const src = cardSourcePointer(card.body);
        return `- ${new Date(card.ts).toISOString()} | ${source} | ${agent} | ${cardGist(card.body)}${src ? ` (source: ${src})` : ''}`;
      }),
      '',
    ].join('\n');
    fs.appendFileSync(promoFile, block);
    promoted = promote.length;
  }
  // Wipe: whatever remains (promoted or not) leaves short-term.
  ensureDir(dir);
  for (const name of listMailFiles(dir)) {
    try {
      fs.unlinkSync(path.join(dir, name));
    } catch (_err) { /* best-effort */ }
  }
  fs.writeFileSync(indexFile(hub), `${INDEX_HEADER}_Empty — the nightly promote-and-wipe cleared the store; recent events live in knowledge-stack/promotions/ until the weekly refresh absorbs them._`);
  log(hub, { event: 'short_term_promote_wipe', promoted, dropped });
  return { promoted, dropped };
}

module.exports = {
  CARDS_DIR,
  DEFAULT_INTERVAL_SECONDS,
  DEFAULT_MAX_CARDS,
  DEFAULT_RETENTION_DAYS,
  GIST_MAX_CHARS,
  INDEX_FILE,
  PROMOTIONS_DIR,
  STORE_DIR,
  cardGist,
  cardSourcePointer,
  cardTimestampMs,
  cardsFromJournalContent,
  cardsFromSessionContent,
  consumeAppends,
  cursorFile,
  indexShortTerm,
  indexFile,
  loadCursor,
  mailTimestampMs,
  promoteAndWipeShortTerm,
  rebuildIndex,
  saveCursor,
  sessionTurnsFromBody,
  shortTermSettings,
  startShortTermMemory,
  storeDir,
};