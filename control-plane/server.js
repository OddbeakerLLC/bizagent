const fs = require("fs");
const http = require("http");
const https = require("https");
const os = require("os");
const path = require("path");
const { execFileSync } = require("child_process");

// Lazy WS (installed as dep for feed server). Fallback if missing is graceful (SSE path remains).
let WebSocket;
try { WebSocket = require("ws"); } catch (_) { WebSocket = null; }

// --- WebSocket feeds (preferred over SSE). Subscribe model with per-session scoping. ---
// OSS single-operator: full visibility for any valid session.
const wsAgentsClients = new Set(); // Set<WebSocket>
const wsConvClients = new Map(); // convId -> Set<WebSocket>
const wsClientMeta = new WeakMap(); // ws -> { username, subscribed: Set<string> }

function getClientMeta(ws) {
  let m = wsClientMeta.get(ws);
  if (!m) { m = { username: null, subscribed: new Set() }; wsClientMeta.set(ws, m); }
  return m;
}

function addWsAgentsClient(ws) { wsAgentsClients.add(ws); }
function removeWsAgentsClient(ws) { wsAgentsClients.delete(ws); }

function addWsConvClient(id, ws) {
  if (!wsConvClients.has(id)) wsConvClients.set(id, new Set());
  wsConvClients.get(id).add(ws);
}
function removeWsConvClient(id, ws) {
  const s = wsConvClients.get(id);
  if (!s) return;
  s.delete(ws);
  if (s.size === 0) wsConvClients.delete(id);
}

function wsSend(ws, obj) {
  try { if (ws && ws.readyState === 1) ws.send(JSON.stringify(obj)); } catch (_) {}
}

function wsBroadcastAgents(snapshot) {
  for (const ws of wsAgentsClients) {
    // OSS: any authenticated session sees full board.
    wsSend(ws, { feed: 'agents', snapshot });
  }
}

function wsBroadcastConv(id, conv) {
  const set = wsConvClients.get(id);
  if (!set || set.size === 0) return;
  for (const ws of set) {
    // Conversation visibility: any valid session may subscribe to any existing conv (OSS sole-op).
    wsSend(ws, { feed: `conversation:${id}`, id, conv });
  }
}
const {
  agentsFromRegistry,
  envForcesConcurrencyOff,
  loadHubEnv,
  loadRegistry,
  loadRuntimeConfig,
  readJson,
  refreshRuntimeConfig,
  resolveAllowConcurrency,
  updateAgentConfig,
  writeRegistry,
} = require("./lib/config");
const {
  createSession,
  destroySession,
  getSession,
  hasAuth,
  initAuth,
  normalizeUsername,
  parseCookies,
  verifyLogin,
} = require("./lib/auth");
const {
  activeConversationFile,
  appendMessage,
  conversationNameFromContent,
  createConversation,
  clearCrossChatAlerts,
  deleteConversation,
  ensureGeneralConversation,
  getConversation,
  listConversations,
  listCrossChatAlerts,
  readUserInboxMessages,
  setActiveConversation,
  shouldStartNewConversation,
  STATUS_ERROR_KIND,
  updateConversationProducts,
  writeHubInboxMessage,
} = require("./lib/conversations");
const { openRoom, closeRoom } = require("./lib/rooms");
const {
  clearDispatchState,
  dispatchPendingAgents,
  drainHubTurnSafety,
  forceClearStaleLock,
  isAgentActive,
  listHeldProviderQueues,
  listProviderQueueBackoffs,
  listRepeatLoopHolds,
  maxRateLimitCooldownRemaining,
  quarantinedMailSummary,
  readRecentErrors,
  readRepeatLoopState,
  recentErrorTtlSecs,
  resolveQuarantinedMail,
  resolveRepeatLoop,
  resumeProviderQueue,
  runAgentNow,
  staleLockList,
  stopAgentTurn,
  turnAgeSecs,
  turnTimeoutSecs,
  watchdogSweep,
} = require("./lib/dispatcher");
const {
  registerCrashHandlers,
  runRecoverySweep,
  runStartupRecovery,
} = require("./lib/startup-recovery");
const preflight = require("./lib/preflight");
const incidentDigest = require("./lib/incident-digest");
const {
  listCompanyFiles,
  parseMultipart,
  readRequestBuffer,
  writeCompanyFile,
  MAX_UPLOAD_BYTES,
} = require("./lib/company-files");
const {
  contentTypeForExt,
  ensureLibrary,
  extOf,
  getLibraryBrowseFile,
  getLibraryEntry,
  getLibraryRepoTree,
  listLibrary,
  listLibraryRepos,
  resolveBrowseFile,
  resolveLibraryFile,
  MAX_BYTES: LIBRARY_MAX_BYTES,
} = require("./lib/library");
const {
  writeUpload,
  assertAllowedAttachmentPath,
  MAX_UPLOAD_BYTES: UPLOAD_MAX_BYTES,
} = require("./lib/uploads");
const {
  assertAgentSlug,
  assertFormId,
  sanitizeFields,
  saveFormResponse,
  sweepExpiredFormResponses,
} = require("./lib/forms");
const {
  conversationIdsFromSafetyResults,
  setOnConversationMutated,
} = require("./lib/hub-turn-safety");
const { ensureHubRuntimePrompt, mailMeta } = require("./lib/hub-memory");
const {
  ttsHealth,
  ttsSynthesize,
  ttsFetchAudio,
  rewriteAudioUrl,
} = require("./lib/tts-proxy");
const { sttHealth, sttTranscribe } = require("./lib/stt-proxy");
const sttDictionary = require("./lib/stt-dictionary");
const { ttsNormalizeSpeechText } = require("./lib/tts-normalize");
const { ttsSummarizeForSpeech, summarizerUrl } = require("./lib/tts-summarize");
const { agentMailStatus, routeOutboxes, writeOutboxMessage } = require("./lib/mail");
const enterpriseClient = require("./lib/enterprise-server-client");
const { getProfile, setProfile } = require("./lib/profile");
const health = require("./lib/health");
const safeMode = require("./lib/safe-mode");
const logCaps = require("./lib/log-caps");
const ollamaFallback = require("./lib/ollama-fallback");
const { logEvent, logHubTurn, logError, appendLog } = require("./lib/log");
const {
  clearThinking,
  getThinking,
  readThinking,
} = require("./lib/thinking");
const { streamThinkingLogs } = require("./lib/thinking-logs");
const { renderPlantUml } = require("./lib/plantuml");

const PUBLIC_DIR = path.join(__dirname, "public");

// --- SSE broadcaster (event-driven UI, replaces 2s polling) ---
const stateClients = new Set();
const convClients = new Map(); // id -> Set(res)

function addStateClient(res) {
  stateClients.add(res);
}
function removeStateClient(res) {
  stateClients.delete(res);
}
function broadcastState(data) {
  const payload = `data: ${JSON.stringify(data)}\n\n`;
  for (const c of stateClients) {
    try { c.write(payload); } catch (_) { /* client gone */ }
  }
}

function addConvClient(id, res) {
  if (!convClients.has(id)) convClients.set(id, new Set());
  convClients.get(id).add(res);
}
function removeConvClient(id, res) {
  const s = convClients.get(id);
  if (!s) return;
  s.delete(res);
  if (s.size === 0) convClients.delete(id);
}
function broadcastConv(id, conv) {
  const s = convClients.get(id);
  if (!s || s.size === 0) return;
  const payload = `data: ${JSON.stringify({ id, conv })}\n\n`;
  for (const c of s) {
    try { c.write(payload); } catch (_) { /* client gone */ }
  }
}

function send(res, status, body, headers = {}) {
  const payload = typeof body === "string" ? body : JSON.stringify(body);
  res.writeHead(status, {
    "Content-Type":
      typeof body === "string" ? "text/plain" : "application/json",
    ...headers,
  });
  res.end(payload);
}

function parseBody(req) {
  return new Promise((resolve, reject) => {
    let data = "";
    req.on("data", (chunk) => {
      data += chunk;
      if (data.length > 1024 * 1024) {
        reject(new Error("request body too large"));
        req.destroy();
      }
    });
    req.on("end", () => {
      try {
        resolve(data ? JSON.parse(data) : {});
      } catch (err) {
        reject(err);
      }
    });
  });
}

function serveStatic(req, res) {
  const urlPath = req.url === "/" ? "/index.html" : req.url.split("?")[0];
  const file = path.normalize(path.join(PUBLIC_DIR, urlPath));
  if (!file.startsWith(PUBLIC_DIR) || !fs.existsSync(file)) return false;
  const ext = path.extname(file);
  const types = {
    ".html": "text/html",
    ".css": "text/css",
    ".js": "application/javascript",
    ".json": "application/json",
    ".png": "image/png",
  };
  let contentType = types[ext] || "application/octet-stream";
  if (file.endsWith("manifest.json")) contentType = "application/manifest+json";
  if (file.endsWith("sw.js")) contentType = "text/javascript";
  // HTML entrypoints: no-store so cache-bust query on css/js is always seen.
  // Assets: short no-cache revalidate (ETag-less stream; browsers revalidate).
  const cacheControl =
    ext === ".html"
      ? "no-store"
      : "no-cache, must-revalidate";
  res.writeHead(200, {
    "Content-Type": contentType,
    "Cache-Control": cacheControl,
  });
  fs.createReadStream(file).pipe(res);
  return true;
}

function requireAuth(config, req, res) {
  if (!hasAuth(config.hub)) {
    send(res, 401, { error: "setup required" });
    return false;
  }
  const cookies = parseCookies(req.headers.cookie);
  const sessionId = cookies.bizagent_session;
  const session = getSession(config.hub, sessionId);
  if (!session) {
    send(res, 401, { error: "login required" });
    return false;
  }
  req.session = { id: sessionId, ...session };
  return true;
}

const { providerEntries, resolveProviderName, getRuntimeDef } = require("./lib/cli-config");
const { listProviderModels, providerHasApiKey } = require("./lib/provider-models");
const {
  fetchBeakernetCatalog,
  selectBeakernetModel,
  validIdsFrom,
} = require("./lib/catalog-proxy");

function listCliNames(cliJson) {
  return Object.keys(providerEntries(cliJson));
}

/** True when bizagent-agent runtime launcher exists (or absolute/PATH override). */
function isCliInstalled(executable, hub) {
  const exe = String(executable || "").trim();
  if (!exe) return false;
  if (exe.includes("/") || exe.includes("\\")) {
    const candidates = [];
    if (path.isAbsolute(exe)) candidates.push(exe);
    else {
      if (hub) candidates.push(path.join(hub, exe));
      candidates.push(path.resolve(exe));
    }
    for (const c of candidates) {
      try {
        fs.accessSync(c, fs.constants.X_OK);
        return true;
      } catch (_err) {
        /* try next */
      }
    }
    return false;
  }
  try {
    execFileSync("which", [exe], { stdio: "ignore" });
    return true;
  } catch (_err) {
    return false;
  }
}

// Models for the selection dialog come from each provider's `models` array in
// cli.json. Optional registry override: settings.models.by_cli[name] (legacy name).
function modelsFromCliEntry(entry) {
  if (!entry || typeof entry !== "object") return [];
  if (!Array.isArray(entry.models)) return [];
  return entry.models.map(String).filter((m) => m.length > 0);
}

function buildCliModelsPayload(config) {
  const cliJson = config._cliJson || {};
  const providers = providerEntries(cliJson);
  const allNames = Object.keys(providers);
  const runtime = getRuntimeDef(cliJson);
  const runtimeOk = isCliInstalled(runtime.executable, config.hub);

  // Key-gated picker: only providers with a saved API key (plus keyless /
  // optional-key providers like Ollama). An agent's currently configured
  // provider stays editable because the UI unshifts the saved selection
  // into the dropdown.
  const keep = new Set();
  if (runtimeOk) {
    for (const name of allNames) {
      if (providerHasApiKey(config.hub, providers[name])) keep.add(name);
    }
  }
  const hubAgent =
    (config.registry &&
      config.registry.settings &&
      config.registry.settings.hub_agent) ||
    {};
  const hubProv =
    hubAgent.provider || hubAgent.cliName || hubAgent.cli || "";
  const configured = [];
  if (hubProv) {
    configured.push(resolveProviderName(String(hubProv), cliJson) || String(hubProv));
  }
  for (const product of (config.registry && config.registry.products) || []) {
    const n = product && (product.provider || product.cliName || product.cli);
    if (n) {
      configured.push(resolveProviderName(String(n), cliJson) || String(n));
    }
  }
  // Runtime missing: keep the dialog usable with configured providers.
  if (!runtimeOk) {
    for (const n of configured) keep.add(n);
  }

  const clis = allNames.filter((n) => keep.has(n));
  // If runtime missing, still list configured providers so UI isn't empty.
  if (clis.length === 0) {
    for (const n of keep) {
      if (allNames.includes(n) || providers[n]) clis.push(n);
    }
  }

  const registry = config.registry || {};
  const modelsConfig = (registry.settings && registry.settings.models) || {};
  const byCli =
    modelsConfig.by_cli && typeof modelsConfig.by_cli === "object"
      ? modelsConfig.by_cli
      : modelsConfig.by_provider && typeof modelsConfig.by_provider === "object"
        ? modelsConfig.by_provider
        : {};

  const cliModels = {};
  const labels = {};
  // Static curated lists ship for every known provider (UI fallback), even
  // ones key-gated out of the dropdown above.
  for (const name of allNames) {
    const entry = providers[name] || cliJson[name] || {};
    labels[name] = entry.label || name;
    if (Array.isArray(byCli[name]) && byCli[name].length > 0) {
      cliModels[name] = byCli[name].map(String);
    } else {
      cliModels[name] = modelsFromCliEntry(entry);
    }
  }

  const flat = new Set();
  for (const list of Object.values(cliModels)) {
    list.forEach((m) => flat.add(m));
  }

  return {
    // Backward-compatible field names (UI historically said "CLI").
    clis,
    providers: clis,
    models: [...flat],
    cliModels,
    providerModels: cliModels,
    labels,
    defaultModel: modelsConfig.agent_default || "",
    runtime: runtime.executable,
  };
}

function hubAgentEntry(registry) {
  const hub = registry.hub || {};
  const hubAgent = (registry.settings && registry.settings.hub_agent) || {};
  const rawName = hub.name || "BizAgent";
  // Brand the hub product line: registry often has lowercase "bizagent".
  const productName =
    String(rawName).toLowerCase() === "bizagent" ? "BizAgent" : rawName;
  // Match product agents: primary "Agent …", secondary product/system name.
  // agent_name overrides when set (e.g. interview confirmed a custom hub label).
  const agentName = hub.agent_name || "Agent PTL";
  const provider =
    hubAgent.provider || hubAgent.cliName || hubAgent.cli || "";
  return {
    slug: "hub",
    name: productName,
    agentName,
    model: hubAgent.model || "",
    provider,
    cliName: provider,
    projects: [],
  };
}

function currentState(config, session) {
  const hubCli = config.hubProvider || config.hubCliName || "";
  const hubModel = config.hubModel || "";
  const agentDefault = config.agentDefaultModel || "";

  let agents = agentMailStatus(config.hub, [
    hubAgentEntry(config.registry),
    ...agentsFromRegistry(config.registry, config.hub),
  ]).map((agent) => {
    const isHub = agent.slug === "hub";
    // Display effective launch values. Products inherit agent_default only —
    // never hub model (that is not what product launches use). When neither
    // product model nor agent_default is set, show "(unset)" so the roster
    // never claims a model that will not actually run.
    const provider = agent.provider || agent.cliName || hubCli || "";
    let model = agent.model || (isHub ? hubModel : agentDefault) || "";
    if (!model && !isHub) model = "(unset)";
    return {
      ...agent,
      provider,
      cliName: provider,
      model,
      projects: Array.isArray(agent.projects) ? agent.projects : [],
      active: isAgentActive(config.hub, agent.slug, config.lockLeaseSecs),
      // Turn age for the agent lights (2026-11-21 incident review):
      // "running 52m — auto-stop at 45m" needs the live lock age.
      turn_age_secs: isAgentActive(config.hub, agent.slug, config.lockLeaseSecs)
        ? turnAgeSecs(config.hub, agent.slug)
        : 0,
    };
  });
  // OSS sole-op: full board.
  return { agents, org: config.registry.org || "" };
}

function getAgentDetail(hub, slug) {
  const agentDir = path.join(hub, "agents", slug);
  const inboxDir = path.join(agentDir, "inbox");
  const archiveDir = path.join(inboxDir, "archive");
  const journalDir = path.join(agentDir, ".agent", "journal");

  let inbox = 0;
  try {
    inbox = fs.readdirSync(inboxDir).filter((f) => f.endsWith(".md")).length;
  } catch (_) {}

  let lastDispatched = null;
  try {
    let maxMs = 0;
    for (const f of fs.readdirSync(archiveDir)) {
      try {
        const ms = fs.statSync(path.join(archiveDir, f)).mtimeMs;
        if (ms > maxMs) maxMs = ms;
      } catch (_) {}
    }
    if (maxMs > 0) lastDispatched = maxMs;
  } catch (_) {}

  let journal = null;
  try {
    const today = require("./lib/local-time").localDateString();
    let journalPath = path.join(journalDir, `${today}.md`);
    if (!fs.existsSync(journalPath)) {
      const files = fs
        .readdirSync(journalDir)
        .filter((f) => f.endsWith(".md"))
        .sort();
      journalPath =
        files.length > 0
          ? path.join(journalDir, files[files.length - 1])
          : null;
    }
    if (journalPath) {
      const lines = fs.readFileSync(journalPath, "utf8").split("\n");
      let start = 0;
      if (lines[0] && lines[0].trim() === "---") {
        const close = lines.findIndex((l, i) => i > 0 && l.trim() === "---");
        if (close > 0) start = close + 1;
      }
      const line = lines.slice(start).find((l) => l.trim() !== "");
      if (line) journal = line.trim();
    }
  } catch (_) {}

  return { inbox, lastDispatched, journal };
}

function syncUserInbox(config) {
  // Returns numeric relayed count. Also push the specific convs that were relayed
  // (prefer updated conv id over only the active file).
  const inbox = path.join(config.hub, 'user', 'inbox');
  let preIds = [];
  try {
    preIds = fs.readdirSync(inbox)
      .filter((f) => f.endsWith('.md'))
      .map((f) => {
        try {
          // Format-aware (mailMeta): v2 mail keeps the conversation id in the
          // route-time sidecar, legacy mail in the frontmatter.
          const p = path.join(inbox, f);
          const t = fs.readFileSync(p, 'utf8');
          return mailMeta(config.hub, p, t).conversationId || null;
        } catch (_) { return null; }
      })
      .filter(Boolean);
  } catch (_) {}
  const result = readUserInboxMessages(config.hub);
  const count = typeof result === 'number' ? result : Number((result && result.relayed) || 0);
  const relayedIds = typeof result === 'number' ? [] : ((result && result.ids) || []);
  const ids = [...new Set([...preIds, ...relayedIds])];
  for (const id of ids) {
    try { pushConv(config, id); } catch (_) {}
  }
  // Also keep active-conv push as a belt-and-suspenders (harmless if already pushed).
  if (count > 0) { try { pushActiveConv(config); } catch (_) {} }
  return count;
}

// Last pushed conversation.updated_at per id — belt-and-suspenders when EXIT-hook
// child process mutates disk without access to this process's WS/SSE client sets.
const lastPushedConvStamp = new Map();

function rememberPushedConv(id, conv) {
  if (id && conv && conv.updated_at) lastPushedConvStamp.set(id, conv.updated_at);
}

// Broadcast helpers used after mutations to push to SSE + WS clients.
function pushState(config) {
  try {
    // OSS sole-op: full board.
    const snap = currentState(config, null);
    broadcastState(snap);
    wsBroadcastAgents(snap);
  } catch (_) {}
}

function pushActiveConv(config) {
  try {
    const active = readJson(activeConversationFile(config.hub), null);
    if (active && active.id) {
      const conv = getConversation(config.hub, active.id);
      if (conv) {
        broadcastConv(active.id, conv);
        wsBroadcastConv(active.id, conv);
        rememberPushedConv(active.id, conv);
      }
    }
  } catch (_) {}
}

// Push a specific conversation (preferred when we know exactly which one mutated).
function pushConv(config, id) {
  if (!id) return;
  try {
    const conv = getConversation(config.hub, id);
    if (conv) {
      broadcastConv(id, conv);
      wsBroadcastConv(id, conv);
      rememberPushedConv(id, conv);
    }
  } catch (_) {}
}

/**
 * If any subscribed (or active) conversation file advanced its updated_at since
 * the last push, broadcast it. Covers hub-turn mutations done in a separate
 * Node process (shell EXIT trap) that cannot see wsConvClients / SSE sets.
 */
function pushConversationsChangedOnDisk(config) {
  const liveIds = [...wsConvClients.keys(), ...convClients.keys()];
  const ids = new Set(liveIds);
  try {
    const active = readJson(activeConversationFile(config.hub), null);
    if (active && active.id) ids.add(active.id);
  } catch (_) {}
  // Keep last-viewed stamp fresh while a browser is subscribed (SSE/WS).
  // Without this, ACTIVE 30s presence expires and delayed agent completions
  // lose conversation_id (UI no longer polls every 2s).
  for (const id of new Set(liveIds)) {
    try { setActiveConversation(config.hub, id); } catch (_) {}
  }
  let pushed = 0;
  for (const id of ids) {
    try {
      const conv = getConversation(config.hub, id);
      if (!conv) continue;
      const stamp = conv.updated_at || '';
      if (lastPushedConvStamp.get(id) === stamp) continue;
      broadcastConv(id, conv);
      wsBroadcastConv(id, conv);
      rememberPushedConv(id, conv);
      pushed += 1;
    } catch (_) {}
  }
  return pushed;
}

async function handleApi(config, req, res) {
  // Pick up registry.json and cli.json edits (agents, dispatch, hub_agent.cliName)
  // without requiring a control-plane restart. Legacy .cli is name-only migration.
  refreshRuntimeConfig(config);
  const url = new URL(req.url, `http://${req.headers.host}`);

  // Local helpers for post-mutation push (event-driven UI)
  const didChangeState = () => { try { pushState(config); } catch (_) {} };
  const didChangeActiveConv = () => { try { pushActiveConv(config); } catch (_) {} };

  // --- Health (public, no auth): drives the console banner + external monitors. ---
  // H2 (2026-11-15 review): unauthenticated callers get a minimal payload
  // ({ok, level, safe_mode, ts}) and never trigger an inline re-check;
  // operational detail (recent_errors, holds, per-check output) requires auth.
  // The console banner fetch is authenticated (session cookie), so it still
  // gets the full payload.
  if (url.pathname === "/api/health" && req.method === "GET") {
    const authedSession = hasAuth(config.hub)
      ? getSession(config.hub, parseCookies(req.headers.cookie).bizagent_session)
      : null;
    const file = path.join(config.hub, "logs", "health.json");
    let report = null;
    try {
      const raw = JSON.parse(fs.readFileSync(file, "utf8"));
      // Fresh enough (2 min) → serve as-is; else re-check inline (cheap, authed only).
      if (raw && raw.ts && Date.now() - Date.parse(raw.ts) < 2 * 60 * 1000) report = raw;
    } catch (_err) { /* absent/corrupt */ }
    if (!report && authedSession) {
      try { report = health.runHealthCheck(config.hub, { mitigate: false }); } catch (_err) { report = null; }
    }
    const base = {
      ok: report ? report.level === "ok" : false,
      level: report ? report.level : "unknown",
      safe_mode: safeMode.isSafeMode(config.hub),
      ts: report ? report.ts : new Date().toISOString(),
    };
    if (!authedSession) return send(res, 200, base);
    return send(res, 200, {
      ...base,
      provider_fallback_active: ollamaFallback.isFallbackActive(config.hub),
      checks: report ? report.checks : [],
      // Operator request (2026-10-21): the banner also shows recent
      // connection / rate-limit / provider errors and the fleet cooldown.
      // TTL is configurable (2026-10-23): settings.dispatch.recent_error_ttl_secs.
      recent_errors: readRecentErrors(config.hub, recentErrorTtlSecs(config.registry) * 1000),
      // Max across per-provider cooldown files (2026-10-22) so the banner
      // shows while any provider bucket is paused.
      rate_limit_cooldown_secs: maxRateLimitCooldownRemaining(config.hub),
      // Held provider queues (2026-11-14): the banner shows "held — N
      // launches skipped" with a one-click Resume per held provider. Expired
      // holds (cooldown elapsed) are auto-resumed inside this call so the
      // banner clears itself.
      provider_queue_holds: listHeldProviderQueues(config.hub, config.registry),
      // Provider backoffs (2026-11-28 freeze review): a provider climbing the
      // failure ladder gates dispatch silently — the hub sat ~15 min with
      // queued operator mail and no signal. Surface backoff state next to the
      // holds so the banner can show "backing off, Ns remaining".
      provider_queue_backoffs: listProviderQueueBackoffs(config.hub, config.registry),
      // Incident-driven resilience (2026-11-21): actionable cards data.
      turn_timeout_secs: turnTimeoutSecs(config.registry),
      stale_locks: staleLockList(config.hub),
      quarantined_mail: quarantinedMailSummary(config.hub),
      repeat_loop_holds: listRepeatLoopHolds(config.hub),
      incident_digest: incidentDigest.weeklyIncidentDigest(config.hub),
    });
  }

  if (url.pathname === "/api/setup" && req.method === "POST") {
    const already = hasAuth(config.hub);
    if (already) return send(res, 409, { error: "auth already initialized" });
    const body = await parseBody(req);
    initAuth(config.hub, body.username, body.password);
    return send(res, 200, { ok: true });
  }

  if (url.pathname === "/api/login" && req.method === "POST") {
    const body = await parseBody(req);
    if (!verifyLogin(config.hub, body.username, body.password))
      return send(res, 401, { error: "invalid login" });
    const sessionId = createSession(config.hub, normalizeUsername(body.username));
    return send(
      res,
      200,
      { ok: true },
      {
        "Set-Cookie": `bizagent_session=${sessionId}; HttpOnly; SameSite=Lax; Path=/`,
      },
    );
  }

  if (!requireAuth(config, req, res)) return null;

  // Boot safe-mode: only login + banner + health JSON + chat get through;
  // everything else is refused with the health payload so the UI can block
  // with a banner. Method-aware: chat reads/posts pass, destructive routes
  // (uploads, settings, DELETE conversations, streams) stay blocked.
  if (safeMode.isSafeMode(config.hub) && !safeMode.routeAllowedInSafeMode(url.pathname, req.method)) {
    return send(res, 503, {
      error: "hub in safe mode (health emergency) — only login, health, and chat are served",
      safe_mode: true,
      level: "emergency",
      provider_fallback_active: ollamaFallback.isFallbackActive(config.hub),
    });
  }

  if (url.pathname === "/api/logout" && req.method === "POST") {
    if (req.session && req.session.id) {
      destroySession(config.hub, req.session.id);
    }
    return send(
      res,
      200,
      { ok: true },
      {
        "Set-Cookie":
          "bizagent_session=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0",
      },
    );
  }

  if (url.pathname === "/api/state" && req.method === "GET") {
    // Silent poll — still supported for initial load / fallback.
    return send(res, 200, currentState(config, req.session));
  }

  if (url.pathname === "/api/connect-info" && req.method === "GET") {
    // LAN-reachable base URL for the "Connect phone" QR code.
    return send(res, 200, connectInfo(config));
  }

  if (url.pathname === "/api/state/stream" && req.method === "GET") {
    // SSE push for agent state / lights. Replaces 2s poll.
    res.writeHead(200, {
      "Content-Type": "text/event-stream",
      "Cache-Control": "no-cache",
      Connection: "keep-alive",
    });
    // send a snapshot immediately
    try { res.write(`data: ${JSON.stringify(currentState(config))}\n\n`); } catch (_) {}
    addStateClient(res);
    req.on("close", () => removeStateClient(res));
    return null; // keep open
  }

  // --- Live "thinking" log (streams an in-flight turn's dispatch stdout) ---
  if (url.pathname === "/api/thinking/stream" && req.method === "GET") {
    const convId = (url.searchParams.get("conv") || "").trim();
    // Chat stream is hub-only (2026-10-12 operator report): agent thinking must
    // never render as a chat thinking bubble. Pinned strictly to the hub slug
    // entry — no latest-slug fallback. Agent logs stream in the fleet thinking
    // viewer (/api/logs/stream), never here.
    const thinking = convId
      ? getThinking(config.hub, convId, "hub")
      : null;
    res.writeHead(200, {
      "Content-Type": "text/event-stream",
      "Cache-Control": "no-cache",
      Connection: "keep-alive",
    });
    const sendEvent = (obj) => {
      try { res.write(`data: ${JSON.stringify(obj)}\n\n`); } catch (_err) { /* client gone */ }
    };
    if (!thinking || !thinking.logFile) {
      sendEvent({ done: true });
      try { res.end(); } catch (_err) { /* ignore */ }
      return null;
    }
    const { slug, logFile } = thinking;
    // Start at the turn boundary so only the current turn's output is shown.
    // Guard against a stale entry (missing/invalid logByteOffset): never replay
    // prior-turn output — fall back to the current end of the log instead.
    let offset = Number(thinking.logByteOffset);
    if (!Number.isFinite(offset) || offset < 0) {
      offset = fs.existsSync(logFile) ? fs.statSync(logFile).size : 0;
    }
    const sendTail = () => {
      try {
        if (!fs.existsSync(logFile)) return;
        const stat = fs.statSync(logFile);
        if (stat.size > offset) {
          const length = stat.size - offset;
          const buffer = Buffer.alloc(length);
          const fd = fs.openSync(logFile, "r");
          fs.readSync(fd, buffer, 0, length, offset);
          fs.closeSync(fd);
          offset = stat.size;
          const text = buffer.toString("utf8");
          if (text) sendEvent({ text });
        }
      } catch (_err) { /* ignore */ }
    };
    sendTail();
    // Stream stays open while the process is alive (pid-based), not while the
    // lease is unexpired. Silent-but-alive → explicit stall line, not blank.
    let lastChange = Date.now();
    let lastStall = 0;
    const STALL_MS = 15000;
    const iv = setInterval(() => {
      if (!isAgentActive(config.hub, slug, config.lockLeaseSecs)) {
        clearInterval(iv);
        // Clear only this stream's slug — sibling slug entries for the same
        // conversation (e.g. a delegated agent still running) must survive.
        clearThinking(config.hub, convId, slug);
        sendEvent({ done: true });
        try { res.end(); } catch (_err) { /* ignore */ }
        return;
      }
      const before = offset;
      sendTail();
      if (offset > before) {
        lastChange = Date.now();
      } else if (Date.now() - lastChange >= STALL_MS && Date.now() - lastStall >= 10000) {
        lastStall = Date.now();
        sendEvent({ stall: true, silent_for: Math.round((Date.now() - lastChange) / 1000) });
      }
    }, 500);
    req.on("close", () => clearInterval(iv));
    return null;
  }

  // --- Hard-stop an in-flight turn (operator pressed Escape) ---
  if (url.pathname === "/api/thinking/stop" && req.method === "POST") {
    const body = await parseBody(req);
    const convId = (body.conversationId || "").trim();
    // Hub entry first; legacy agent-bound entries (pre-2026-10-12) still stop
    // via the latest-slug fallback. New agent turns are never recorded, so the
    // fallback only matters for residue, which pruneThinking ages out.
    const thinking = convId
      ? (getThinking(config.hub, convId, "hub") || getThinking(config.hub, convId))
      : null;
    // Prefer thinking.slug; if the thinking entry is missing/stale, still stop
    // whatever is actually running (hub first, else any active product agent
    // bound to this conversation is handled via agent light — Escape targets hub).
    let slug = thinking && thinking.slug ? thinking.slug : "";
    if (!slug) {
      if (isAgentActive(config.hub, "hub", config.lockLeaseSecs)) slug = "hub";
    }
    let killed = false;
    if (slug) {
      try {
        killed = !!(await stopAgentTurn(config.hub, slug, { quarantineInbox: true }));
      } catch (_err) {
        killed = false;
      }
    }
    if (convId) {
      // Clear only the stopped slug — never wipe sibling slug entries.
      if (slug) clearThinking(config.hub, convId, slug);
      try {
        appendMessage(
          config.hub,
          convId,
          "status",
          slug
            ? `Stopped by operator (Escape${slug !== "hub" ? `: ${slug}` : ""}).`
            : "Stopped by operator (Escape) — no in-flight turn found.",
          { kind: STATUS_ERROR_KIND },
        );
      } catch (_err) { /* ignore */ }
      try { pushConv(config, convId); } catch (_err) { /* ignore */ }
    }
    didChangeState();
    return send(res, 200, { ok: true, killed, slug: slug || null });
  }

  // --- Fleet thinking logs (dispatch-*.log only; live-tail like viewlog all, stdout) ---
  if (url.pathname === "/api/logs/stream" && req.method === "GET") {
    return streamThinkingLogs(config.hub, req, res, url.searchParams.get("filter"), url.searchParams.get("backfill"));
  }

  // --- Hard-stop a specific agent turn (click running status light) ---
  const agentStopMatch = url.pathname.match(/^\/api\/agent\/([^/]+)\/stop$/);
  if (agentStopMatch && req.method === "POST") {
    const slug = decodeURIComponent(agentStopMatch[1] || "").trim();
    if (!slug) return send(res, 400, { error: "missing agent slug" });
    let killed = false;
    try {
      killed = !!(await stopAgentTurn(config.hub, slug, { quarantineInbox: true }));
    } catch (_err) {
      killed = false;
    }
    // Status line: prefer active conversation; also clear any thinking entry for this slug.
    try {
      const active = readJson(activeConversationFile(config.hub), null);
      let convId = active && active.id;
      // If thinking is recorded under a different conv for this slug, clear it too.
      try {
        const all = readThinking(config.hub);
        for (const [cid, entry] of Object.entries(all || {})) {
          // entry: per-slug map { [slug]: {...} } (legacy flat { slug, ... } tolerated)
          const slugs = entry && entry.slug && !entry[entry.slug]
            ? [entry.slug]
            : Object.keys(entry || {});
          if (slugs.includes(slug)) {
            clearThinking(config.hub, cid, slug);
            if (!convId) convId = cid;
          }
        }
      } catch (_err) { /* ignore */ }
      if (convId) {
        const thinking = getThinking(config.hub, convId);
        if (thinking && thinking.slug === slug) clearThinking(config.hub, convId, slug);
        try {
          appendMessage(
            config.hub,
            convId,
            "status",
            `Stopped by operator (agent light: ${slug}).`,
            { kind: STATUS_ERROR_KIND },
          );
        } catch (_err) { /* ignore */ }
        try { pushConv(config, convId); } catch (_err) { /* ignore */ }
      }
    } catch (_err) { /* ignore */ }
    didChangeState();
    return send(res, 200, { ok: true, killed, slug });
  }

  if (url.pathname === "/api/observability" && req.method === "GET") {
    const hub = config.hub;
    const structuredLogPath = path.join(hub, "logs", "structured.log");
    let recentEvents = [];

    if (fs.existsSync(structuredLogPath)) {
      try {
        const lines = fs.readFileSync(structuredLogPath, "utf8").trim().split("\n").slice(-50);
        recentEvents = lines.map(line => {
          try { return JSON.parse(line); } catch (_) { return { raw: line }; }
        });
      } catch (e) {}
    }

    return send(res, 200, {
      recent_events: recentEvents,
      summary: {
        total_events: recentEvents.length,
        last_tick: recentEvents.find(e => e.event === "control_plane_tick")
      }
    });
  }

  if (url.pathname === "/api/conversations" && req.method === "GET") {
    return send(res, 200, listConversations(config.hub));
  }

  if (url.pathname === "/api/conversations" && req.method === "POST") {
    const body = await parseBody(req);
    return send(res, 200, createConversation(config.hub, body.name, {
      products: body.products,
      kind: body.kind,
      pinned: body.pinned,
      // Explicit "no product" choice (chat-only scratch channel).
      unassigned: body.unassigned === true,
    }));
  }

  // --- Cross-conversation waiting indicator (lightweight, one line) ---
  // kind 'error' = an agent error waiting in another chat; kind 'pointer' = a
  // proactive report that landed in the chat bound to that product. Both render
  // as a status-bar link (never spoken by TTS).
  if (url.pathname === "/api/cross-chat-alerts" && req.method === "GET") {
    const alerts = listCrossChatAlerts(config.hub).map((a) => {
      const conv = getConversation(config.hub, a.conversationId);
      const destination = getConversation(config.hub, a.destination_conversation_id || a.conversationId);
      return {
        ...a,
        conversation_name: (conv && conv.name) || "",
        destination_name: (destination && destination.name) || "",
      };
    });
    return send(res, 200, { alerts });
  }

  if (url.pathname === "/api/cross-chat-alerts/clear" && req.method === "POST") {
    const body = await parseBody(req);
    clearCrossChatAlerts(config.hub, body.conversationId);
    return send(res, 200, { ok: true });
  }

  if (url.pathname === "/api/settings/dispatch" && req.method === "GET") {
    const dispatch =
      (config.registry && config.registry.settings && config.registry.settings.dispatch) || {};
    return send(res, 200, {
      allow_concurrency: resolveAllowConcurrency(dispatch),
      env_forced_off: envForcesConcurrencyOff(),
    });
  }

  if (url.pathname === "/api/settings/dispatch" && req.method === "POST") {
    const body = await parseBody(req);
    if (typeof body.allow_concurrency !== "boolean") {
      return send(res, 400, { error: "allow_concurrency must be a boolean" });
    }
    const registry = loadRegistry(config.hub);
    if (!registry.settings || typeof registry.settings !== "object") registry.settings = {};
    if (!registry.settings.dispatch || typeof registry.settings.dispatch !== "object") {
      registry.settings.dispatch = {};
    }
    registry.settings.dispatch.allow_concurrency = body.allow_concurrency;
    writeRegistry(config.hub, registry);
    refreshRuntimeConfig(config);
    const dispatch = (config.registry.settings && config.registry.settings.dispatch) || {};
    return send(res, 200, {
      allow_concurrency: resolveAllowConcurrency(dispatch),
      env_forced_off: envForcesConcurrencyOff(),
    });
  }

  // Provider queue resume (2026-10-23): clears a held/backing-off provider
  // queue so its pending mail dispatches again. Operator-initiated via the
  // hub; the hub agent calls this after the operator confirms the provider
  // is healthy again.
  if (url.pathname === "/api/dispatch/provider-queue/resume" && req.method === "POST") {
    const body = await parseBody(req);
    const provider = String(body.provider || "").trim().toLowerCase();
    if (!provider) {
      return send(res, 400, { error: "provider is required" });
    }
    resumeProviderQueue(config.hub, provider);
    didChangeState();
    return send(res, 200, { ok: true, provider });
  }

  // --- Incident-driven resilience endpoints (2026-11-21 work order) ---------

  // One-click stale-lock clear from the console card (no SSH): kill the
  // orphaned CLI child holding the lock and drop the lock dir.
  if (url.pathname === "/api/dispatch/clear-stale-lock" && req.method === "POST") {
    const body = await parseBody(req);
    const slug = String(body.slug || "").trim();
    if (!slug || !/^[A-Za-z0-9_-]+$/.test(slug)) {
      return send(res, 400, { error: "valid slug required" });
    }
    const cleared = forceClearStaleLock(config.hub, slug);
    didChangeState();
    return send(res, 200, { ok: true, slug, cleared });
  }

  // Repeat-loop hold resolution: skip (archive the mail) / retry (re-dispatch
  // once more) / leave (keep pending, dispatch stays held).
  if (url.pathname === "/api/dispatch/repeat-loop" && req.method === "POST") {
    const body = await parseBody(req);
    const slug = String(body.slug || "").trim();
    const action = String(body.action || "").trim();
    if (!slug || !/^[A-Za-z0-9_-]+$/.test(slug) || !["skip", "retry", "leave"].includes(action)) {
      return send(res, 400, { error: "valid slug and action (skip|retry|leave) required" });
    }
    const result = resolveRepeatLoop(config.hub, slug, action);
    didChangeState();
    return send(res, 200, result);
  }

  // Run now: clear everything that idles a stopped agent's dispatch (markers,
  // repeat hold, watchdog strikes, operator-stop stamp) so the next tick
  // launches its pending mail immediately.
  const agentRunMatch = url.pathname.match(/^\/api\/agent\/([^/]+)\/run$/);
  if (agentRunMatch && req.method === "POST") {
    const slug = decodeURIComponent(agentRunMatch[1]).trim();
    if (!slug || !/^[A-Za-z0-9_-]+$/.test(slug)) {
      return send(res, 400, { error: "valid slug required" });
    }
    runAgentNow(config.hub, slug);
    didChangeState();
    return send(res, 200, { ok: true, slug });
  }

  // Operator-stop follow-up (2026-11-21): re-dispatch (quarantine → inbox,
  // markers cleared) or discard (quarantine → archive) the interrupted turn.
  const agentQuarantineMatch = url.pathname.match(/^\/api\/agent\/([^/]+)\/quarantine$/);
  if (agentQuarantineMatch && req.method === "POST") {
    const slug = decodeURIComponent(agentQuarantineMatch[1]).trim();
    const body = await parseBody(req);
    const action = String(body.action || "").trim();
    if (!slug || !/^[A-Za-z0-9_-]+$/.test(slug) || !["redispatch", "discard"].includes(action)) {
      return send(res, 400, { error: "valid slug and action (redispatch|discard) required" });
    }
    const result = resolveQuarantinedMail(config.hub, slug, action);
    didChangeState();
    return send(res, 200, result);
  }

  if (url.pathname === "/api/profile" && req.method === "GET") {
    return send(res, 200, getProfile(config.hub));
  }

  if (url.pathname === "/api/profile" && req.method === "PUT") {
    const body = await parseBody(req);
    try {
      return send(res, 200, setProfile(config.hub, body));
    } catch (err) {
      return send(res, 400, { error: err.message || "invalid profile" });
    }
  }

  // --- Company files (Knowledge Stack inputs; for operators without hub FS access) ---
  if (url.pathname === "/api/company/files" && req.method === "GET") {
    try {
      const subdir = (url.searchParams.get("subdir") || "").trim();
      const files = listCompanyFiles(config.hub, { subdir });
      return send(res, 200, {
        root: "company/",
        files,
        max_upload_bytes: MAX_UPLOAD_BYTES,
      });
    } catch (err) {
      return send(res, 400, { error: err.message || "list failed" });
    }
  }

  if (url.pathname === "/api/company/files" && req.method === "POST") {
    try {
      const ct = String(req.headers["content-type"] || "");
      let filename = "";
      let subdir = "";
      let overwrite = false;
      let buffer;

      if (ct.includes("multipart/form-data")) {
        const raw = await readRequestBuffer(req);
        const parsed = parseMultipart(raw, ct);
        if (!parsed.file || !parsed.file.buffer) {
          return send(res, 400, { error: "missing file field (use name=file)" });
        }
        filename = parsed.fields.filename || parsed.file.filename || "upload.bin";
        subdir = parsed.fields.subdir || "";
        overwrite =
          parsed.fields.overwrite === "1" ||
          parsed.fields.overwrite === "true" ||
          parsed.fields.overwrite === "yes";
        buffer = parsed.file.buffer;
      } else {
        // JSON: { filename, subdir?, content_base64|content, overwrite? }
        const body = await parseBody(req);
        filename = body.filename || body.name || "";
        subdir = body.subdir || body.dir || "";
        overwrite = !!body.overwrite;
        if (body.content_base64 || body.contentBase64) {
          buffer = Buffer.from(
            body.content_base64 || body.contentBase64,
            "base64",
          );
        } else if (typeof body.content === "string") {
          buffer = Buffer.from(body.content, "utf8");
        } else {
          return send(res, 400, {
            error: "provide content_base64 or content (utf8 string)",
          });
        }
      }

      const written = writeCompanyFile(config.hub, {
        filename,
        subdir,
        buffer,
        overwrite,
      });

      try {
        logEvent(config.hub, {
          event: "company_upload",
          status: "ok",
          path: written.path,
          size: written.size,
          username: (req.session && req.session.username) || "",
        });
      } catch (_err) {
        /* ignore */
      }

      // Optional [Company] journal breadcrumb for weekly KS
      try {
        const journalDir = path.join(config.hub, "journal");
        fs.mkdirSync(journalDir, { recursive: true });
        const day = require("./lib/local-time").localDateString();
        const jpath = path.join(journalDir, `${day}.md`);
        const line = `- [Company] Uploaded \`company/${written.path}\` via control plane (${written.size} bytes)\n`;
        if (!fs.existsSync(jpath)) {
          fs.writeFileSync(jpath, `# ${day}\n\n${line}`, "utf8");
        } else {
          fs.appendFileSync(jpath, line, "utf8");
        }
      } catch (_err) {
        /* journal is best-effort */
      }

      return send(res, 200, {
        ok: true,
        path: written.path,
        size: written.size,
        mtime: written.mtime,
      });
    } catch (err) {
      const msg = err.message || "upload failed";
      const status = /too large|not allowed|already exists|invalid|escape|empty/i.test(
        msg,
      )
        ? 400
        : 500;
      return send(res, status, { error: msg });
    }
  }

  // --- Enterprise Server connect (silent box; URL + shared token) ---
  // Spec: docs/2026-10-03-enterprise-server-mvp-spec.md. Remotes are
  // per-product opt-in only; empty selection valid; Ask Enterprise agent is
  // provisioned at connect; weekly KS cron is disabled while connected.
  if (url.pathname === "/api/enterprise/status" && req.method === "GET") {
    const conn = enterpriseClient.loadConnection(config.hub);
    const registry = loadRegistry(config.hub);
    const eligible = enterpriseClient.eligibleProducts(registry);
    const selected = conn ? conn.selected_products || [] : [];
    return send(res, 200, {
      connected: Boolean(conn),
      url: conn ? conn.url : "",
      hub_id: conn ? conn.hub_id : "",
      connected_at: conn ? conn.connected_at : "",
      inference_url: conn ? conn.inference_url || "" : "",
      ask_enterprise_slug: enterpriseClient.ASK_ENTERPRISE_SLUG,
      // Products with a non-empty remote (picker candidates) + selection.
      products: eligible.map((p) => ({
        slug: p.slug,
        name: p.name,
        projects: p.projects,
        selected: selected.includes(p.slug),
      })),
    });
  }

  if (url.pathname === "/api/enterprise/connect" && req.method === "POST") {
    try {
      const body = await parseBody(req);
      const conn = await enterpriseClient.connect(config.hub, {
        url: body.url,
        token: body.token,
        products: Array.isArray(body.products) ? body.products : [],
      });
      didChangeState();
      return send(res, 200, {
        ok: true,
        hub_id: conn.hub_id,
        inference_url: conn.inference_url,
        selected_products: conn.selected_products,
        ask_enterprise: enterpriseClient.ASK_ENTERPRISE_SLUG,
        weekly_ks: "disabled while connected (enterprise daily job owns compile)",
      });
    } catch (err) {
      return send(res, 400, { error: err.message || "connect failed" });
    }
  }

  if (url.pathname === "/api/enterprise/remotes" && req.method === "POST") {
    try {
      const body = await parseBody(req);
      const conn = await enterpriseClient.updateRemotes(
        config.hub,
        Array.isArray(body.products) ? body.products : [],
      );
      return send(res, 200, {
        ok: true,
        selected_products: conn.selected_products,
      });
    } catch (err) {
      return send(res, 400, { error: err.message || "remotes update failed" });
    }
  }

  if (url.pathname === "/api/enterprise/sync-company" && req.method === "POST") {
    try {
      const result = await enterpriseClient.pushCompany(config.hub);
      return send(res, 200, { ok: true, ...result });
    } catch (err) {
      return send(res, 400, { error: err.message || "company sync failed" });
    }
  }

  if (url.pathname === "/api/enterprise/disconnect" && req.method === "POST") {
    try {
      await enterpriseClient.disconnect(config.hub);
      return send(res, 200, { ok: true });
    } catch (err) {
      return send(res, 400, { error: err.message || "disconnect failed" });
    }
  }

  // --- Library (operator-facing plans/specs; browser viewer) ---
  // Filesystem walk of hub docs/company/reports + registry project repos.
  // No library/manifest.json.
  if (url.pathname === "/api/library" && req.method === "GET") {
    try {
      ensureLibrary(config.hub);
      return send(res, 200, {
        ...listLibrary(config.hub),
        max_bytes: LIBRARY_MAX_BYTES,
      });
    } catch (err) {
      return send(res, 400, { error: err.message || "list failed" });
    }
  }

  // Accordion entries: Hub (filtered) + registry project repos (product metadata for nested UI).
  if (url.pathname === "/api/library/repos" && req.method === "GET") {
    try {
      ensureLibrary(config.hub);
      return send(res, 200, listLibraryRepos(config.hub, config.registry));
    } catch (err) {
      return send(res, 400, { error: err.message || "list repos failed" });
    }
  }

  // Filtered viewable-file tree for one repo (dirs + .md/.puml/.svg/.png …).
  if (url.pathname === "/api/library/tree" && req.method === "GET") {
    try {
      const repoId = (url.searchParams.get("repo") || "").trim();
      if (!repoId) return send(res, 400, { error: "repo required" });
      return send(res, 200, getLibraryRepoTree(config.hub, config.registry, repoId));
    } catch (err) {
      const msg = err.message || "tree failed";
      const status = /not found/i.test(msg) ? 404 : 400;
      return send(res, status, { error: msg });
    }
  }

  if (url.pathname === "/api/library/file" && req.method === "GET") {
    try {
      const id = (url.searchParams.get("id") || "").trim();
      const repoId = (url.searchParams.get("repo") || "").trim();
      const relPath = (url.searchParams.get("path") || "").trim();
      const wantDownload =
        url.searchParams.get("download") === "1" ||
        url.searchParams.get("download") === "true";
      const wantRaw =
        url.searchParams.get("raw") === "1" ||
        url.searchParams.get("raw") === "true";
      const wantSource =
        url.searchParams.get("source") === "1" ||
        url.searchParams.get("source") === "true";
      const wantRender =
        url.searchParams.get("render") === "1" ||
        url.searchParams.get("render") === "true" ||
        url.searchParams.get("format") === "svg" ||
        url.searchParams.get("format") === "png";
      const safeName = (name) => String(name || "file").replace(/"/g, "");

      // Path-based browse (repo tree) takes precedence when repo+path given.
      if (repoId && relPath) {
        const resolved = resolveBrowseFile(config.hub, config.registry, repoId, relPath);
        const { abs, rel, ext: fileExt } = resolved;
        const filename = path.basename(rel || "document.md");
        const doc = getLibraryBrowseFile(config.hub, config.registry, repoId, relPath);
        // Never leak absolute paths to the client.
        delete doc.abs;

        if (wantSource && doc.source_path) {
          const src = resolveBrowseFile(
            config.hub,
            config.registry,
            repoId,
            doc.source_path,
          );
          const raw = fs.readFileSync(src.abs);
          const srcName = path.basename(doc.source_path);
          const headers = {
            "Content-Type": contentTypeForExt(extOf(srcName)),
            "Content-Length": raw.length,
            "Cache-Control": "no-store",
          };
          if (wantDownload) {
            headers["Content-Disposition"] = `attachment; filename="${safeName(srcName)}"`;
          }
          res.writeHead(200, headers);
          res.end(raw);
          return null;
        }

        if (wantRender && (fileExt === ".puml" || fileExt === ".plantuml")) {
          const fmt = url.searchParams.get("format") === "png" ? "png" : "svg";
          const source = fs.readFileSync(abs, "utf8");
          const rendered = renderPlantUml(source, fmt);
          const stem = filename.replace(/\.(puml|plantuml)$/i, "");
          if (fmt === "png") {
            const buf = Buffer.isBuffer(rendered) ? rendered : Buffer.from(rendered);
            const headers = {
              "Content-Type": "image/png",
              "Content-Length": buf.length,
              "Cache-Control": "no-store",
            };
            if (wantDownload) {
              headers["Content-Disposition"] = `attachment; filename="${safeName(stem)}.png"`;
            }
            res.writeHead(200, headers);
            res.end(buf);
            return null;
          }
          const svg = String(rendered || "");
          const buf = Buffer.from(svg, "utf8");
          if (wantDownload || wantRaw) {
            const headers = {
              "Content-Type": "image/svg+xml; charset=utf-8",
              "Content-Length": buf.length,
              "Cache-Control": "no-store",
            };
            if (wantDownload) {
              headers["Content-Disposition"] = `attachment; filename="${safeName(stem)}.svg"`;
            }
            res.writeHead(200, headers);
            res.end(buf);
            return null;
          }
          return send(res, 200, {
            ...doc,
            kind: "plantuml",
            rendered_format: "svg",
            svg,
          });
        }

        if (wantDownload || wantRaw) {
          const raw = fs.readFileSync(abs);
          const headers = {
            "Content-Type": contentTypeForExt(fileExt),
            "Content-Length": raw.length,
            "Cache-Control": "no-store",
          };
          if (wantDownload) {
            headers["Content-Disposition"] = `attachment; filename="${safeName(filename)}"`;
          }
          res.writeHead(200, headers);
          res.end(raw);
          return null;
        }
        return send(res, 200, doc);
      }

      // Legacy id/path lookup (old deep links / downloads). Resolves under
      // docs|company|reports (and legacy library/) without manifest.json.
      const legacyId = id || (relPath && !repoId ? relPath : "");
      if (!legacyId) return send(res, 400, { error: "id or repo+path required" });
      const doc = getLibraryEntry(config.hub, legacyId);
      const { abs } = resolveLibraryFile(config.hub, doc.path);
      const filename = path.basename(doc.path || "document.md");
      const fileExt = extOf(doc.path);

      // Companion .puml source for a diagram entry (download / view source).
      if (wantSource && doc.source_path) {
        const src = resolveLibraryFile(config.hub, doc.source_path);
        if (!fs.existsSync(src.abs)) {
          return send(res, 404, { error: "source file missing" });
        }
        const raw = fs.readFileSync(src.abs);
        const srcName = path.basename(doc.source_path);
        const headers = {
          "Content-Type": contentTypeForExt(extOf(srcName)),
          "Content-Length": raw.length,
          "Cache-Control": "no-store",
        };
        if (wantDownload) {
          headers["Content-Disposition"] = `attachment; filename="${safeName(srcName)}"`;
        }
        res.writeHead(200, headers);
        res.end(raw);
        return null;
      }

      // On-demand PlantUML render when entry is still .puml (no stored SVG).
      if (wantRender && (fileExt === ".puml" || fileExt === ".plantuml")) {
        const fmt = url.searchParams.get("format") === "png" ? "png" : "svg";
        const source = fs.readFileSync(abs, "utf8");
        const rendered = renderPlantUml(source, fmt);
        const stem = filename.replace(/\.(puml|plantuml)$/i, "");
        if (fmt === "png") {
          const buf = Buffer.isBuffer(rendered) ? rendered : Buffer.from(rendered);
          const headers = {
            "Content-Type": "image/png",
            "Content-Length": buf.length,
            "Cache-Control": "no-store",
          };
          if (wantDownload) {
            headers["Content-Disposition"] = `attachment; filename="${safeName(stem)}.png"`;
          }
          res.writeHead(200, headers);
          res.end(buf);
          return null;
        }
        const svg = String(rendered || "");
        const buf = Buffer.from(svg, "utf8");
        if (wantDownload || wantRaw) {
          const headers = {
            "Content-Type": "image/svg+xml; charset=utf-8",
            "Content-Length": buf.length,
            "Cache-Control": "no-store",
          };
          if (wantDownload) {
            headers["Content-Disposition"] = `attachment; filename="${safeName(stem)}.svg"`;
          }
          res.writeHead(200, headers);
          res.end(buf);
          return null;
        }
        return send(res, 200, {
          ...doc,
          kind: "plantuml",
          rendered_format: "svg",
          svg,
        });
      }

      // Binary/raw bytes with correct Content-Type (svg/png/md/puml).
      if (wantDownload || wantRaw) {
        const raw = fs.readFileSync(abs);
        const headers = {
          "Content-Type": contentTypeForExt(fileExt),
          "Content-Length": raw.length,
          "Cache-Control": "no-store",
        };
        if (wantDownload) {
          headers["Content-Disposition"] = `attachment; filename="${safeName(filename)}"`;
        }
        res.writeHead(200, headers);
        res.end(raw);
        return null;
      }
      return send(res, 200, doc);
    } catch (err) {
      const msg = err.message || "not found";
      const status = /not found|missing/i.test(msg)
        ? 404
        : /PlantUML|not installed/i.test(msg)
          ? 422
          : 400;
      return send(res, status, { error: msg });
    }
  }

  // POST /api/library removed — library is write-via-hub/agents only.

  // --- Console TTS proxy → local oddbeaker-tts (Kokoro, default :9201) ---
  // Browser falls back to speechSynthesis when available=false / synthesize fails.
  if (url.pathname === "/api/tts/health" && req.method === "GET") {
    const health = await ttsHealth();
    return send(res, 200, health);
  }

  if (url.pathname === "/api/tts/synthesize" && req.method === "POST") {
    try {
      const body = await parseBody(req);
      const result = await ttsSynthesize({
        text: body.text,
        voice: body.voice,
        speed: body.speed,
        raw: !!body.raw,
      });
      const audioPath = rewriteAudioUrl(result.audio_url);
      return send(res, 200, {
        ...result,
        audio_url: audioPath,
        engine: "oddbeaker-tts",
      });
    } catch (err) {
      const code = err && err.code;
      if (code === "bad_request") return send(res, 400, { error: err.message });
      const status =
        code === "upstream" && err.status >= 400 && err.status < 600
          ? err.status
          : 502;
      return send(res, status, {
        error: err.message || "TTS unavailable",
        available: false,
      });
    }
  }

  // POST /api/tts/normalize — AI-based speech normalization (hub dispatch
  // 2026-11-28): rewrites ambiguous time-of-day vs elapsed-duration tokens
  // into unambiguous spoken words using the hub's configured LLM. The client
  // falls back to the un-normalized text on any failure (visible warning).
  if (url.pathname === "/api/tts/normalize" && req.method === "POST") {
    try {
      const body = await parseBody(req);
      const result = await ttsNormalizeSpeechText(config, body.text);
      return send(res, 200, result);
    } catch (err) {
      return send(res, 502, {
        error: err.message || "TTS normalization unavailable",
        available: false,
      });
    }
  }

  // POST /api/tts/summarize — two-sentence spoken summary via the local
  // tts-summarizer sidecar (hub dispatch 2026-11-28, default 127.0.0.1:9203).
  // ttsSummarizeForSpeech never throws: any non-200/timeout/network condition
  // comes back as { summary: null } so a caller falls back to its inline
  // summary — the speak path is never blocked or degraded by the sidecar.
  // Retired from the console reply path (hub dispatch 2026-11-30): summary
  // bubbles are hub-written again and the route remains only as the generic
  // sidecar proxy (the sidecar itself is untouched).
  if (url.pathname === "/api/tts/summarize" && req.method === "POST") {
    try {
      const body = await parseBody(req);
      const result = await ttsSummarizeForSpeech(body.text, { hub: config.hub });
      return send(res, 200, result);
    } catch (err) {
      logEvent(config.hub, {
        event: "tts_summarizer_failed",
        status: "warn",
        backend: summarizerUrl(),
        reason: err.message || "TTS summarizer unavailable",
        fallback: "inline_summary",
      });
      return send(res, 502, {
        error: err.message || "TTS summarizer unavailable",
        summary: null,
      });
    }
  }

  const ttsAudioMatch = url.pathname.match(/^\/api\/tts\/audio\/([^/]+)$/);
  if (ttsAudioMatch && req.method === "GET") {
    try {
      const filename = decodeURIComponent(ttsAudioMatch[1] || "");
      const audio = await ttsFetchAudio(filename);
      res.writeHead(200, {
        "Content-Type": audio.contentType || "audio/wav",
        "Cache-Control": "private, max-age=3600",
        "Content-Length": audio.buffer.length,
      });
      res.end(audio.buffer);
      return null;
    } catch (err) {
      const code = err && err.code;
      if (code === "bad_request") return send(res, 400, { error: err.message });
      if (code === "not_found") return send(res, 404, { error: err.message });
      return send(res, 502, { error: err.message || "TTS audio unavailable" });
    }
  }

  // --- Console STT proxy → local oddbeaker-stt (default :9202) ---
  // Mic button in the chat composer; service-down leaves chat input untouched.
  if (url.pathname === "/api/stt/health" && req.method === "GET") {
    const healthResult = await sttHealth();
    return send(res, 200, healthResult);
  }

  if (url.pathname === "/api/stt/transcribe" && req.method === "POST") {
    try {
      const ct = String(req.headers["content-type"] || "");
      if (!ct.includes("multipart/form-data")) {
        return send(res, 400, { error: "multipart/form-data required" });
      }
      const raw = await readRequestBuffer(req);
      // Per-user voice dictionary (learned from user edits of STT output):
      // forwarded upstream so learned corrections apply to this transcription.
      const dictionary = sttDictionary.loadDictionary(
        config.hub,
        (req.session && req.session.username) || "operator"
      );
      const result = await sttTranscribe({ body: raw, contentType: ct, dictionary });
      return send(res, 200, { ok: true, engine: "oddbeaker-stt", ...result });
    } catch (err) {
      const code = err && err.code;
      if (code === "bad_request") return send(res, 400, { error: err.message });
      const status =
        code === "upstream" && err.status >= 400 && err.status < 600
          ? err.status
          : 502;
      return send(res, status, {
        error: err.message || "STT unavailable",
        available: false,
      });
    }
  }

  // --- Voice dictionary: per-user learned STT corrections (view/manage) ---
  if (url.pathname === "/api/stt/dictionary" && req.method === "GET") {
    const entries = sttDictionary.loadDictionary(
      config.hub,
      (req.session && req.session.username) || "operator"
    );
    return send(res, 200, { ok: true, entries });
  }

  if (url.pathname === "/api/stt/dictionary" && req.method === "POST") {
    try {
      const body = await parseBody(req);
      const list = Array.isArray(body.entries) ? body.entries : [];
      if (!list.length) {
        return send(res, 400, { error: "entries array required" });
      }
      const result = sttDictionary.addEntries(
        config.hub,
        (req.session && req.session.username) || "operator",
        list
      );
      return send(res, 200, { ok: true, ...result });
    } catch (err) {
      return send(res, 400, { error: err.message || "invalid request" });
    }
  }

  if (url.pathname === "/api/stt/dictionary" && req.method === "DELETE") {
    const said = (url.searchParams.get("said") || "").trim();
    if (!said) {
      return send(res, 400, { error: "said query parameter required" });
    }
    const result = sttDictionary.removeEntry(
      config.hub,
      (req.session && req.session.username) || "operator",
      said
    );
    return send(res, 200, { ok: true, ...result });
  }

  // --- Chat uploads drop zone (.bizagent/uploads/ or company/) ---
  if (url.pathname === "/api/uploads" && req.method === "POST") {
    try {
      const ct = String(req.headers["content-type"] || "");
      if (!ct.includes("multipart/form-data")) {
        return send(res, 400, { error: "multipart/form-data required" });
      }
      const raw = await readRequestBuffer(req);
      const parsed = parseMultipart(raw, ct);
      if (!parsed.file || !parsed.file.buffer) {
        return send(res, 400, { error: "missing file field (use name=file)" });
      }
      const to = (parsed.fields.to || "hub").trim();
      const conversationId = (parsed.fields.conversation_id || "").trim();
      const subdir = parsed.fields.subdir || "";
      const filename = parsed.fields.filename || parsed.file.filename || "upload.bin";
      const written = writeUpload(config.hub, {
        to,
        conversationId,
        subdir,
        filename,
        buffer: parsed.file.buffer,
        overwrite:
          parsed.fields.overwrite === "1" ||
          parsed.fields.overwrite === "true",
      });
      try {
        logEvent(config.hub, {
          event: "chat_upload",
          status: "ok",
          to: written.to,
          path: written.path,
          size: written.size,
          conversation_id: conversationId || "",
          username: (req.session && req.session.username) || "",
        });
      } catch (_err) {
        /* ignore */
      }
      return send(res, 200, {
        ok: true,
        ...written,
        max_upload_bytes: UPLOAD_MAX_BYTES,
      });
    } catch (err) {
      const msg = err.message || "upload failed";
      const status = /too large|not allowed|invalid|empty|escape|missing/i.test(msg)
        ? 400
        : 500;
      return send(res, status, { error: msg });
    }
  }

  // --- DGen form responses (sensitive input; bypasses chat history) ---
  // Values are written once to .bizagent/forms/<id>.json (0600) and deleted on
  // claim / TTL sweep. Never logged, never appended to the conversation.
  if (url.pathname === "/api/forms/submit" && req.method === "POST") {
    const start = Date.now();
    try {
      const body = await parseBody(req);
      const formId = assertFormId(body.form_id);
      const agent = assertAgentSlug(config.hub, body.agent);
      const fields = sanitizeFields(body.fields);
      const button = String(body.button || "submit").slice(0, 64);
      saveFormResponse(config.hub, { formId, agent, button, fields });
      // Thread the pointer mail to the chat where the form was submitted, so
      // the response wakes the right conversation (never an unrelated archived
      // chat via cid recovery).
      const cid = String(body.conversation_id || "").trim();
      // Secret-free pointer mail — also wakes the requesting agent via dispatch.
      writeOutboxMessage(config.hub, {
        from: "hub",
        to: agent,
        subject: `form-response: ${formId}`,
        conversationId: cid,
        body: [
          `The operator submitted the form you requested (form \`${formId}\`).`,
          "",
          `Response file: \`.bizagent/forms/${formId}.json\``,
          "Shape: `{ form_id, agent, button, fields }`",
          "",
          "Handle it now:",
          `1. Read the file and use the values.`,
          `2. Delete it immediately afterwards: \`rm .bizagent/forms/${formId}.json\``,
          `   (or print-and-delete in one step: \`scripts/form-answer.sh ${formId}\`)`,
          "3. Never paste these values into chat, mail, journals, or logs.",
          "",
          "Unclaimed response files are auto-deleted after 24 hours.",
        ].join("\n"),
      });
      // Neutral chat marker (no values) so the UI marks the card submitted.
      let conv = null;
      if (cid) {
        try {
          conv = appendMessage(config.hub, cid, "status", "Form submitted.", {
            kind: "form-submitted",
            form_id: formId,
          });
        } catch (_err) {
          /* conversation gone — marker is best-effort */
        }
      }
      sweepExpiredFormResponses(config.hub);
      logEvent(config.hub, {
        event: "form_response",
        form_id: formId,
        agent,
        button,
        conversation_id: cid,
        duration_ms: Math.round((Date.now() - start) * 100) / 100,
      });
      didChangeState();
      if (conv && cid) {
        try { broadcastConv(cid, conv); } catch (_) {}
        try { wsBroadcastConv(cid, conv); } catch (_) {}
      }
      return send(res, 200, { ok: true, form_id: formId });
    } catch (err) {
      const msg = err.message || "form submit failed";
      const status = /invalid|unknown|too many|too large|empty|must be/i.test(msg) ? 400 : 500;
      return send(res, status, { error: msg });
    }
  }

  // List available LLM providers from cli.json
  if (url.pathname === "/api/clis" && req.method === "GET") {
    const payload = buildCliModelsPayload(config);
    return send(res, 200, {
      clis: payload.clis,
      providers: payload.providers || payload.clis,
    });
  }

  // Providers + models for the selection dialog (from cli.json)
  if (
    (url.pathname === "/api/cli-models" || url.pathname === "/api/providers") &&
    req.method === "GET"
  ) {
    return send(res, 200, buildCliModelsPayload(config));
  }

  // Live models list for one provider. Fetched server-side with the saved
  // key so the key never reaches the browser; falls back to the provider's
  // curated cli.json list with ok:false + error when no endpoint answers.
  if (url.pathname === "/api/provider-models" && req.method === "GET") {
    const provider = (url.searchParams.get("provider") || "").trim();
    if (!provider) return send(res, 400, { error: "provider is required" });
    const result = await listProviderModels({
      hub: config.hub,
      cliJson: config._cliJson,
      provider,
    });
    return send(res, 200, result);
  }

  // --- Console BeakerNet catalog proxy → local :8901 engine ---
  // Plug-and-play model selection (engine commit ce12d91): the browser cannot
  // reach the engine's loopback port, so catalog read + synchronous select are
  // proxied here (same pattern as the STT/TTS proxies). Select is synchronous
  // and can take ~4-5 min on a 27B cold load — generous timeout, engine-side
  // load/rollback/VRAM handling; errors map 1:1 onto the engine's contract.
  if (url.pathname === "/api/beakernet/catalog" && req.method === "GET") {
    try {
      const catalog = await fetchBeakernetCatalog({ cliJson: config._cliJson });
      return send(res, 200, { ok: true, catalog });
    } catch (err) {
      logEvent(config.hub, {
        event: "beakernet_catalog",
        status: "warn",
        reason: err.message || "catalog unavailable",
      });
      return send(res, 502, {
        ok: false,
        error: err.message || "BeakerNet catalog unavailable",
        code: err.code || "engine_unreachable",
      });
    }
  }

  if (url.pathname === "/api/beakernet/catalog/select" && req.method === "POST") {
    try {
      const body = await parseBody(req);
      const id = String((body && body.id) || "").trim();
      if (!id) return send(res, 400, { ok: false, error: "model id is required" });
      const started = Date.now();
      const result = await selectBeakernetModel({ cliJson: config._cliJson, id });
      logEvent(config.hub, {
        event: "beakernet_catalog_select",
        status: "info",
        model: id,
        duration_ms: Date.now() - started,
      });
      return send(res, 200, { ok: true, ...result });
    } catch (err) {
      if (err.status === 400) {
        return send(res, 400, { ok: false, error: err.message });
      }
      const validIds = validIdsFrom(err.body);
      const detail = validIds.length
        ? `${err.message} — valid models: ${validIds.join(", ")}`
        : err.message || "model switch failed";
      logEvent(config.hub, {
        event: "beakernet_catalog_select",
        status: "warn",
        reason: detail,
        code: err.code || "select_failed",
      });
      const payload = {
        ok: false,
        error: detail,
        code: err.code || "select_failed",
      };
      if (validIds.length) payload.valid_ids = validIds;
      if (err.code === "failed_after_rollback") {
        payload.retryable = true;
        payload.error = `${detail} The previous model is still serving — retry when ready.`;
      }
      if (err.code === "engine_unreachable") payload.retryable = true;
      const httpStatus =
        err.status === 404 || err.status === 409 || err.status === 503
          ? err.status
          : 502;
      return send(res, httpStatus, payload);
    }
  }

  // Update agent provider/model in registry.json
  const agentConfigMatch = url.pathname.match(
    /^\/api\/agent\/([^/]+)\/config$/,
  );
  if (agentConfigMatch && req.method === "PUT") {
    const slug = decodeURIComponent(agentConfigMatch[1]);
    try {
      const body = await parseBody(req);
      // Previous values so a no-op PUT does not stop a running turn.
      let oldProvider = "";
      let oldModel = "";
      try {
        const reg = loadRegistry(config.hub);
        if (slug === "hub") {
          const ha = (reg.settings && reg.settings.hub_agent) || {};
          oldProvider = ha.provider || ha.cliName || "";
          oldModel = ha.model || "";
        } else {
          const prod = (reg.products || []).find((p) => p && p.slug === slug);
          if (prod) {
            oldProvider = prod.provider || prod.cliName || "";
            oldModel = prod.model || "";
          }
        }
      } catch (_err) { /* compare against empty */ }
      const result = updateAgentConfig(config.hub, slug, {
        provider: body.provider || body.cliName,
        cliName: body.cliName || body.provider,
        model: body.model,
      });
      // A roster provider/model change on a running slug must stop the
      // in-flight turn (same path as the agent-light stop) so the next
      // dispatch uses the new provider/model once — never leave the old
      // provider running.
      let stopped = false;
      const changed =
        (result && (result.provider || "") !== oldProvider) ||
        (result && (result.model || "") !== oldModel);
      if (changed && isAgentActive(config.hub, slug, config.lockLeaseSecs)) {
        try {
          await stopAgentTurn(config.hub, slug);
          stopped = true;
          // Release the stop-hold markers: still-pending mail is
          // re-dispatched on the next tick with the new provider/model.
          try { clearDispatchState(config.hub, slug); } catch (_e) { /* ignore */ }
        } catch (_err) { stopped = false; }
      }
      // Force in-process registry reload even if mtime granularity is coarse.
      config._registryMtimeMs = 0;
      refreshRuntimeConfig(config);
      didChangeState();
      return send(res, 200, { ok: true, stopped, ...result });
    } catch (err) {
      const msg = err.message || "failed to update agent config";
      const status =
        /not found|invalid|required|provide/i.test(msg) ? 400 : 500;
      return send(res, status, { error: msg });
    }
  }

  const agentDetailMatch = url.pathname.match(/^\/api\/agent-detail\/([^/]+)$/);
  if (agentDetailMatch && req.method === "GET") {
    const slug = decodeURIComponent(agentDetailMatch[1]);
    if (!/^[a-zA-Z0-9._-]+$/.test(slug) || slug === "." || slug === "..") {
      return send(res, 400, { error: "invalid slug" });
    }
    const agentDir = path.resolve(config.hub, "agents", slug);
    if (!agentDir.startsWith(path.resolve(config.hub, "agents") + path.sep)) {
      return send(res, 400, { error: "invalid slug" });
    }
    return send(res, 200, getAgentDetail(config.hub, slug));
  }

  const conversationMatch = url.pathname.match(
    /^\/api\/conversations\/([^/]+)$/,
  );
  if (conversationMatch && req.method === "GET") {
    const id = decodeURIComponent(conversationMatch[1]);
    const conv = getConversation(config.hub, id);
    if (!conv) return send(res, 404, { error: "conversation not found" });
    // Console poll / open: keep this conversation active so hub→user mail
    // missing conversation_id can be stamped on route and relay into chat.
    setActiveConversation(config.hub, id);
    return send(res, 200, conv);
  }

  // SSE per-conversation stream (replaces 2s pollConversation)
  const convStreamMatch = url.pathname.match(
    /^\/api\/conversations\/([^/]+)\/stream$/,
  );
  if (convStreamMatch && req.method === "GET") {
    const id = decodeURIComponent(convStreamMatch[1]);
    const conv = getConversation(config.hub, id);
    if (!conv) return send(res, 404, { error: "conversation not found" });
    setActiveConversation(config.hub, id);
    res.writeHead(200, {
      "Content-Type": "text/event-stream",
      "Cache-Control": "no-cache",
      Connection: "keep-alive",
    });
    try { res.write(`data: ${JSON.stringify({ id, conv })}\n\n`); } catch (_) {}
    addConvClient(id, res);
    rememberPushedConv(id, conv);
    req.on("close", () => removeConvClient(id, res));
    return null;
  }

  if (conversationMatch && req.method === "DELETE") {
    const id = decodeURIComponent(conversationMatch[1]);
    if (!getConversation(config.hub, id)) {
      return send(res, 404, { error: "conversation not found" });
    }
    if (!deleteConversation(config.hub, id)) {
      return send(res, 500, { error: "could not delete conversation" });
    }
    didChangeState();
    return send(res, 200, { ok: true, id });
  }

  // Chat-product binding: operator confirms an inferred binding or overrides it
  // by hand. A manual change clears products_inferred; cap is 3 products per chat.
  if (conversationMatch && req.method === "PATCH") {
    const id = decodeURIComponent(conversationMatch[1]);
    const body = await parseBody(req);
    const conv = updateConversationProducts(config.hub, id, body.products);
    if (!conv) return send(res, 404, { error: "conversation not found" });
    didChangeState();
    return send(res, 200, conv);
  }

  // Multi-agent chat rooms (Tier 2) — spec docs/2026-12-05-multi-agent-chat-rooms.md.
  // PUT opens/reconfigures the room bound to a conversation (chair, participant
  // list, purpose line, round budget, deadline); POST .../close closes it
  // (read-only by convention — the router quarantines new room mail after this).
  const roomMatch = url.pathname.match(/^\/api\/conversations\/([^/]+)\/room$/);
  if (roomMatch && req.method === "PUT") {
    const id = decodeURIComponent(roomMatch[1]);
    const body = await parseBody(req);
    try {
      const conv = openRoom(config.hub, id, {
        chair: body.chair,
        participants: body.participants,
        purpose: body.purpose,
        roundBudget: body.round_budget,
        deadline: body.deadline,
      });
      if (!conv) return send(res, 404, { error: "conversation not found" });
      didChangeState();
      return send(res, 200, conv);
    } catch (err) {
      return send(res, 400, { error: err.message || "invalid room" });
    }
  }
  const roomCloseMatch = url.pathname.match(/^\/api\/conversations\/([^/]+)\/room\/close$/);
  if (roomCloseMatch && req.method === "POST") {
    const id = decodeURIComponent(roomCloseMatch[1]);
    const body = await parseBody(req);
    const conv = closeRoom(config.hub, id, { outcome: body.outcome, artifact: body.artifact });
    if (!conv) return send(res, 404, { error: "conversation not found or not a room" });
    didChangeState();
    return send(res, 200, conv);
  }

  const messageMatch = url.pathname.match(
    /^\/api\/conversations\/([^/]+)\/messages$/,
  );
  if (messageMatch && req.method === "POST") {
    const start = Date.now();
    const body = await parseBody(req);
    const content = body.content || "";
    const askedIn = getConversation(config.hub, decodeURIComponent(messageMatch[1]));
    // "new conversation X" inside a bound chat inherits that chat's products;
    // inside an explicitly unassigned chat it inherits nothing (stays chat-only).
    const id = shouldStartNewConversation(content)
      ? createConversation(config.hub, conversationNameFromContent(content), {
          products: (askedIn && askedIn.products) || [],
          unassigned: !!(askedIn && askedIn.unassigned === true),
        }).id
      : decodeURIComponent(messageMatch[1]);

    // Optional attachments: paths must already exist under uploads/ or company/.
    let attachments = [];
    if (Array.isArray(body.attachments) && body.attachments.length) {
      try {
        attachments = body.attachments.map((a) => {
          const rel = assertAllowedAttachmentPath(config.hub, a.path || a);
          return {
            name: a.name || path.basename(rel),
            path: rel,
            to: a.to || "",
            size: a.size || undefined,
          };
        });
      } catch (err) {
        return send(res, 400, { error: err.message || "invalid attachments" });
      }
    }

    writeHubInboxMessage(config.hub, content, id, { attachments });
    const conv = appendMessage(config.hub, id, "user", content, { attachments });
    setActiveConversation(config.hub, id);

    logEvent(config.hub, {
      event: 'user_message_received',
      conversation_id: id,
      content_length: content.length,
      attachment_count: attachments.length,
      duration_ms: Math.round((Date.now() - start) * 100) / 100
    });

    didChangeState();
    // Push the specific conversation so the sender sees its own message promptly.
    try { broadcastConv(id, conv); } catch (_) {}
    try { wsBroadcastConv(id, conv); } catch (_) {}
    return send(res, 200, conv);
  }

  return send(res, 404, { error: "not found" });
}

/** Sorted live-slug key (hub + product agents) for board change detection. */
function activeSlugKey(config) {
  const lease = config.lockLeaseSecs;
  const out = [];
  try {
    if (isAgentActive(config.hub, "hub", lease)) out.push("hub");
    const agentsDir = path.join(config.hub, "agents");
    for (const slug of fs.readdirSync(agentsDir)) {
      if (slug === "hub") continue;
      if (isAgentActive(config.hub, slug, lease)) out.push(slug);
    }
  } catch (_err) { /* no agents dir */ }
  return out.sort().join(",");
}

// Tick counter for the periodic recovery sweep / preflight refresh cadence.
let tickCount = 0;
// Live-slug key as of the last board PUSH (not the last tick start). A light
// that turns off BETWEEN ticks — turn ended while the hub went quiet — must
// still push: the tick-start snapshot already reflects the drop, so comparing
// before/after within one tick never sees it and the client keeps "running"
// until some unrelated push happens to refresh the board.
let lastPushedActiveKey = null;

function runTick(config) {
  const start = Date.now();
  refreshRuntimeConfig(config);
  // Heartbeat for the out-of-process probe (cheap single small write).
  try {
    const hbDir = path.join(config.hub, ".bizagent");
    fs.mkdirSync(hbDir, { recursive: true });
    fs.writeFileSync(path.join(hbDir, "control-plane.heartbeat"), `${Date.now()}\n`, "utf8");
  } catch (_err) { /* disk trouble — the probe will flag it */ }
  // Snapshot live slugs so a lock drop / cli_exit between ticks pushes the
  // board (amber clears without a page refresh), not only hadWork ticks.
  // Compared against lastPushedActiveKey (what clients actually hold), not
  // against the end of this same tick — a drop between ticks is invisible to
  // a before/after-within-tick diff.
  const activeKeyNow = activeSlugKey(config);
  // Safe mode (health emergency, 2026-11-01 operator request): keep the
  // control plane and the hub PTL alive — only product-agent dispatches are
  // suspended (the dispatcher checks the safe-mode flag itself). Mail routing,
  // user-inbox relay and the hub turn-safety drain stay on so the PTL can run
  // cleanup turns (e.g. free disk space) and message the operator. Emergency
  // trigger detection is unchanged (lib/health.js mitigate / safe-mode.js).
  const routed = routeOutboxes(config.hub);
  const relayed = syncUserInbox(config); // numeric for hadWork (compat)
  // Backup: if hub CLI exited without the shell safety hook, finish the turn.
  // Safety may route+relay or hard-fail AFTER syncUserInbox — push those ids next.
  const safetyResults = drainHubTurnSafety(config) || [];
  const safetyIds = conversationIdsFromSafetyResults(safetyResults);
  for (const id of safetyIds) {
    try { pushConv(config, id); } catch (_) {}
  }
  const dispatched = dispatchPendingAgents(config) || {};
  const launched = Number(dispatched.launched || 0);
  // Hung-turn watchdog (2026-11-21 incident review): every tick, stop any turn
  // whose lock age exceeds settings.dispatch.turn_timeout_secs (default 45
  // min) and re-queue its mail — a hung CLI used to hold the agent lock forever.
  try { watchdogSweep(config); } catch (_err) { /* never kill the tick loop */ }
  // Periodic recovery sweep (2026-11-21): crash recovery used to run only at
  // boot; a killed wrapper left a phantom running lock until restart. Every
  // ~10 ticks, re-run the recovery core + refresh the model-preflight cache.
  tickCount += 1;
  if (tickCount % 10 === 0) {
    try { runRecoverySweep(config, require("./lib/dispatcher")); } catch (_err) { /* ignore */ }
    // Hub-daemon auto-restart (2026-11-28 freeze review): the warm daemon's
    // socket used to die silently and every hub turn fell back to a cold
    // spawn forever. Cooldown-guarded, best-effort.
    try { require("./lib/dispatcher").ensureHubDaemon(config); } catch (_err) { /* ignore */ }
    try {
      preflight.refreshPreflightCache(config.hub, config._cliJson || {}, config.registry)
        .catch(() => {});
    } catch (_err) { /* ignore */ }
    // CR 2026-11-21 minor: warm the incident-digest cache from the tick loop so
    // /api/health almost never pays the 8 MB log scan synchronously (the hourly
    // TTL expiry used to land on whatever operator opened the console first).
    try { incidentDigest.weeklyIncidentDigest(config.hub); } catch (_err) { /* ignore */ }
  }
  // Launch-ack (and any other same-tick conv mutation) — push by disk stamp.
  // Also covers EXIT-hook child process that mutated conv JSON without broadcast.
  const stampPushed = pushConversationsChangedOnDisk(config);

  const activeChanged = activeKeyNow !== lastPushedActiveKey;
  const hadWork =
    (routed.delivered || 0) > 0 ||
    (routed.quarantined || 0) > 0 ||
    (routed.warnings || 0) > 0 ||
    relayed > 0 ||
    launched > 0 ||
    safetyIds.length > 0 ||
    stampPushed > 0 ||
    activeChanged;

  if (hadWork) {
    logEvent(config.hub, {
      event: 'control_plane_tick',
      duration_ms: Math.round((Date.now() - start) * 100) / 100,
      routed: routed.delivered || 0,
      quarantined: routed.quarantined || 0,
      warnings: routed.warnings || 0,
      launched,
      safety_pushed: safetyIds.length,
      stamp_pushed: stampPushed,
      poll_seconds: config.pollSeconds,
    });
    // Push agent board when lights or agents changed (vs the last PUSHED
    // board — see lastPushedActiveKey above).
    pushState(config);
    lastPushedActiveKey = activeSlugKey(config);
  }
}

// --- Optional TLS (opt-in, self-signed fallback) ---------------------------
// The console gets a secure context (PWA install, clipboard, service worker)
// when served over https. TLS is enabled only when configured:
//   registry settings.control_plane.tls.{enabled,key,cert} or
//   env BIZAGENT_TLS_KEY / BIZAGENT_TLS_CERT.
// When enabled but the key/cert files are missing, a self-signed certificate
// (CN=<hostname>, ~10y) is generated on first start into <hub>/.bizagent/tls/
// (key chmod 0600). With no TLS config the server stays plain HTTP.
function tlsSettings(config) {
  const cp =
    (config.registry && config.registry.settings && config.registry.settings.control_plane) || {};
  return cp.tls || {};
}

function tlsEnabled(config) {
  const tls = tlsSettings(config);
  return Boolean(
    process.env.BIZAGENT_TLS_KEY ||
      process.env.BIZAGENT_TLS_CERT ||
      tls.enabled ||
      tls.key ||
      tls.cert,
  );
}

function generateSelfSignedCert(dir, hostname) {
  fs.mkdirSync(dir, { recursive: true });
  const keyPath = path.join(dir, "tls.key");
  const certPath = path.join(dir, "tls.crt");
  if (fs.existsSync(keyPath) && fs.existsSync(certPath)) return { keyPath, certPath };
  execFileSync(
    "openssl",
    [
      "req", "-x509", "-newkey", "rsa:2048", "-nodes",
      "-keyout", keyPath,
      "-out", certPath,
      "-days", "3650",
      "-subj", `/CN=${hostname}`,
    ],
    { stdio: "ignore" },
  );
  try { fs.chmodSync(keyPath, 0o600); } catch (_err) { /* best effort */ }
  return { keyPath, certPath };
}

function resolveTlsOptions(config) {
  if (!tlsEnabled(config)) return null;
  const tls = tlsSettings(config);
  const keyPath = process.env.BIZAGENT_TLS_KEY || tls.key;
  const certPath = process.env.BIZAGENT_TLS_CERT || tls.cert;
  if (keyPath && certPath && fs.existsSync(keyPath) && fs.existsSync(certPath)) {
    return { key: fs.readFileSync(keyPath), cert: fs.readFileSync(certPath) };
  }
  // TLS enabled but cert material missing/unreadable → self-signed on first start.
  const generated = generateSelfSignedCert(
    path.join(config.hub, ".bizagent", "tls"),
    os.hostname(),
  );
  return {
    key: fs.readFileSync(generated.keyPath),
    cert: fs.readFileSync(generated.certPath),
  };
}

// --- Connect-phone info (QR onboarding) -------------------------------------
// Best LAN-reachable base URL for this control plane, for the "Connect phone"
// QR code (end-of-onboarding + drawer nav). Never localhost: the phone needs
// an address reachable on the same network. Override with BIZAGENT_PUBLIC_URL
// or registry settings.control_plane.public_url (proxy/TLS terminator setups).
function lanIPv4Addresses() {
  const out = [];
  const ifs = os.networkInterfaces();
  for (const name of Object.keys(ifs)) {
    for (const addr of ifs[name] || []) {
      if (addr.internal || addr.family !== "IPv4" || !addr.address) continue;
      out.push(addr.address);
    }
  }
  // Private ranges first (that is what a phone on the same LAN can reach).
  const isPrivate = (ip) => /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(ip);
  out.sort((a, b) => (isPrivate(b) ? 1 : 0) - (isPrivate(a) ? 1 : 0));
  return out;
}

// --- WSL awareness -----------------------------------------------------------
// Inside WSL2 the addresses Node sees belong to the WSL-internal NAT network
// (usually 172.16/12), which a phone on the LAN cannot reach. Detect WSL,
// find the Windows host's LAN IP, and tell mirrored networking (WSL shares
// the Windows adapters — the address works as-is) apart from NAT mode (the
// phone needs a Windows-side netsh portproxy forward).
function isWsl() {
  if (process.env.WSL_DISTRO_NAME || process.env.WSL_INTEROP) return true;
  try {
    return /microsoft/i.test(fs.readFileSync("/proc/version", "utf8"));
  } catch (_err) {
    return false;
  }
}

function windowsHostIPv4s() {
  // PowerShell interop is the only reliable way to see the Windows LAN IP
  // from inside WSL. Try PATH first, then the standard /mnt/c location.
  const script =
    "Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | " +
    "Where-Object { $_.IPAddress -ne '127.0.0.1' -and $_.IPAddress -notlike '169.254.*' } | " +
    "Select-Object -ExpandProperty IPAddress";
  const candidates = [
    "powershell.exe",
    "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe",
  ];
  for (const exe of candidates) {
    try {
      const out = execFileSync(
        exe,
        ["-NoProfile", "-NonInteractive", "-Command", script],
        { timeout: 8000, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] },
      );
      const ips = String(out)
        .split(/\r?\n/)
        .map((s) => s.trim())
        .filter((s) => /^\d{1,3}(\.\d{1,3}){3}$/.test(s));
      if (ips.length) return ips;
    } catch (_err) {
      /* try the next candidate */
    }
  }
  return [];
}

function defaultGatewayIPv4() {
  // /proc/net/route: destination 00000000 = default route; gateway is
  // little-endian hex. On NAT-mode WSL2 this is the Windows host address.
  try {
    const lines = fs.readFileSync("/proc/net/route", "utf8").split("\n");
    for (const line of lines.slice(1)) {
      const cols = line.trim().split(/\s+/);
      if (cols.length < 3 || cols[1] !== "00000000") continue;
      const hex = cols[2];
      if (!/^[0-9a-f]{8}$/i.test(hex)) continue;
      const bytes = [0, 2, 4, 6].map((i) => parseInt(hex.slice(i, i + 2), 16));
      return bytes.reverse().join(".");
    }
  } catch (_err) {
    /* not Linux, or no default route */
  }
  return "";
}

const isWslNatRange = (ip) => /^172\.(1[6-9]|2\d|3[01])\./.test(ip);

function isPrivateIPv4(ip) {
  return /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(ip);
}

function resolvConfNameserver() {
  try {
    const m = fs
      .readFileSync("/etc/resolv.conf", "utf8")
      .match(/^\s*nameserver\s+(\d{1,3}(?:\.\d{1,3}){3})/m);
    return m ? m[1] : "";
  } catch (_err) {
    return "";
  }
}

function connectInfo(config) {
  const scheme = tlsEnabled(config) ? "https" : "http";
  const port = config.port;
  const override =
    process.env.BIZAGENT_PUBLIC_URL ||
    (config.registry &&
      config.registry.settings &&
      config.registry.settings.control_plane &&
      config.registry.settings.control_plane.public_url) ||
    "";
  const addresses = lanIPv4Addresses();
  let url;
  let wsl = false;
  let wslMode = null; // 'mirrored' | 'nat'
  let reachable = true; // can a phone on the LAN open url as-is?
  let hint = "";
  if (override) {
    url = String(override).replace(/\/+$/, "");
  } else if (isWsl()) {
    wsl = true;
    const winIPs = windowsHostIPv4s();
    const localSet = new Set(addresses);
    let mirrored;
    if (winIPs.length) {
      // Mirrored mode: WSL interfaces carry the Windows adapter addresses.
      mirrored = winIPs.some((ip) => localSet.has(ip));
    } else {
      // No PowerShell interop: NAT-mode WSL2 lives in 172.16/12, mirrored
      // mode reuses the (LAN-subnet) Windows addresses.
      mirrored = !addresses.some(isWslNatRange);
    }
    wslMode = mirrored ? "mirrored" : "nat";
    if (mirrored) {
      // The WSL address is the Windows address — same LAN reachability as
      // native Linux; no port forwarding needed.
      const host = addresses[0] || os.hostname();
      const explicitPort = scheme === "https" ? port !== 443 : port !== 80;
      url = `${scheme}://${host}${explicitPort ? `:${port}` : ""}`;
    } else {
      // NAT mode: the phone must hit the Windows host's LAN IP, and Windows
      // must forward the port into WSL. Prefer a private Windows IP outside
      // the WSL NAT range (the vEthernet (WSL) adapter also sits in 172.16/12
      // but is only reachable from WSL itself).
      const hostIP =
        winIPs.find((ip) => isPrivateIPv4(ip) && !isWslNatRange(ip)) ||
        winIPs.find((ip) => isPrivateIPv4(ip)) ||
        defaultGatewayIPv4() ||
        resolvConfNameserver() ||
        "";
      const wslIP = addresses[0] || "";
      if (hostIP && !isWslNatRange(hostIP)) {
        const explicitPort = scheme === "https" ? port !== 443 : port !== 80;
        url = `${scheme}://${hostIP}${explicitPort ? `:${port}` : ""}`;
      } else {
        url = ""; // no trustworthy Windows LAN IP — don't guess one
      }
      reachable = false;
      // Hint is rendered by #connectPhoneStatus (white-space: pre-line), so
      // plain newlines are layout: one-line explanation, then each PowerShell
      // command on its own clearly copyable line, then brief alternatives.
      hint =
        "BizAgent is running inside WSL2 (NAT networking) — a phone on your LAN cannot reach this address until Windows forwards the port.\n" +
        "\n" +
        "Run in an Administrator PowerShell on Windows:\n" +
        "\n" +
        `netsh interface portproxy add v4tov4 listenaddress=0.0.0.0 listenport=${port} connectaddress=${wslIP || "<WSL-IP>"} connectport=${port}\n` +
        `New-NetFirewallRule -DisplayName 'BizAgent' -Direction Inbound -LocalPort ${port} -Protocol TCP -Action Allow\n` +
        "\n" +
        "Alternatives (pick one):\n" +
        "- Switch WSL to mirrored networking — .wslconfig: [wsl2] networkingMode=mirrored\n" +
        "- Or set BIZAGENT_PUBLIC_URL to an address that is already reachable" +
        (url ? "" : "\n\nThe Windows LAN IP could not be detected (PowerShell interop unavailable) — replace the host part with your Windows machine's LAN IP.");
    }
  } else {
    const host = addresses[0] || os.hostname();
    const explicitPort = scheme === "https" ? port !== 443 : port !== 80;
    url = `${scheme}://${host}${explicitPort ? `:${port}` : ""}`;
  }
  return {
    url,
    scheme,
    port,
    hostname: os.hostname(),
    addresses,
    override: Boolean(override),
    wsl,
    wslMode,
    reachable,
    hint,
  };
}

function createServer(config) {
  const tlsOptions = resolveTlsOptions(config);
  const server = (tlsOptions ? https : http).createServer(tlsOptions || {}, (req, res) => {    if (req.url.startsWith("/api/")) {
      handleApi(config, req, res).catch((err) =>
        send(res, 500, { error: err.message }),
      );
      return;
    }
    if (!serveStatic(req, res)) send(res, 404, "not found");
  });
  // Exposed for the startup log in start() (scheme selection).
  server.tlsActive = Boolean(tlsOptions);

  // Attach WebSocket feeds (preferred subscribe model) if 'ws' is available.
  // Auth: same bizagent_session cookie as REST. OSS: full visibility for the sole session.
  if (WebSocket && WebSocket.WebSocketServer) {
    const wss = new WebSocket.WebSocketServer({ noServer: true });

    server.on('upgrade', (req, socket, head) => {
      // Only accept the feeds endpoint; other upgrades (if any) are ignored.
      const u = new URL(req.url, `http://${req.headers.host}`);
      if (u.pathname !== '/ws') {
        socket.write('HTTP/1.1 404 Not Found\r\n\r\n');
        socket.destroy();
        return;
      }
      // Cookie/session auth identical to requireAuth (no body parsing here).
      if (!hasAuth(config.hub)) {
        socket.write('HTTP/1.1 401 Unauthorized\r\n\r\n');
        socket.destroy();
        return;
      }
      const cookies = parseCookies(req.headers.cookie);
      const session = getSession(config.hub, cookies.bizagent_session);
      if (!session) {
        socket.write('HTTP/1.1 401 Unauthorized\r\n\r\n');
        socket.destroy();
        return;
      }
      const username = session.username || 'operator';

      wss.handleUpgrade(req, socket, head, (ws) => {
        const meta = getClientMeta(ws);
        meta.username = username;

        ws.on('message', (data) => {
          let msg;
          try { msg = JSON.parse(String(data)); } catch (_) { return; }
          const { action, feed } = msg || {};
          if (action === 'subscribe' && typeof feed === 'string') {
            if (feed === 'agents') {
              meta.subscribed.add('agents');
              addWsAgentsClient(ws);
              // Immediate snapshot on subscribe (and reconnect)
              try { wsSend(ws, { feed: 'agents', snapshot: currentState(config) }); } catch (_) {}
            } else if (feed.startsWith('conversation:')) {
              const id = feed.slice('conversation:'.length);
              // Conversation visibility gate (OSS = any existing conv).
              // We validate the conv exists for this hub.
              const conv = getConversation(config.hub, id);
              if (!conv) {
                wsSend(ws, { feed, error: 'not found' });
                return;
              }
              meta.subscribed.add(feed);
              addWsConvClient(id, ws);
              try { wsSend(ws, { feed, id, conv }); } catch (_) {}
              // Align stamp so the next tick only pushes on real disk changes.
              rememberPushedConv(id, conv);
            }
          } else if (action === 'unsubscribe' && typeof feed === 'string') {
            meta.subscribed.delete(feed);
            if (feed === 'agents') removeWsAgentsClient(ws);
            else if (feed.startsWith('conversation:')) {
              const id = feed.slice('conversation:'.length);
              removeWsConvClient(id, ws);
            }
          }
        });

        ws.on('close', () => {
          removeWsAgentsClient(ws);
          // Remove from all conv rooms
          for (const [id, set] of wsConvClients.entries()) {
            set.delete(ws);
            if (set.size === 0) wsConvClients.delete(id);
          }
          wsClientMeta.delete(ws);
        });

        // Welcome / ready (client still needs to subscribe)
        wsSend(ws, { feed: 'ready', ok: true });
      });
    });
  }

  return server;
}

function pidFilePath(hub) {
  return path.join(hub, ".bizagent", "control-plane.pid");
}

/** Write our PID so control-plane.sh can manage us even when systemd/nohup started us. */
function writePidFile(hub) {
  try {
    const dir = path.join(hub, ".bizagent");
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(pidFilePath(hub), `${process.pid}\n`, "utf8");
  } catch (_err) {
    // Non-fatal: shell discovery can still find us via /proc.
  }
}

/** Remove the PID file only if it still points at this process. */
function clearPidFile(hub) {
  const file = pidFilePath(hub);
  try {
    const existing = fs.readFileSync(file, "utf8").trim();
    if (existing === String(process.pid)) fs.unlinkSync(file);
  } catch (_err) {
    // absent or unreadable — fine
  }
}

// --- Scoped EADDRINUSE auto-recovery (2026-11-28 hub freeze review) --------
//
// When a control plane cannot bind its port, the port holder is identified
// and classified BEFORE anything is killed:
//   • a bizagent control plane for THIS hub whose heartbeat is fresh → the
//     caller yields (exit 0) so `Restart=on-failure` supervisors stop
//     crash-looping against the healthy process;
//   • a bizagent control plane for THIS hub whose heartbeat is stale (the
//     2026-11-28 wedge: process alive, dispatch loop dead) → takeover: the
//     stale process is terminated (SIGTERM → SIGKILL) and the bind retried;
//   • anything else (foreign process, another hub's control plane) → never
//     touched; the start fails with the operator-facing message.
// Every remediation action is logged to structured.log.

/** Stale-heartbeat threshold for the takeover decision (seconds). */
function cpTakeoverStaleMs() {
  const n = Number(process.env.BIZAGENT_CP_TAKEOVER_STALE_SECS || 180);
  return Math.max(60, Math.min(3600, Number.isFinite(n) ? n : 180)) * 1000;
}

function readProcArgs(pid) {
  try {
    return fs.readFileSync(`/proc/${pid}/cmdline`, "utf8").split("\0").filter(Boolean);
  } catch (_err) {
    return [];
  }
}

function readProcEnv(pid, name) {
  try {
    const text = fs.readFileSync(`/proc/${pid}/environ`, "utf8");
    const m = text.split("\0").find((kv) => kv.startsWith(`${name}=`));
    return m ? m.slice(name.length + 1) : "";
  } catch (_err) {
    return "";
  }
}

/**
 * Find the pid holding a LISTEN socket on `port` (any local address) via
 * /proc/net/tcp(6) inode → /proc/<pid>/fd scan. Returns 0 when unknown.
 */
function findPortHolderPid(port) {
  const portHex = `:${Number(port).toString(16).toUpperCase()}`;
  const inodes = new Set();
  for (const table of ["/proc/net/tcp", "/proc/net/tcp6"]) {
    let text = "";
    try { text = fs.readFileSync(table, "utf8"); } catch (_err) { continue; }
    for (const line of text.split("\n").slice(1)) {
      const parts = line.trim().split(/\s+/);
      // local_address rem_address st ... inode
      if (parts.length < 10 || parts[3] !== "0A") continue;
      if (!parts[1].toUpperCase().endsWith(portHex)) continue;
      const inode = Number(parts[9]);
      if (Number.isFinite(inode) && inode > 0) inodes.add(inode);
    }
  }
  if (inodes.size === 0) return 0;
  let pids;
  try { pids = fs.readdirSync("/proc").filter((d) => /^[0-9]+$/.test(d)); } catch (_err) { return 0; }
  for (const d of pids) {
    let fds;
    try { fds = fs.readdirSync(`/proc/${d}/fd`); } catch (_err) { continue; }
    for (const fd of fds) {
      let link = "";
      try { link = fs.readlinkSync(`/proc/${d}/fd/${fd}`); } catch (_err) { continue; }
      const m = /^socket:\[(\d+)\]$/.exec(link);
      if (m && inodes.has(Number(m[1]))) return Number(d);
    }
  }
  return 0;
}

/**
 * Age (ms) of a process, from /proc/<pid>/stat starttime vs /proc/uptime.
 * Null when unreadable (non-Linux) — callers must treat null as no evidence.
 */
function procStartAgeMs(pid) {
  try {
    const stat = fs.readFileSync(`/proc/${pid}/stat`, "utf8");
    // Field 22 (starttime) sits after the comm field, which may contain spaces.
    const afterComm = stat.slice(stat.lastIndexOf(")") + 2).split(" ");
    const startTicks = Number(afterComm[19]); // field 22 → index 19 after state(1)... comm consumed
    const uptimeSecs = Number(fs.readFileSync("/proc/uptime", "utf8").split(" ")[0]);
    const hz = 100; // CLK_TCK is 100 on every supported Linux
    if (!Number.isFinite(startTicks) || !Number.isFinite(uptimeSecs)) return null;
    return Math.max(0, Math.round((uptimeSecs - startTicks / hz) * 1000));
  } catch (_err) {
    return null;
  }
}

/**
 * Identify a port-holder pid. Pure-ish: filesystem reads only, injectable for
 * tests via the `io` parameter.
 */
function portHolderIdentity(pid, hub, io = {}) {
  const readArgs = io.readArgs || readProcArgs;
  const readEnv = io.readEnv || readProcEnv;
  const heartbeatAge = io.heartbeatAgeMs || ((h) => health.heartbeatAgeMs(h));
  const holderAge = io.holderAgeMs || procStartAgeMs;
  const args = readArgs(pid);
  const isBizagentCp = args.some((a) => a.endsWith("bizagent-control-plane.js")) && args.includes("serve");
  if (!isBizagentCp) return { isBizagentCp: false, hubMatch: false, heartbeatAgeMs: null, holderAgeMs: null };
  let holderHub = "";
  const idx = args.indexOf("--hub");
  if (idx >= 0 && idx + 1 < args.length) holderHub = args[idx + 1];
  if (!holderHub) holderHub = readEnv(pid, "BIZAGENT_HUB");
  const hubMatch = !!holderHub && path.resolve(holderHub) === path.resolve(hub);
  return {
    isBizagentCp: true,
    hubMatch,
    heartbeatAgeMs: hubMatch ? heartbeatAge(hub) : null,
    // How long the holder process itself has been alive — a just-started
    // holder cannot be proven stale (its heartbeat file may still be the dead
    // predecessor's), so the decision core yields on young processes.
    holderAgeMs: hubMatch ? holderAge(pid) : null,
  };
}

/** Pure decision core (exported for tests). */
function portConflictDecision({ isBizagentCp, hubMatch, heartbeatAgeMs, holderAgeMs, staleMs }) {
  if (!isBizagentCp) return "foreign";
  if (!hubMatch) return "foreign_hub";
  // A holder younger than the stale threshold is never proven stale: the
  // heartbeat file on disk may still be the dead predecessor's, so killing on
  // inherited evidence could take out a healthy control plane mid-boot.
  if (holderAgeMs != null && holderAgeMs < staleMs) return "yield";
  // No heartbeat evidence → never kill (a just-started holder has not ticked yet).
  if (heartbeatAgeMs == null) return "yield";
  return heartbeatAgeMs > staleMs ? "takeover" : "yield";
}

function killStaleHolder(pid) {
  try { process.kill(pid, "SIGTERM"); } catch (_err) { return; }
  // Escalate to SIGKILL if the stale process is still alive shortly after.
  const t = setTimeout(() => {
    try {
      process.kill(pid, 0);
      process.kill(pid, "SIGKILL");
    } catch (_err) { /* already gone */ }
  }, 1500);
  if (typeof t.unref === "function") t.unref();
}

/**
 * Resolve an EADDRINUSE conflict for `config`. Returns
 * { action: 'takeover'|'yield'|'foreign', pid, heartbeatAgeMs }.
 * Takeover kills the verified-stale same-hub control plane and logs it.
 */
function resolvePortConflict(config, io = {}) {
  const findPid = io.findPortHolderPid || findPortHolderPid;
  const identity = io.portHolderIdentity || portHolderIdentity;
  const decide = io.portConflictDecision || portConflictDecision;
  const kill = io.killStaleHolder || killStaleHolder;
  const staleMs = io.staleMs || cpTakeoverStaleMs();
  const pid = findPid(config.port);
  if (!pid || pid === process.pid) return { action: "foreign", pid: 0, heartbeatAgeMs: null };
  const id = identity(pid, config.hub);
  const action = decide({ ...id, staleMs });
  if (action === "takeover") {
    try {
      logEvent(config.hub, {
        event: "control_plane_port_takeover",
        status: "ok",
        stale_pid: pid,
        heartbeat_age_ms: Math.round(id.heartbeatAgeMs || 0),
        holder_age_ms: id.holderAgeMs == null ? null : Math.round(id.holderAgeMs),
        port: config.port,
      });
    } catch (_err) { /* ignore */ }
    kill(pid);
  } else if (action === "yield") {
    try {
      logEvent(config.hub, {
        event: "control_plane_start_yielded",
        status: "ok",
        holder_pid: pid,
        heartbeat_age_ms: id.heartbeatAgeMs == null ? null : Math.round(id.heartbeatAgeMs),
        port: config.port,
      });
    } catch (_err) { /* ignore */ }
  }
  return { action, pid, heartbeatAgeMs: id.heartbeatAgeMs };
}

function start(hubInput) {
  const config = loadRuntimeConfig(hubInput);
  const server = createServer(config);
  ensureHubRuntimePrompt(config.hub);
  // Main-process push hook: safety net / spawn exit handler mutations broadcast
  // immediately. EXIT-trap child processes do not register this (empty client sets).
  setOnConversationMutated((_hub, id) => {
    try { pushConv(config, id); } catch (_) {}
  });
  // Crash resilience: checkpoint state + log before any exit path (SIGKILL
  // excepted — accepted data loss). unhandledRejection logs and keeps serving.
  registerCrashHandlers(config);
  const clear = () => clearPidFile(config.hub);
  process.once("exit", clear);
  process.once("SIGINT", () => {
    try {
      logEvent(config.hub, { event: "control_plane_shutdown", signal: "SIGINT" });
    } catch (_err) { /* ignore */ }
    clear();
    process.exit(130);
  });
  process.once("SIGTERM", () => {
    try {
      logEvent(config.hub, { event: "control_plane_shutdown", signal: "SIGTERM" });
    } catch (_err) { /* ignore */ }
    clear();
    process.exit(143);
  });
  // Boot sequence (2026-11-28 hub freeze review): recovery, the pidfile, the
  // dispatch tick loop and the in-process health timer run ONLY after the
  // server has successfully bound its port. Previously they ran before
  // listen(), so a process that was about to lose the EADDRINUSE race still
  // ran startup recovery (clearing the live control plane's locks and
  // re-queueing its dispatches), wrote the pidfile and refreshed the
  // heartbeat — mutating live state and spoofing the health signals while a
  // supervisor crash-looped against the port holder every few seconds.
  const bootAfterListen = () => {
    // Reconcile state a crashed previous process left behind (pending turns,
    // unrouted outbox mail, stale locks/pidfiles, interrupted dispatches).
    // Runs before writePidFile so a stale predecessor pidfile is still visible.
    runStartupRecovery(config, require("./lib/dispatcher"));
    // One-time-per-boot filename migration (2026-12-11 operator decision):
    // rename legacy epoch-ms v2 mail filenames to the human-readable UTC stamp
    // format on the live pending surfaces (outbox, inboxes, deferred,
    // form-requests). Runs only while the stamp-emission flag is on — the same
    // window in which writers emit stamps — so a directory never mixes the two
    // formats for longer than one boot. Archives/quarantine are historical
    // record and untouched.
    try {
      const mailFormat = require("./lib/mail-format");
      if (mailFormat.stampFilenamesEnabled(config.hub)) {
        const migrated = mailFormat.migrateEpochMailFilenames([
          path.join(config.hub, "outbox"),
          path.join(config.hub, "inbox"),
          path.join(config.hub, ".bizagent", "deferred"),
          path.join(config.hub, ".bizagent", "form-requests"),
          ...(() => {
            try {
              return fs.readdirSync(path.join(config.hub, "agents"), { withFileTypes: true })
                .filter((e) => e.isDirectory())
                .map((e) => path.join(config.hub, "agents", e.name, "inbox"));
            } catch (_err) {
              return [];
            }
          })(),
        ]);
        if (migrated > 0) {
          logEvent(config.hub, { event: "mail_filename_stamp_migration", renamed: migrated });
        }
      }
    } catch (_err) { /* never block boot over a rename sweep */ }
    // Own the pidfile for the lifetime of this process (systemd, nohup, or bare node).
    writePidFile(config.hub);
    runTick(config);
    // Honor settings.dispatch.poll_seconds (default 2; was previously hard-coded).
    const pollMs = Math.max(1000, Math.min(30000, Number(config.pollSeconds || 2) * 1000));
    setInterval(() => {
      refreshRuntimeConfig(config);
      runTick(config);
    }, pollMs);
    // --- In-process watchdog (survival instinct layer 1, every ~45s). ---
    // Cheap statfs/os checks + health files + emergency mitigation. The
    // out-of-process timer (scripts/install-health-timer.sh) covers the case
    // where this process cannot start at all.
    const healthTick = () => {
      try {
        const report = health.runHealthCheck(config.hub, { mitigate: true });
        if (report && report.level !== "ok") {
          console.warn(`${new Date().toISOString()} health: ${report.level} — see logs/health.json`);
        }
        // Paid-provider probe while the Ollama fallback flag is active: a
        // successful probe clears `provider_fallback_active` (banner + health).
        if (ollamaFallback.isFallbackActive(config.hub)) {
          ollamaFallback.probePaidProvider(config.hub).catch(() => {});
        }
      } catch (_err) { /* never kill the tick loop over health */ }
    };
    healthTick();
    setInterval(healthTick, 45 * 1000);
    // GC / event-loop pause observability (2026-12-04 log-viewer stall
    // investigation): logs gc_pause / event_loop_stall events to
    // structured.log so multi-second UI stalls can be attributed to Node GC
    // vs other event-loop blocking. Monitoring only — never tunes GC.
    try {
      require("./lib/gc-watch").startGcWatch(config.hub, logEvent);
    } catch (_err) { /* monitoring must never break boot */ }
    // Optional local overlay modules (private installs only — the public
    // framework ships none): .bizagent/overlay-modules.json lists entries
    // "<module-path>#<exportName>" (module path relative to the hub root;
    // "#<exportName>" optional, default export when absent). Each is started
    // at boot with (hub, logEvent). A missing/invalid list is a no-op and a
    // failing module is logged — never breaks boot. See docs/NEVER-PUBLIC.md
    // (private-only overlay arrangement).
    try {
      const overlayList = JSON.parse(
        fs.readFileSync(path.join(config.hub, ".bizagent", "overlay-modules.json"), "utf8")
      );
      for (const entry of Array.isArray(overlayList) ? overlayList : []) {
        try {
          const hash = String(entry).indexOf("#");
          const modPath = hash === -1 ? String(entry) : String(entry).slice(0, hash);
          const fnName = hash === -1 ? "" : String(entry).slice(hash + 1);
          let mod = require(path.resolve(config.hub, modPath));
          if (fnName) mod = mod[fnName];
          if (typeof mod === "function") mod(config.hub, logEvent);
          else throw new Error("overlay export is not a function");
        } catch (err) {
          logEvent({ event: "overlay_module_error", module: String(entry), error: (err && err.message) || String(err) });
        }
      }
    } catch (_err) { /* no overlay list — no-op */ }
    // Short-term memory tier indexer (settings.short_term_memory, on by
    // default): a cursor-driven ~60s background pass over agent→hub summary
    // mail, journal entries, and session-memory appends into
    // knowledge-stack/short-term/ (cards + recency INDEX.md). No model
    // calls; never breaks boot.
    try {
      require("./lib/short-term-memory").startShortTermMemory(config.hub, logEvent);
    } catch (_err) { /* optional integration must never break boot */ }
  };
  // Listen errors (port busy, permissions, ...) previously fell through to the
  // uncaughtException crash handler, which only writes a structured-log event —
  // the console/server log stayed empty and a fresh install looked broken with
  // no diagnosable reason. Surface the common cases directly.
  //
  // Event taxonomy (2026-11-21 incident review): a keep-alive loop retrying a
  // busy port logged a full `status:"error"` control_plane_start event every
  // attempt — ~15.4k false errors in one week drowned the real incidents in
  // /api/observability. The FIRST failure still logs as an error; repeats of
  // the same code within an hour log as `control_plane_start_retry` with
  // status "retry" (never counted as errors).
  // Scoped EADDRINUSE auto-recovery (2026-11-28 hub freeze review).
  //
  // Event taxonomy (2026-11-21 incident review): a keep-alive loop retrying a
  // busy port logged a full `status:"error"` control_plane_start event every
  // attempt — ~15.4k false errors in one week drowned the real incidents in
  // /api/observability. The FIRST failure still logs as an error; repeats of
  // the same code within an hour log as `control_plane_start_retry` with
  // status "retry" (never counted as errors).
  let listenAttempts = 0;
  const onListening = () => {
    const scheme = server.tlsActive ? "https" : "http";
    const bindUrl = `${scheme}://${config.host}:${config.port}`;
    const openUrl = config.host === '0.0.0.0' ? `${scheme}://localhost:${config.port}` : bindUrl;
    const logLine = openUrl !== bindUrl
      ? `bizagent-control-plane listening on ${config.host}:${config.port} poll=${config.pollSeconds}s (open ${openUrl})`
      : `bizagent-control-plane listening on ${bindUrl} poll=${config.pollSeconds}s`;

    logEvent(config.hub, {
      event: 'control_plane_start',
      status: 'ok',
      host: config.host,
      port: config.port,
      poll_seconds: config.pollSeconds,
      bind_url: bindUrl,
      tls: Boolean(server.tlsActive)
    });
    console.log(`${new Date().toISOString()} ${logLine}`);
    // State mutation (recovery / pidfile / tick loop / health timer) starts
    // only once this process actually owns the port.
    bootAfterListen();
  };
  const beginListen = () => {
    listenAttempts += 1;
    server.listen(config.port, config.host, onListening);
  };
  server.on('error', (err) => {
    const detail = (err && (err.stack || err.message)) || String(err);
    const code = (err && err.code) || 'listen_error';
    const dedupeFile = path.join(config.hub, ".bizagent", "start-error-dedupe.json");
    let repeat = false;
    try {
      let prev = {};
      try { prev = JSON.parse(fs.readFileSync(dedupeFile, "utf8")); } catch (_e) { /* first */ }
      const now = Date.now();
      if (prev && prev.code === code && now - Number(prev.ts || 0) < 60 * 60 * 1000) {
        repeat = true;
        prev.count = Number(prev.count || 0) + 1;
        prev.ts = now;
      } else {
        prev = { code, ts: now, count: 1 };
      }
      fs.mkdirSync(path.dirname(dedupeFile), { recursive: true });
      fs.writeFileSync(dedupeFile, JSON.stringify(prev), "utf8");
    } catch (_err) { /* best-effort */ }
    try {
      logEvent(config.hub, repeat
        ? {
          event: 'control_plane_start_retry',
          status: 'retry',
          error: code,
          message: String(err && err.message || detail).slice(0, 300),
          host: config.host,
          port: config.port,
        }
        : {
          event: 'control_plane_start',
          status: 'error',
          error: code,
          message: String(err && err.message || detail).slice(0, 300),
          host: config.host,
          port: config.port,
        });
    } catch (_err) { /* never block the error report on logging */ }
    if (err && err.code === 'EADDRINUSE') {
      const resolution = resolvePortConflict(config);
      if (resolution.action === 'takeover') {
        console.error(`${new Date().toISOString()} bizagent-control-plane: port ${config.host}:${config.port} was held by stale control plane pid ${resolution.pid} (heartbeat ${Math.round((resolution.heartbeatAgeMs || 0) / 1000)}s stale) — terminated it; retrying bind.`);
        if (listenAttempts <= 3) {
          setTimeout(beginListen, 1000);
          return;
        }
        console.error('  Retry limit reached — giving up so a supervisor loop cannot spin forever.');
        process.exit(1);
      }
      if (resolution.action === 'yield') {
        // A healthy control plane for this hub already owns the port (typical
        // dual-supervisor setup: systemd unit + nohup/cron keep-alive).
        // Exit 0 so `Restart=on-failure` supervisors stop crash-looping —
        // exiting 1 here used to produce an endless EADDRINUSE retry storm
        // whose members each ran startup recovery against the live process.
        console.error(`${new Date().toISOString()} bizagent-control-plane: port ${config.host}:${config.port} already served by healthy control plane pid ${resolution.pid} — yielding (exit 0).`);
        process.exit(0);
      }
      console.error(`${new Date().toISOString()} bizagent-control-plane: cannot listen on ${config.host}:${config.port} — port already in use.`);
      console.error('  Another process (often a control plane from a previous install) is bound to it.');
      console.error('  Fix: stop that process, or change the port — BIZAGENT_PORT env var or registry.json settings.control_plane.port — then start again.');
      process.exit(1);
    } else {
      console.error(`${new Date().toISOString()} bizagent-control-plane: server error: ${detail}`);
      process.exit(1);
    }
  });
  beginListen();
  return server;
}

if (require.main === module) {
  start(process.argv[2]);
}

module.exports = {
  conversationIdsFromSafetyResults,
  createServer,
  findPortHolderPid,
  portConflictDecision,
  portHolderIdentity,
  procStartAgeMs,
  pushConv,
  pushConversationsChangedOnDisk,
  resolvePortConflict,
  runTick,
  start,
};
