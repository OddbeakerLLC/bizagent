'use strict';
/**
 * Hub-side client for the tts-summarizer sidecar (hub dispatch 2026-11-28).
 *
 * The sidecar (OddbeakerLLC/tts-summarizer, default 127.0.0.1:9203) condenses
 * a full reply body into exactly two speech-ready sentences for the console
 * TTS speak path. Contract:
 *   POST /summarize  {"text": "<reply body>"}
 *     200 -> {"summary": "<two sentences>", ...}
 *     503 -> {"summary": null, ...}   (validation failed after retry)
 *
 * Fail behavior: this client NEVER throws. Any non-200, timeout, or network
 * error resolves { summary: null } — the fallback signal. The caller (the
 * /api/tts/summarize route) passes that through and the client speak path
 * falls back to its inline summary, so a broken or missing sidecar can never
 * degrade or block spoken output.
 */

const DEFAULT_SUMMARIZER_URL = "http://127.0.0.1:9203";

function summarizerUrl() {
  return String(process.env.BIZAGENT_TTS_SUMMARIZER_URL || DEFAULT_SUMMARIZER_URL)
    .trim()
    .replace(/\/+$/, "");
}

/** Hard ceiling on how long the speak path may wait for the sidecar. */
function summarizerTimeoutMs() {
  return Math.max(1000, Number(process.env.BIZAGENT_TTS_SUMMARIZER_TIMEOUT_MS || 35000));
}

/**
 * Summarize one reply body for speech.
 * @returns {Promise<{summary: string|null, reason?: string}>} never throws
 */
async function ttsSummarizeForSpeech(text) {
  const input = String(text || "");
  if (!input.trim()) return { summary: null, reason: "empty text" };
  let res;
  try {
    res = await fetch(`${summarizerUrl()}/summarize`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text: input }),
      signal: AbortSignal.timeout(summarizerTimeoutMs()),
    });
  } catch (err) {
    return {
      summary: null,
      reason: `summarizer unreachable: ${(err && err.message) || err}`,
    };
  }
  if (!res.ok) return { summary: null, reason: `summarizer HTTP ${res.status}` };
  let parsed = null;
  try {
    parsed = await res.json();
  } catch (_err) {
    return { summary: null, reason: "summarizer returned a non-JSON body" };
  }
  const summary =
    parsed && typeof parsed.summary === "string" ? parsed.summary.trim() : "";
  if (!summary) return { summary: null, reason: "summarizer returned an empty summary" };
  return { summary };
}

module.exports = {
  DEFAULT_SUMMARIZER_URL,
  summarizerUrl,
  summarizerTimeoutMs,
  ttsSummarizeForSpeech,
};