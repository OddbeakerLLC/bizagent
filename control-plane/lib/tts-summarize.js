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
 *
 * Observability (hub dispatch 2026-11-28): when a hub path is supplied
 * (opts.hub), each invocation logs structured events to the hub log —
 *   tts_summarizer_detect  (info)  — the speak path detected a summarizer
 *                                   candidate and is invoking the sidecar.
 *   tts_summarizer_used    (info)  — sidecar answered with a usable summary.
 *   tts_summarizer_failed  (warn)  — any failure (unreachable / HTTP / bad
 *                                   body / empty); visible without debug mode.
 * Failures are warn-level so they surface without any debug switch; routine
 * detection/connection detail is info. With BIZAGENT_TTS_DEBUG enabled the
 * events carry extra detail (timeout, sizes). No secrets or API keys are
 * ever logged — the backend field is the loopback sidecar URL only.
 */

const { logEvent } = require("./log");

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
 * Server-side TTS debug switch (hub dispatch 2026-11-28). Off by default;
 * when on, TTS log events carry additional detail (timeouts, sizes, cache
 * hits, timing). Fits the existing BIZAGENT_TTS_* env config pattern.
 */
function ttsDebugEnabled() {
  const v = String(process.env.BIZAGENT_TTS_DEBUG || "").trim().toLowerCase();
  return v === "1" || v === "true" || v === "yes" || v === "on";
}

/** Log only when a real hub path was supplied (lib stays usable without one). */
function logTts(hub, event, fields) {
  if (!hub || typeof hub !== "string") return;
  try {
    logEvent(hub, { event, ...fields });
  } catch (_err) { /* logging must never break the speak path */ }
}

/**
 * Summarize one reply body for speech.
 * @param {string} text
 * @param {{ hub?: string }} [opts] hub root for structured logging (optional)
 * @returns {Promise<{summary: string|null, reason?: string}>} never throws
 */
async function ttsSummarizeForSpeech(text, opts) {
  const hub = opts && typeof opts.hub === "string" ? opts.hub : "";
  const debug = ttsDebugEnabled();
  const input = String(text || "");
  if (!input.trim()) {
    if (debug) {
      logTts(hub, "tts_summarizer_debug", {
        detail: "empty text — sidecar not invoked",
        chars_in: input.length,
      });
    }
    return { summary: null, reason: "empty text" };
  }
  const backend = summarizerUrl();
  const started = Date.now();
  // Detection line (info): the speak path selected the sidecar for this reply.
  logTts(hub, "tts_summarizer_detect", {
    status: "ok",
    backend,
    chars_in: input.length,
    ...(debug ? { timeout_ms: summarizerTimeoutMs() } : {}),
  });
  let res;
  try {
    res = await fetch(`${backend}/summarize`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text: input }),
      signal: AbortSignal.timeout(summarizerTimeoutMs()),
    });
  } catch (err) {
    const reason = `summarizer unreachable: ${(err && err.message) || err}`;
    logTts(hub, "tts_summarizer_failed", {
      status: "warn",
      backend,
      duration_ms: Date.now() - started,
      reason,
      fallback: "inline_summary",
    });
    return { summary: null, reason };
  }
  if (!res.ok) {
    const reason = `summarizer HTTP ${res.status}`;
    logTts(hub, "tts_summarizer_failed", {
      status: "warn",
      backend,
      duration_ms: Date.now() - started,
      reason,
      fallback: "inline_summary",
    });
    return { summary: null, reason };
  }
  let parsed = null;
  try {
    parsed = await res.json();
  } catch (_err) {
    const reason = "summarizer returned a non-JSON body";
    logTts(hub, "tts_summarizer_failed", {
      status: "warn",
      backend,
      duration_ms: Date.now() - started,
      reason,
      fallback: "inline_summary",
    });
    return { summary: null, reason };
  }
  const summary =
    parsed && typeof parsed.summary === "string" ? parsed.summary.trim() : "";
  if (!summary) {
    const reason = "summarizer returned an empty summary";
    logTts(hub, "tts_summarizer_failed", {
      status: "warn",
      backend,
      duration_ms: Date.now() - started,
      reason,
      fallback: "inline_summary",
    });
    return { summary: null, reason };
  }
  // Successful invocation line (info): which summarizer/backend was used.
  logTts(hub, "tts_summarizer_used", {
    status: "ok",
    backend,
    duration_ms: Date.now() - started,
    chars_in: input.length,
    chars_out: summary.length,
  });
  return { summary };
}

module.exports = {
  DEFAULT_SUMMARIZER_URL,
  summarizerUrl,
  summarizerTimeoutMs,
  ttsDebugEnabled,
  ttsSummarizeForSpeech,
};