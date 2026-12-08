'use strict';

/**
 * Vision image ingestion for bizagent-agent.
 *
 * Two paths feed images into the model context:
 *
 * 1. Turn-prompt marker (control-plane injection era). The control plane marks
 *    image attachments in the ephemeral turn prompt:
 *
 *      <!-- bizagent-vision
 *      .bizagent/uploads/hub/<conversation>/<file>.png
 *      -->
 *
 *    The runtime parses that marker and attaches the files to the initial
 *    user message as OpenAI-style image_url content blocks (base64 data URL).
 *
 * 2. Read-triggered attachment (framework rework §4d replacement for the
 *    marker once mail injection is removed). When the agent read_files a mail
 *    whose body carries an `Attachments:` block, the runtime collects the
 *    referenced images (collectAttachmentImages — same safe-roots policy as
 *    the control plane) and attaches them as a user message right after the
 *    tool results. BIZAGENT_AGENT_VISION_READ_ATTACH=0 disables path 2.
 *
 * This shape is accepted by OpenAI-compatible providers and by the
 * Anthropic OpenAI SDK compatibility layer, so it stays provider-agnostic.
 * Paths resolve against the hub root (BIZAGENT_HUB, else the process cwd):
 * the hub runtime sandbox links `.bizagent`, and product agents run from the
 * hub root.
 */

const fs = require('fs');
const path = require('path');

/** Marker the control plane writes into turn prompts (hub-memory visionTurnBlock). */
const VISION_BLOCK_RE = /<!--\s*bizagent-vision\s*\r?\n([\s\S]*?)-->/;

const MIME_BY_EXT = {
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.jpeg': 'image/jpeg',
  '.webp': 'image/webp',
  '.gif': 'image/gif',
};

/** Per-image raw-byte cap (Anthropic limits images to 5 MiB; stay under). */
const MAX_IMAGE_BYTES = Math.floor(4.5 * 1024 * 1024);
/** Max images attached to one turn (matches the control-plane cap). */
const MAX_IMAGES = 8;

/** Image extensions treated as vision attachments (mirrors the CP-side set). */
const VISION_IMAGE_EXTS = new Set(Object.keys(MIME_BY_EXT));

/** Hub-relative roots an attachment path may live under (mirrors the CP-side
 * assertAllowedAttachmentPath policy: the uploads drop zone or company/). */
const SAFE_ATTACHMENT_ROOTS = ['.bizagent/uploads/', 'company/'];

/** Hub-relative image paths marked in the prompt text. */
function parseVisionPaths(promptText) {
  const match = String(promptText || '').match(VISION_BLOCK_RE);
  if (!match) return [];
  return match[1]
    .split(/\r?\n/)
    .map((line) => line.replace(/^-\s*/, '').trim())
    .filter(Boolean);
}

function mimeFor(file) {
  return MIME_BY_EXT[path.extname(String(file)).toLowerCase()] || 'image/png';
}

/**
 * Load marked images as image_url content blocks. Soft-fails per image with a
 * console note (unreadable, empty, too large) so one bad file never kills the
 * turn. Returns [] when nothing usable remains.
 */
function loadVisionBlocks(paths) {
  const blocks = [];
  const list = Array.isArray(paths) ? paths.slice(0, MAX_IMAGES) : [];
  for (const rel of list) {
    const p = String(rel || '').trim();
    if (!p || p.includes('..')) continue;
    let data;
    try {
      data = fs.readFileSync(path.resolve(p));
    } catch (err) {
      console.log(`Vision: skipping unreadable image ${p} (${err.message || err})`);
      continue;
    }
    if (data.length === 0) continue;
    if (data.length > MAX_IMAGE_BYTES) {
      console.log(
        `Vision: skipping image ${p} (${(data.length / 1048576).toFixed(1)} MiB exceeds the ${MAX_IMAGE_BYTES / 1048576} MiB per-image limit)`,
      );
      continue;
    }
    blocks.push({
      type: 'image_url',
      image_url: { url: `data:${mimeFor(p)};base64,${data.toString('base64')}` },
    });
  }
  return blocks;
}

/**
 * Build the initial user message content: plain string when no images,
 * otherwise [text block, image blocks...] as chat content parts.
 */
function buildUserContent(text, imageBlocks) {
  if (!Array.isArray(imageBlocks) || imageBlocks.length === 0) {
    return String(text || '');
  }
  return [{ type: 'text', text: String(text || '') }, ...imageBlocks];
}

/**
 * Attachment paths from a read file's text. Mirrors the control-plane parser
 * (hub-memory.attachmentPathsFromMailBody) exactly: only lines inside an
 * `Attachments:` block of the shape `- \`path\` (name)` count, so ordinary
 * prose that mentions a path never produces vision attachments.
 */
function attachmentPathsFromText(text) {
  const paths = [];
  let inBlock = false;
  for (const line of String(text || '').split(/\r?\n/)) {
    const trimmed = line.trim();
    if (/^Attachments:\s*$/.test(trimmed)) {
      inBlock = true;
      continue;
    }
    if (!inBlock) continue;
    if (trimmed === '') continue; // trailing blank line after the list
    const match = trimmed.match(/^-\s+`([^`]+)`/);
    if (!match) break; // any other line ends the block
    paths.push(match[1].trim());
  }
  return paths;
}

/**
 * Existing image attachments referenced by a read file's text, safe to attach.
 * Mirrors the CP-side collectVisionImages policy: image extension only, path
 * must resolve inside the hub and under an allowed root (.bizagent/uploads/
 * or company/), file must exist on disk. Deduped against `opts.seen` (a Set
 * of already-attached hub-relative paths — seed it with the turn prompt's
 * marker paths so an agent re-reading inlined mail never double-attaches),
 * capped at `opts.budget` (default MAX_IMAGES), hub-relative forward slashes.
 */
function collectAttachmentImages(text, opts = {}) {
  const hubRoot = path.resolve(opts.hubRoot || process.cwd());
  const seen = opts.seen instanceof Set ? opts.seen : new Set();
  const budget =
    opts.budget == null ? MAX_IMAGES : Math.max(0, Math.floor(Number(opts.budget) || 0));
  const out = [];
  for (const claimed of attachmentPathsFromText(text)) {
    if (out.length >= budget) break;
    const raw = String(claimed || '').replace(/\\/g, '/').replace(/^\/+/, '');
    if (!raw || raw.includes('..')) continue;
    const ext = path.extname(raw).toLowerCase();
    if (!VISION_IMAGE_EXTS.has(ext)) continue;
    const abs = path.resolve(hubRoot, raw);
    const rel = path.relative(hubRoot, abs).split(path.sep).join('/');
    if (!rel || rel.startsWith('..') || path.isAbsolute(rel)) continue; // escapes hub
    if (!SAFE_ATTACHMENT_ROOTS.some((root) => rel.startsWith(root))) continue;
    if (seen.has(rel)) continue;
    let stat = null;
    try {
      stat = fs.statSync(abs);
    } catch (_err) {
      continue;
    }
    if (!stat.isFile()) continue;
    seen.add(rel);
    out.push(rel);
  }
  return out;
}

/**
 * Heuristic: does this provider error look like the model/provider refusing
 * image content? Used to soft-fail to a text-only retry instead of dying.
 * Auth/credit/rate-limit errors are deliberately NOT matched.
 */
function looksImageRelated(err) {
  const status = err && (err.status || err.statusCode);
  const text = String(
    (err && ((err.error && (err.error.message || err.error.type)) || err.message)) || err || '',
  ).toLowerCase();
  if (status === 413 || status === 415) return true;
  if (status === 400 && /image|vision|multimodal|block|base64|media|content/.test(text)) return true;
  return /(?:does not|doesn't|cannot|can't)\s+(?:support|accept|allow|handle)\s+[^.]{0,20}(?:image|vision|multimodal)|(?:image|vision|multimodal)\b[^.]{0,30}\bnot\s+(?:supported|allowed|enabled)\b|\bnot a multimodal\b|\bno (?:image|vision) (?:support|input)\b/.test(text);
}

module.exports = {
  MAX_IMAGES,
  MAX_IMAGE_BYTES,
  SAFE_ATTACHMENT_ROOTS,
  VISION_IMAGE_EXTS,
  attachmentPathsFromText,
  buildUserContent,
  collectAttachmentImages,
  loadVisionBlocks,
  looksImageRelated,
  parseVisionPaths,
};
