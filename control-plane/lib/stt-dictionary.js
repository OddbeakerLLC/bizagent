/**
 * Per-user STT dictionary: learned word corrections for voice dictation.
 *
 * When the user edits text the mic button just inserted (whisper wrote
 * "bus agent", the user corrected it to "BizAgent"), the console diffs the
 * edit against the original STT output and offers the substitution as a
 * {said, meant} dictionary entry. Entries persist per-user server-side and
 * are fed to oddbeaker-stt on every transcription (hotword prompt +
 * deterministic replacement pass), so the next "BizAgent" lands correctly.
 *
 * Storage: <hub>/.bizagent/stt-dictionary/<username>.json — one JSON file
 * per user, atomic writes, hard entry cap.
 */

const fs = require("fs");
const path = require("path");
const { appDir, ensureDir } = require("./config");
const { writeJsonAtomic } = require("./atomic-state");
// Pure edit-diff logic is shared with the browser (public/stt-diff.js, UMD).
const {
  extractCorrections,
  correctionsFromSttInsert,
} = require("../public/stt-diff");

const MAX_ENTRIES = 500;
const MAX_TERM_CHARS = 120;
/** Cap on the URL-encoded dictionary payload forwarded upstream. */
const MAX_UPSTREAM_QUERY_CHARS = 6000;

function dictionaryDir(hub) {
  return path.join(appDir(hub), "stt-dictionary");
}

function dictionaryPath(hub, username) {
  // Usernames are normalized (trimmed, lowercased) at login; keep the file
  // name conservative regardless.
  const safe = String(username || "operator").replace(/[^a-z0-9._-]/gi, "_").slice(0, 64) || "operator";
  return path.join(dictionaryDir(hub), `${safe}.json`);
}

function sanitizeEntry(entry) {
  if (!entry || typeof entry !== "object") return null;
  const clean = (v) => String(v == null ? "" : v).replace(/\s+/g, " ").trim().slice(0, MAX_TERM_CHARS);
  const said = clean(entry.said);
  const meant = clean(entry.meant);
  if (!said || !meant || said.toLowerCase() === meant.toLowerCase()) return null;
  return { said, meant };
}

function loadDictionary(hub, username) {
  try {
    const raw = JSON.parse(fs.readFileSync(dictionaryPath(hub, username), "utf8"));
    if (!Array.isArray(raw)) return [];
    return raw.map(sanitizeEntry).filter(Boolean).slice(0, MAX_ENTRIES);
  } catch (_) {
    return [];
  }
}

function saveDictionary(hub, username, entries) {
  ensureDir(dictionaryDir(hub));
  writeJsonAtomic(dictionaryPath(hub, username), entries.slice(0, MAX_ENTRIES), { mode: 0o600 });
}

/**
 * Add entries (deduped on case-insensitive `said`; a new entry for an
 * existing `said` replaces the old meaning). Returns { added, entries }.
 */
function addEntries(hub, username, incoming) {
  const list = Array.isArray(incoming) ? incoming : [];
  const entries = loadDictionary(hub, username);
  let added = 0;
  for (const raw of list) {
    const entry = sanitizeEntry(raw);
    if (!entry) continue;
    const key = entry.said.toLowerCase();
    const idx = entries.findIndex((e) => e.said.toLowerCase() === key);
    if (idx >= 0) {
      if (entries[idx].meant.toLowerCase() !== entry.meant.toLowerCase()) {
        entries[idx] = { ...entry, updated_at: new Date().toISOString() };
        added += 1;
      }
    } else if (entries.length < MAX_ENTRIES) {
      entries.push({ ...entry, added_at: new Date().toISOString() });
      added += 1;
    }
  }
  if (added > 0) saveDictionary(hub, username, entries);
  return { added, entries };
}

function removeEntry(hub, username, said) {
  const key = String(said || "").trim().toLowerCase();
  if (!key) return { removed: 0, entries: loadDictionary(hub, username) };
  const entries = loadDictionary(hub, username).filter(
    (e) => e.said.toLowerCase() !== key
  );
  saveDictionary(hub, username, entries);
  return { removed: 1, entries };
}

/**
 * Word-level diff of the user's edited text against the original STT output
 * lives in ../public/stt-diff.js (shared with the browser); re-exported here
 * so server-side callers and tests have one import path.
 */
function tokenize(text) {
  return String(text || "").split(/\s+/).filter(Boolean).slice(0, 400);
}

/**
 * Serialize entries for the upstream oddbeaker-stt call (URL-encoded JSON in
 * the `replacements` query param). Trims from the end until it fits the cap.
 */
function dictionaryQueryParam(entries) {
  let list = Array.isArray(entries) ? entries.slice(0, MAX_ENTRIES) : [];
  if (!list.length) return "";
  let encoded = encodeURIComponent(JSON.stringify(list.map((e) => ({ said: e.said, meant: e.meant }))));
  while (encoded.length > MAX_UPSTREAM_QUERY_CHARS && list.length > 1) {
    list = list.slice(0, list.length - 1);
    encoded = encodeURIComponent(JSON.stringify(list.map((e) => ({ said: e.said, meant: e.meant }))));
  }
  return encoded.length <= MAX_UPSTREAM_QUERY_CHARS ? encoded : "";
}

module.exports = {
  MAX_ENTRIES,
  MAX_UPSTREAM_QUERY_CHARS,
  dictionaryDir,
  dictionaryPath,
  loadDictionary,
  saveDictionary,
  addEntries,
  removeEntry,
  extractCorrections,
  correctionsFromSttInsert,
  dictionaryQueryParam,
  sanitizeEntry,
};
