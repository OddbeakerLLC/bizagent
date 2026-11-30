const {
  providerEntries,
  resolveProviderName,
} = require("./cli-config");

/**
 * BeakerNet engine model-catalog proxy (hub dispatch 2026-11-30).
 *
 * The :8901 engine ships plug-and-play model selection (upstream commit
 * ce12d91): GET /v1/catalog lists selectable models with availability and
 * the currently-selected entry, and POST /v1/catalog/select synchronously
 * switches the serving model (load/rollback/VRAM eviction are handled
 * engine-side; a 27B cold load takes ~4-5 minutes).
 *
 * The console never talks to the engine directly — the browser cannot reach
 * the engine's loopback port, so both calls are proxied here (same pattern
 * as the STT/TTS proxies). No API key is involved (the engine is
 * key-optional and loopback-only).
 */

const CATALOG_TIMEOUT_MS = 10000;
/** Cold load of the 27B model takes ~4-5 min — the select timeout must be
 * generous. Configurable so tests (and impatient operators) can shorten it. */
const DEFAULT_SELECT_TIMEOUT_MS = 600000;

function selectTimeoutMs() {
  const raw = Number(process.env.BIZAGENT_BEAKERNET_SELECT_TIMEOUT_MS);
  if (Number.isFinite(raw) && raw >= 1000) return raw;
  return DEFAULT_SELECT_TIMEOUT_MS;
}

/** The cli.json provider entry for the BeakerNet engine (may be absent). */
function beakernetEntry(cliJson) {
  const entries = providerEntries(cliJson) || {};
  const key = resolveProviderName("beakernet", cliJson) || "beakernet";
  return entries[key] || entries.beakernet || null;
}

/**
 * Engine base URL (no /v1 suffix): BIZAGENT_BEAKERNET_URL wins, else the
 * cli.json beakernet entry's baseURL with a trailing /v1 stripped.
 */
function engineBaseUrl(cliJson) {
  const envUrl = String(process.env.BIZAGENT_BEAKERNET_URL || "")
    .trim()
    .replace(/\/+$/, "");
  if (envUrl) {
    if (!/^https?:\/\//i.test(envUrl)) {
      throw new Error("BIZAGENT_BEAKERNET_URL must be an http(s) URL");
    }
    return envUrl;
  }
  const entry = beakernetEntry(cliJson);
  const base = String((entry && (entry.baseURL || entry.baseUrl)) || "")
    .trim()
    .replace(/\/+$/, "")
    .replace(/\/v1$/i, "");
  if (!/^https?:\/\//i.test(base)) {
    throw new Error("no BeakerNet engine URL (cli.json beakernet baseURL or BIZAGENT_BEAKERNET_URL)");
  }
  return base;
}

async function fetchJson(url, init, timeoutMs) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    let res;
    try {
      res = await fetch(url, { ...init, signal: controller.signal });
    } catch (err) {
      // Network failure or timeout — classified so the route can answer 502
      // with a retryable flag instead of a bare 500.
      const e = err && err.name === "AbortError"
        ? new Error(`engine did not respond within ${Math.round(timeoutMs / 1000)} s`)
        : new Error(`engine unreachable: ${(err && err.message) || err}`);
      e.code = "engine_unreachable";
      e.status = 502;
      throw e;
    }
    let body = null;
    try {
      body = await res.json();
    } catch (_err) {
      body = null; // non-JSON error body — handled by the status mapping
    }
    return { status: res.status, body };
  } finally {
    clearTimeout(timer);
  }
}

/**
 * GET /v1/catalog — the full model catalog
 * ({object:"list", selected, data:[{id, display_name, description, backend,
 * vram_gib, context_default, context_max, caveats[], size_bytes, available,
 * loaded, selected}]}). Throws on unreachable/timeout/non-200.
 */
async function fetchBeakernetCatalog(opts = {}) {
  const base = engineBaseUrl(opts.cliJson);
  const { status, body } = await fetchJson(
    `${base}/v1/catalog`,
    { method: "GET", headers: { Accept: "application/json" } },
    CATALOG_TIMEOUT_MS,
  );
  if (status !== 200 || !body || !Array.isArray(body.data)) {
    const err = new Error(
      (body && body.error) || `catalog unavailable (HTTP ${status})`,
    );
    err.status = status;
    err.code = "catalog_unavailable";
    throw err;
  }
  return body;
}

/** Pull a valid-id list out of an engine error body, whatever shape it uses. */
function validIdsFrom(body) {
  const b = body || {};
  const candidate =
    b.valid_ids || b.valid_models || b.valid || b.models || b.available_ids;
  if (Array.isArray(candidate)) {
    return candidate.map((v) => String(v)).filter(Boolean);
  }
  return [];
}

/**
 * POST /v1/catalog/select — synchronous switch; resolves only once the new
 * model is serving. Engine error contract (hub dispatch 2026-11-30):
 * 404 model_not_found (body lists valid ids), 409 pack missing on disk,
 * 503 failed-after-rollback (the previous model is still serving — retryable).
 * Throws an error carrying .status / .code / .body for the route to map.
 */
async function selectBeakernetModel(opts = {}) {
  const base = engineBaseUrl(opts.cliJson);
  const id = String(opts.id || "").trim();
  if (!id) {
    const err = new Error("model id is required");
    err.status = 400;
    err.code = "bad_request";
    throw err;
  }
  const { status, body } = await fetchJson(
    `${base}/v1/catalog/select`,
    {
      method: "POST",
      headers: { "Content-Type": "application/json", Accept: "application/json" },
      body: JSON.stringify({ id }),
    },
    selectTimeoutMs(),
  );
  if (status === 200 && body && body.ok !== false) return body;
  const err = new Error(
    (body && body.error) || `engine rejected the switch (HTTP ${status})`,
  );
  err.status = status;
  err.body = body || null;
  if (status === 404) err.code = "model_not_found";
  else if (status === 409) err.code = "pack_missing";
  else if (status === 503) err.code = "failed_after_rollback";
  else err.code = (body && body.code) || "select_failed";
  throw err;
}

module.exports = {
  CATALOG_TIMEOUT_MS,
  DEFAULT_SELECT_TIMEOUT_MS,
  engineBaseUrl,
  fetchBeakernetCatalog,
  selectTimeoutMs,
  selectBeakernetModel,
  validIdsFrom,
};
