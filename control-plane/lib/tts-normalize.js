'use strict';
/**
 * AI-based TTS normalization for Library Listen (hub dispatch 2026-11-28).
 *
 * Regex passes cannot reliably rewrite symbol-heavy prose: decimal numbers
 * ("1.75 GB"), compound number words ("7-billion-parameter"), slash-separated
 * tokens ("and/or", "input/output", paths like "control-plane/lib"), or the
 * time-of-day vs elapsed-duration ambiguity ("11:30 pm" vs "2:30" of a
 * video) — the reading depends on surrounding sentence context. This layer
 * sends a speech chunk to the hub's configured LLM (the same provider/model
 * the hub agent uses) and returns a faithful spoken-form translation, e.g.:
 *   "1.75 GB"            -> "one point seven five gigabytes"
 *   "and/or"             -> "and or"
 *   "at 11:30 pm"        -> "at eleven thirty P M"
 *   "2:30" (elapsed)     -> "two minutes thirty seconds"
 *
 * Fail behavior matches the rest of the Listen stack: any failure throws and
 * the caller (library.js) falls back to the un-normalized text with a visible
 * warning instead of silently garbling or blocking playback.
 */

const { requireCliDef } = require("./cli-config");
const { logEvent } = require("./log");

/**
 * Server-side TTS debug switch (hub dispatch 2026-11-28) — same env var the
 * summarizer lib uses. When on, TTS libs log additional detail (cache hits,
 * timing) as structured events; never secrets, never API keys.
 */
function ttsDebugEnabled() {
  const v = String(process.env.BIZAGENT_TTS_DEBUG || "").trim().toLowerCase();
  return v === "1" || v === "true" || v === "yes" || v === "on";
}

/** Debug-only event; logged only when the switch is on and a hub path exists. */
function logTtsDebugEvent(hub, event, fields) {
  if (!hub || typeof hub !== "string" || !ttsDebugEnabled()) return;
  try {
    logEvent(hub, { event, ...fields });
  } catch (_err) { /* logging must never break the speak path */ }
}

const MAX_TEXT_CHARS = 4000;
const SYSTEM_PROMPT = [
  "You prepare short text passages to be read aloud by a text-to-speech voice.",
  "Rewrite the text into its SPOKEN FORM: replace digits, symbols, and ambiguous time tokens with exactly the words a person would say aloud.",
  "Never summarize, never omit, never add content — the output must be a faithful spoken-form translation of the same words.",
  "Keep everything else EXACTLY as written — same wording, punctuation, capitalization, and line breaks, except where a rule below changes them.",
  "Rules:",
  '- Decimal numbers: "1.75 GB" -> "one point seven five gigabytes"; "0.5" -> "zero point five"; "3.14" -> "three point one four".',
  '- Numbers with units: "28 GB" -> "twenty-eight gigabytes"; "5 kg" -> "five kilograms"; "50%" -> "fifty percent"; "$12" -> "twelve dollars".',
  '- Compound number words: "7-billion-parameter" -> "seven billion parameter"; "3rd-party" -> "third party".',
  '- Slash-separated tokens: "and/or" -> "and or"; "input/output" -> "input output"; "24/7" -> "twenty-four seven".',
  '- Paths and identifiers: "control-plane/lib" -> "control plane slash lib"; "server.js" -> "server dot J S"; "user_id" -> "user underscore i d".',
  '- Clock times: "11:30 pm" -> "eleven thirty P M"; "09:15" in a schedule context -> "nine fifteen"; "14:00" in a schedule context -> "fourteen hundred".',
  '- UTC / Zulu timestamps: "09:34Z", "09:34z", "09:34 UTC" -> "nine thirty four UTC" — the trailing Z means UTC, always speak the token as a time of day.',
  '- Time beats ratio: a colon token is a TIME OF DAY whenever the hour is 00-23 and the minutes are 00-59 (including a leading-zero hour like "09:05") — never speak a valid clock time as "9 of 34" or "9 out of 34". Read a colon pair as a ratio ("3 to 4", "16 by 9") only when the surrounding text clearly makes it one (scores, odds, aspect ratios) or the hour is outside 00-23.',
  '- Elapsed times: "2:30" when it means a duration -> "two minutes thirty seconds"; "1:05:30" -> "one hour five minutes thirty seconds".',
  '- Durations already written as words ("11 hours and 30 minutes", "90 seconds") stay unchanged.',
  '- Dates are not clock times: leave "2026-11-28" or "November 28" unchanged.',
  '- Common abbreviations get their spoken form: "e.g." -> "for example"; "i.e." -> "that is"; "vs." -> "versus"; "etc." -> "et cetera". Leave other abbreviations unchanged.',
  "- Use the surrounding sentences to decide whether a token is a time-of-day or a duration, and to pick the natural spoken form.",
  "- If nothing in the text needs rewriting, return it unchanged.",
  "Return ONLY the rewritten text — no explanations, no quotes, no markdown fences.",
].join("\n");

function normalizeTimeoutMs() {
  return Math.max(1000, Number(process.env.BIZAGENT_TTS_NORMALIZE_TIMEOUT_MS || 20000));
}

/** LLM target for one-shot normalization: llmapi mode first, else direct provider. */
function resolveLlmTarget(config) {
  const llmapiBase = String(
    process.env.BIZAGENT_LLMAPI_URL || process.env.LLMAPI_URL || "",
  ).trim().replace(/\/+$/, "");
  const provider = String((config && config.hubProvider) || "").trim();
  const model = String(
    process.env.BIZAGENT_TTS_NORMALIZE_MODEL ||
      (config && config.hubModel) ||
      "",
  ).trim();
  if (!model) throw new Error("no model configured for TTS normalization (settings.hub_agent.model)");

  if (llmapiBase) {
    const token = process.env.BIZAGENT_LLMAPI_TOKEN || process.env.LLMAPI_TOKEN || "";
    return { mode: "llmapi", base: llmapiBase, token, provider, model };
  }

  const { key, def } = requireCliDef(config && config._cliJson, provider);
  const baseURL = String(def.baseURL || def.baseUrl || "").trim().replace(/\/+$/, "");
  if (!baseURL) throw new Error(`provider ${key} has no baseURL in cli.json`);
  const apiKey = def.keyEnv ? String(process.env[def.keyEnv] || "") : "";
  if (!apiKey && !def.optionalKey) {
    throw new Error(`no API key for provider ${key} (${def.keyEnv})`);
  }
  return { mode: "direct", base: baseURL, token: apiKey, provider: key, model };
}

async function chatCompletion(target, system, user) {
  const headers = { "Content-Type": "application/json" };
  if (target.token) headers.Authorization = `Bearer ${target.token}`;
  const body = {
    model: target.model,
    messages: [
      { role: "system", content: system },
      { role: "user", content: user },
    ],
    temperature: 0,
    stream: false,
  };
  if (target.mode === "llmapi") body.provider = target.provider;
  // llmapi serves the OpenAI-compatible API under /v1 (same shape every other
  // llmapi consumer uses — provider-models.js, ollama-fallback.js); the bare
  // /chat/completions path 404s. Direct-provider cli.json baseURLs already
  // include their version segment (e.g. https://api.venice.ai/api/v1).
  const url =
    target.mode === "llmapi"
      ? `${target.base}/v1/chat/completions`
      : `${target.base}/chat/completions`;
  let res;
  try {
    res = await fetch(url, {
      method: "POST",
      headers,
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(normalizeTimeoutMs()),
    });
  } catch (err) {
    throw new Error(`LLM unreachable for TTS normalization: ${(err && err.message) || err}`);
  }
  const raw = await res.text();
  let parsed = null;
  try { parsed = raw ? JSON.parse(raw) : null; } catch (_err) { /* non-JSON body */ }
  if (!res.ok) {
    const msg = (parsed && parsed.error && parsed.error.message) || `HTTP ${res.status}`;
    throw new Error(`LLM normalization failed: ${msg}`);
  }
  const content =
    parsed && parsed.choices && parsed.choices[0] && parsed.choices[0].message
      ? parsed.choices[0].message.content
      : "";
  return String(content || "");
}

/** Strip markdown fences / wrapping quotes a model may add despite instructions. */
function cleanModelOutput(out) {
  let s = String(out || "").trim();
  s = s.replace(/^```[a-zA-Z]*\n?/, "").replace(/```\s*$/, "");
  s = s.trim();
  if (s.length >= 2 && ((s[0] === '"' && s.endsWith('"')) || (s[0] === "\u201c" && s.endsWith("\u201d")))) {
    s = s.slice(1, -1).trim();
  }
  return s;
}

/**
 * Guard against a hallucinated rewrite. A faithful spoken-form translation can
 * expand dense tokens a lot ("32768" → "thirty-two thousand seven hundred
 * sixty-eight"), so the length cap is generous — but a rewrite that is EMPTY,
 * wildly longer than the input, or still full of markdown structure is not a
 * translation, it is the model inventing content (incident 2026-12-27: a
 * two-sentence ```tts summary was spoken as a ~70-second invented reply — the
 * rewrite tripled the input, passed the old 3x cap, and invented shell
 * commands the summary never contained). Failure here throws; the caller
 * falls back to the un-normalized text, which is always safe to speak.
 */
function plausibleRewrite(input, output) {
  const out = String(output || '');
  if (!out.trim()) return false;
  const src = String(input || '');
  // Length: a faithful rewrite rarely exceeds ~1.5x; 2x + slack rejects
  // runaway expansions while leaving room for number/symbol-heavy prose.
  const limit = Math.max(src.length * 2 + 120, 400);
  if (out.length > limit) return false;
  // Structure: the spoken form is plain prose. Fenced code blocks and bold
  // markers in the OUTPUT (absent from the input) mean the model echoed or
  // invented markdown instead of translating — reject. (Inputs from both
  // callers are prose: the console ```tts fence body and Library Listen
  // chunks, which already have fenced code stripped.)
  if (/```/.test(out) && !/```/.test(src)) return false;
  if (/\*\*/.test(out) && !/\*\*/.test(src)) return false;
  return true;
}

// Small result cache: re-listening to the same document must not re-pay the
// LLM round-trip per chunk. Keyed by provider|model|text, capped, FIFO evict.
const resultCache = new Map();
const CACHE_MAX = 200;

/**
 * Normalize one speech chunk. Throws on any failure — the caller falls back.
 * @returns {{ normalized: string, provider: string, model: string, cached: boolean }}
 */
async function ttsNormalizeSpeechText(config, text) {
  const hub = config && typeof config.hub === "string" ? config.hub : "";
  const input = String(text || "");
  if (!input.trim()) throw new Error("normalization: empty text");
  if (input.length > MAX_TEXT_CHARS) throw new Error("normalization: text too long");
  const target = resolveLlmTarget(config);
  const cacheKey = `${target.provider}|${target.model}|${input}`;
  const hit = resultCache.get(cacheKey);
  if (hit) {
    logTtsDebugEvent(hub, "tts_normalize_cache_hit", {
      provider: target.provider,
      model: target.model,
      chars: input.length,
    });
    return { ...hit, cached: true };
  }

  const started = Date.now();
  const content = await chatCompletion(target, SYSTEM_PROMPT, input);
  const cleaned = cleanModelOutput(content);
  if (!plausibleRewrite(input, cleaned)) {
    throw new Error("LLM normalization returned an unusable rewrite");
  }
  logTtsDebugEvent(hub, "tts_normalize_timing", {
    provider: target.provider,
    model: target.model,
    duration_ms: Date.now() - started,
    chars_in: input.length,
    chars_out: cleaned.length,
  });
  const result = { normalized: cleaned, provider: target.provider, model: target.model };
  if (resultCache.size >= CACHE_MAX) {
    const oldest = resultCache.keys().next().value;
    resultCache.delete(oldest);
  }
  resultCache.set(cacheKey, result);
  return result;
}

module.exports = {
  SYSTEM_PROMPT,
  ttsNormalizeSpeechText,
  plausibleRewrite,
};