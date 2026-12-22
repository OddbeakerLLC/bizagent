'use strict';

/**
 * Secret redaction for DGen form values (2026-12-20 framework fix).
 *
 * Leak path this closes: scripts/form-answer.sh prints the claimed form
 * response ({ form_id, agent, button, fields }) as a tool result so the agent
 * can use the values. The model then echoes those values in its reasoning and
 * prose — and every stdout line of the agent process (Thinking: lines,
 * assistant content, progress/fail lines) lands in logs/dispatch-<slug>.log.
 * Result: claimed secrets were plastered across dispatch logs even though the
 * response file itself is 0600 and deleted on claim.
 *
 * Fix: any tool result that carries a form-response shape has its field
 * values collected into a redaction set, and all console output is scrubbed
 * before it reaches stdout. The values still reach the model context (the
 * agent needs them to act); they just never persist in the dispatch logs.
 *
 * Scope note: this scrubs the agent process's own stdout/stderr. It cannot
 * retroactively clean log lines already written earlier in the same dispatch
 * (the first echo typically happens after the claim, so in practice nothing
 * leaks), and it does not rewrite files the agent chooses to write — journal
 * / mail hygiene stays an agent-rule matter (docs/FORMS.md).
 */

const util = require('util');

// Values shorter than this are not redacted: tiny strings ("true", "123456")
// would mangle logs wholesale when replaced. DGen password fields are expected
// to be real secrets (keys/tokens), well above this floor.
const MIN_REDACT_LENGTH = 6;
const MAX_REDACTIONS = 500;

const redactions = new Set();
let installed = false;

/** True when text may embed a form-response JSON object (form_id + fields). */
function looksLikeFormResponse(text) {
  return (
    typeof text === 'string' && text.includes('"form_id"') && text.includes('"fields"')
  );
}

/**
 * Extract the raw text of each `"fields": { ... }` object from a blob that may
 * embed one or more form responses (pretty-printed or inline). Brace-matched
 * with string/escape awareness so values containing braces don't derail it.
 */
function extractFieldsBlocks(text) {
  const out = [];
  const src = String(text || '');
  const re = /"fields"\s*:\s*\{/g;
  let m;
  while ((m = re.exec(src)) !== null) {
    const start = m.index + m[0].length - 1; // at the opening '{'
    let depth = 0;
    let inStr = false;
    let esc = false;
    let end = -1;
    for (let i = start; i < src.length; i += 1) {
      const c = src[i];
      if (inStr) {
        if (esc) esc = false;
        else if (c === '\\') esc = true;
        else if (c === '"') inStr = false;
        continue;
      }
      if (c === '"') inStr = true;
      else if (c === '{') depth += 1;
      else if (c === '}') {
        depth -= 1;
        if (depth === 0) {
          end = i;
          break;
        }
      }
    }
    if (end > start) out.push(src.slice(start, end + 1));
  }
  return out;
}

function remember(value) {
  if (typeof value !== 'string') return;
  const v = value.trim();
  if (v.length < MIN_REDACT_LENGTH) return;
  if (redactions.size >= MAX_REDACTIONS) return;
  redactions.add(v);
}

/**
 * Collect candidate secret values from a tool result. Walks string values on
 * the result object (stdout/stderr/content/body and nested containers), finds
 * embedded `"fields": {...}` blocks, and records every string field value.
 * Non-form results are untouched; collection is best-effort and silent.
 */
function collectFormSecrets(result) {
  try {
    const blobs = [];
    const visit = (node, depth) => {
      if (node == null || blobs.length > 64) return;
      if (typeof node === 'string') {
        if (looksLikeFormResponse(node)) blobs.push(node);
        return;
      }
      if (typeof node !== 'object' || depth > 4) return;
      for (const v of Object.values(node)) visit(v, depth + 1);
    };
    visit(result, 0);
    for (const blob of blobs) {
      for (const block of extractFieldsBlocks(blob)) {
        let fields;
        try {
          fields = JSON.parse(block);
        } catch (_err) {
          continue;
        }
        if (fields && typeof fields === 'object') {
          for (const v of Object.values(fields)) remember(v);
        }
      }
    }
  } catch (_err) {
    /* best-effort: never break tool execution over redaction */
  }
}

/** Replace every collected secret with a marker (longest first). */
function scrubSecrets(text) {
  let out = String(text == null ? '' : text);
  if (redactions.size === 0) return out;
  const sorted = [...redactions].sort((a, b) => b.length - a.length);
  for (const secret of sorted) {
    if (out.includes(secret)) out = out.split(secret).join('[REDACTED]');
  }
  return out;
}

/**
 * Wrap console.log/error/warn so no collected secret reaches stdout/stderr
 * (dispatch-<slug>.log captures both). Idempotent.
 */
function installConsoleScrubbing() {
  if (installed) return;
  installed = true;
  const origLog = console.log.bind(console);
  const origError = console.error.bind(console);
  const origWarn = console.warn.bind(console);
  console.log = (...args) => origLog(scrubSecrets(util.format(...args)));
  console.error = (...args) => origError(scrubSecrets(util.format(...args)));
  console.warn = (...args) => origWarn(scrubSecrets(util.format(...args)));
}

module.exports = {
  MIN_REDACT_LENGTH,
  collectFormSecrets,
  extractFieldsBlocks,
  installConsoleScrubbing,
  looksLikeFormResponse,
  scrubSecrets,
};