let currentConversation = null;
let needsSetup = false;
/** Detect conversation changes even when message count is unchanged
 *  (e.g. launch-ack stripped + hub reply appended → same length). */
let lastConversationStamp = '';
let lastAgentsJson = '';
let titleSet = false;
/** Persisted console display name (never Operator/CEO). */
let displayName = '';
/** Event-driven connections. Prefer WebSocket feeds (subscribe model). SSE kept as fallback. */
let stateSource = null;
let convSource = null;
let ws = null;
let wsReady = false;
let subscribedAgents = false;
let subscribedConv = null; // conv id we are currently subscribed to over WS
/** Pending composer attachments (File objects before upload). */
let pendingAttachFiles = [];
/** Last agents snapshot for recipient dropdown. */
let lastAgentsList = [];
/** Live thinking log: streams an in-flight turn's output in place of the launch-ack. */
let thinkingSource = null;
let thinkingConv = null;
let thinkingAck = null; // identity (created_at) of the launch-ack currently streamed
let thinkingDone = null; // { conv, ack, at } — suppress immediate reopen after done

// UI polling gate for push test. Polling for /api/state and conversation history is OFF by default.
// WS subscribe/push is the preferred and only driver when this flag is off (default).
// Enable (re-enable polling): localStorage.setItem('BIZAGENT_UI_POLL','1'); location.reload()
// Or one-shot enable: add ?poll=1 to the URL.
// To force OFF again: localStorage.removeItem('BIZAGENT_UI_POLL'); location.reload()
// Safe accessors for non-browser test environments.
const __loc = (typeof location !== 'undefined' ? location : { search: '', protocol: 'http:' });
const __search = (typeof URLSearchParams !== 'undefined' ? new URLSearchParams(__loc.search || '') : { get: () => null });
const __storage = (typeof localStorage !== 'undefined' ? localStorage : { getItem: () => null });

const UI_POLL_ENABLED =
  __search.get('poll') === '1' ||
  __storage.getItem('BIZAGENT_UI_POLL') === '1';

// Last-resort polling (never bricks chat). Fires only when NO live push channel exists
// (no WS and no SSE). UI_POLL_ENABLED forces polling even alongside push (for verification).
const FORCE_POLL = UI_POLL_ENABLED;

function conversationPollStamp(conv) {
  const messages = conv && Array.isArray(conv.messages) ? conv.messages : [];
  const last = messages[messages.length - 1];
  // updated_at alone is enough for normal saves; last-message fields catch
  // any same-second edge cases and make the stamp self-explanatory in tests.
  const lastPart = last
    ? `${last.role || ''}|${last.kind || ''}|${last.created_at || ''}|${String(last.content || '').length}`
    : '';
  return `${conv && conv.updated_at ? conv.updated_at : ''}\0${messages.length}\0${lastPart}`;
}

function setNavDrawerOpen(open) {
  const drawer = document.getElementById('navDrawer');
  const backdrop = document.getElementById('navDrawerBackdrop');
  const toggle = document.getElementById('navDrawerToggle');
  if (!drawer || !backdrop || !toggle) return;
  const next = !!open;
  drawer.hidden = !next;
  backdrop.hidden = !next;
  toggle.setAttribute('aria-expanded', next ? 'true' : 'false');
  toggle.setAttribute('aria-label', next ? 'Close menu' : 'Open menu');
  document.body.classList.toggle('nav-drawer-open', next);
}

function bindNavDrawer() {
  const toggle = document.getElementById('navDrawerToggle');
  const closeBtn = document.getElementById('navDrawerClose');
  const backdrop = document.getElementById('navDrawerBackdrop');
  const drawer = document.getElementById('navDrawer');
  if (!toggle || toggle.dataset.bound === '1') return;
  toggle.dataset.bound = '1';
  toggle.addEventListener('click', () => {
    const drawerEl = document.getElementById('navDrawer');
    setNavDrawerOpen(!!(drawerEl && drawerEl.hidden));
  });
  if (closeBtn) closeBtn.addEventListener('click', () => setNavDrawerOpen(false));
  if (backdrop) backdrop.addEventListener('click', () => setNavDrawerOpen(false));
  if (drawer) {
    drawer.addEventListener('click', (event) => {
      const target = event.target;
      if (!target || !target.closest) return;
      if (target.closest('#ttsToggle')) return;
      if (target.closest('#concurrencyToggle')) return;
      if (target.closest('a.nav-drawer-link, button')) setNavDrawerOpen(false);
    });
  }
  document.addEventListener('keydown', (event) => {
    if (event.key === 'Escape') setNavDrawerOpen(false);
  });
}

function setAuthStatus(message, kind = 'neutral') {
  const status = document.getElementById('authStatus');
  status.textContent = message;
  status.dataset.kind = kind;
}

function setAuthenticated(isAuthenticated, message) {
  document.getElementById('authPanel').hidden = isAuthenticated;
  document.getElementById('logout').hidden = !isAuthenticated;
  document.getElementById('editDisplayName').hidden = !isAuthenticated;
  const companyBtn = document.getElementById('companyFilesBtn');
  if (companyBtn) companyBtn.hidden = !isAuthenticated;
  const libraryBtn = document.getElementById('libraryBtn');
  if (libraryBtn) libraryBtn.hidden = !isAuthenticated;
  const thinkingLogsBtn = document.getElementById('thinkingLogsBtn');
  if (thinkingLogsBtn) thinkingLogsBtn.hidden = !isAuthenticated;
  const ttsBtn = document.getElementById('ttsToggle');
  if (ttsBtn) ttsBtn.hidden = !isAuthenticated;
  const concurrencyBtn = document.getElementById('concurrencyToggle');
  if (concurrencyBtn) concurrencyBtn.hidden = !isAuthenticated;
  const connectPhoneBtn = document.getElementById('connectPhoneBtn');
  if (connectPhoneBtn) connectPhoneBtn.hidden = !isAuthenticated;
  if (isAuthenticated) refreshConcurrencyToggle();
  if (!isAuthenticated) {
    document.getElementById('namePanel').hidden = true;
    hideCompanyModal();
    stopTtsSpeech({ hard: true });
  }
  setAuthStatus(message || (isAuthenticated ? 'Signed in' : 'Login required'), isAuthenticated ? 'ok' : 'warn');
}

function setNameStatus(message, kind = 'neutral') {
  const status = document.getElementById('nameStatus');
  if (!message) {
    status.hidden = true;
    status.textContent = '';
    return;
  }
  status.hidden = false;
  status.textContent = message;
  status.dataset.kind = kind;
}

function messageAuthorLabel(msg) {
  if (msg.role === 'user') return displayName || 'You';
  if (msg.role === 'status') return '';
  return 'Hub';
}

/** Time-only stamp for chat bubbles (no date). Empty if created_at missing/invalid. */
function messageTimeLabel(msg) {
  const raw = msg && msg.created_at;
  if (!raw) return '';
  const d = new Date(raw);
  if (Number.isNaN(d.getTime())) return '';
  try {
    return d.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' });
  } catch (_) {
    // Fallback HH:MM local
    const h = d.getHours();
    const m = String(d.getMinutes()).padStart(2, '0');
    const h12 = h % 12 || 12;
    const ampm = h < 12 ? 'AM' : 'PM';
    return `${h12}:${m} ${ampm}`;
  }
}

function setSetupMode(isSetup) {
  needsSetup = isSetup;
  document.getElementById('setupHint').hidden = !isSetup;
  document.getElementById('login').textContent = isSetup ? 'Create login' : 'Login';
  document.getElementById('password').autocomplete = isSetup ? 'new-password' : 'current-password';
}

// Safe-mode quiet note: one status line instead of a per-call error storm.
// Reset by the health poll once the hub reports it left safe mode.
let safeModeNoteShown = false;

function showSafeModeNote() {
  if (safeModeNoteShown) return;
  safeModeNoteShown = true;
  setAuthStatus('Hub in safe mode — chat remains available; other actions are paused', 'warn');
}

async function api(path, options = {}) {
  const res = await fetch(path, {
    headers: { 'Content-Type': 'application/json', ...(options.headers || {}) },
    ...options,
  });
  if (res.status === 401) {
    const bodyText = await res.text();
    let errorType = 'login required';
    try {
      const body = JSON.parse(bodyText);
      errorType = body.error || errorType;
    } catch (_err) { /* keep default */ }
    if (errorType === 'setup required') {
      setSetupMode(true);
      setAuthenticated(false, 'First run — create your login below');
      throw new Error(errorType);
    }
    const message = path === '/api/login' ? 'Credentials were not accepted' : 'Login required';
    setAuthenticated(false, message);
    throw new Error(message);
  }
  if (!res.ok) {
    const bodyText = await res.text();
    let body = null;
    try { body = JSON.parse(bodyText); } catch (_err) { /* plain text body */ }
    // Safe-mode 503: downgrade to one quiet status note instead of a per-call
    // error storm. The thrown error is quiet so non-critical callers that
    // surface err.message stay calm too.
    if (res.status === 503 && body && body.safe_mode) {
      showSafeModeNote();
      throw new Error('hub in safe mode — chat remains available');
    }
    let message = bodyText || 'Request failed';
    if (body) message = body.error || message;
    throw new Error(message);
  }
  return res.json();
}

function relativeTime(ms) {
  const diff = Date.now() - ms;
  const m = Math.round(diff / 60000);
  if (m < 1) return 'just now';
  if (m < 60) return `${m}m ago`;
  const h = Math.round(m / 60);
  if (h < 24) return `${h}h ago`;
  return `${Math.round(h / 24)}d ago`;
}

// --- Agent rail: expand state + LLM provider/model dialog ---
const expandedAgentSlugs = new Set();
let pendingAgentConfig = null; // { slug, agentName, provider, model }
let cliModelsCache = null; // { clis/providers, cliModels, labels, defaultModel }

// Live model lists are fetched per provider through the control plane
// (server-side saved key). Short cache so reopening the modal is instant.
const MODEL_CUSTOM_VALUE = '__custom__';
const LIVE_MODELS_TTL_MS = 60000;
let liveModelsCache = {}; // provider -> { fetchedAt, payload }
let modelListLoading = false; // true while a live list request is in flight

function resetModelCustomInput() {
  const input = document.getElementById('modalModelCustom');
  if (input) input.value = '';
}

function setModelCustomInput(visible, focus) {
  const input = document.getElementById('modalModelCustom');
  if (!input) return;
  input.hidden = !visible;
  if (visible && focus) input.focus();
}

async function fetchProviderModels(provider, force = false) {
  if (!provider) return null;
  const cached = liveModelsCache[provider];
  if (!force && cached && Date.now() - cached.fetchedAt < LIVE_MODELS_TTL_MS) {
    return cached.payload;
  }
  const payload = await api('/api/provider-models?provider=' + encodeURIComponent(provider));
  liveModelsCache[provider] = { fetchedAt: Date.now(), payload };
  return payload;
}

// BeakerNet plug-and-play catalog (engine commit ce12d91): the :8901 engine
// exposes GET /v1/catalog (richer than /v1/models — availability, caveats,
// the currently-selected entry) and POST /v1/catalog/select (synchronous
// switch; a 27B cold load takes ~4-5 min). Both are proxied through the
// control plane because the engine is loopback-only. The agent-config modal
// prefers the catalog for the beakernet provider and falls back to the
// generic provider-models path when the engine does not answer.
let beakernetCatalog = null; // last successful /api/beakernet/catalog body

async function fetchBeakernetCatalog() {
  const data = await api('/api/beakernet/catalog');
  if (data && data.catalog) beakernetCatalog = data.catalog;
  return data;
}

// Native <select> popups are rendered by the browser/OS and size themselves
// to the longest option text (up to the full viewport width) — CSS on the
// page cannot contain them. A long catalog label ("name — description ⚠
// caveats") therefore made the Model dropdown's option list span the whole
// screen. Cap every option label; the full caveats still surface in the
// modal status line (showCatalogCaveats) and descriptions are display-only.
const MODEL_OPTION_LABEL_MAX = 96;

function truncateOptionLabel(label) {
  const s = String(label == null ? '' : label);
  if (s.length <= MODEL_OPTION_LABEL_MAX) return s;
  return s.slice(0, MODEL_OPTION_LABEL_MAX - 1).trimEnd() + '…';
}

function catalogOptionLabel(item) {
  let label = (item && (item.display_name || item.id)) || '';
  const desc = String((item && item.description) || '').trim();
  if (desc) label += ' — ' + desc;
  const caveats = item && Array.isArray(item.caveats) ? item.caveats.filter(Boolean) : [];
  if (caveats.length) label += ' ⚠ ' + caveats.join(' · ');
  if (item && item.available === false) label += ' (unavailable)';
  return truncateOptionLabel(label);
}

function showCatalogCaveats(select) {
  const status = document.getElementById('modalStatus');
  if (!status) return;
  const opt = select && select.selectedOptions && select.selectedOptions[0];
  const caveats = opt && opt.dataset && opt.dataset.caveats ? JSON.parse(opt.dataset.caveats) : [];
  if (caveats.length) {
    status.hidden = false;
    status.textContent = '⚠ ' + caveats.join(' · ');
    status.dataset.kind = 'warn';
  } else if (status.dataset.kind === 'warn' && status.textContent.startsWith('⚠')) {
    status.hidden = true;
    status.textContent = '';
  }
}

function fillCatalogSelect(catalog, currentModel) {
  const select = document.getElementById('modalModelSelect');
  if (!select) return;
  select.innerHTML = '';
  const items = (catalog && Array.isArray(catalog.data)) ? catalog.data : [];
  const usable = items.filter((m) => m && m.id);
  for (const item of usable) {
    const opt = document.createElement('option');
    opt.value = item.id;
    opt.textContent = catalogOptionLabel(item);
    const caveats = Array.isArray(item.caveats) ? item.caveats.filter(Boolean) : [];
    if (caveats.length) opt.dataset.caveats = JSON.stringify(caveats);
    if (item.available === false) opt.disabled = true;
    // Engine-selected entry wins (it is what the engine serves right now);
    // otherwise keep the agent's saved model selectable.
    if (item.selected === true || (!usable.some((m) => m.selected === true) && item.id === currentModel)) {
      opt.selected = true;
    }
    select.appendChild(opt);
  }
  // Manual entry stays available (e.g. the engine is mid-load and reports no
  // catalog); a bad id surfaces as model_not_found with the valid list.
  const custom = document.createElement('option');
  custom.value = MODEL_CUSTOM_VALUE;
  custom.textContent = 'Custom model…';
  select.appendChild(custom);
  if (usable.length === 0) {
    select.value = MODEL_CUSTOM_VALUE;
    setModelCustomInput(true);
  } else {
    setModelCustomInput(select.value === MODEL_CUSTOM_VALUE);
  }
  if (select.dataset.catalogBound !== '1') {
    select.dataset.catalogBound = '1';
    select.addEventListener('change', () => showCatalogCaveats(select));
  }
  showCatalogCaveats(select);
}

function formatPrice(n) {
  if (n == null || !Number.isFinite(n)) return null;
  const v = n >= 100 ? n.toFixed(0) : n >= 1 ? n.toFixed(2) : Number(n.toPrecision(3));
  return '$' + v;
}

// Dropdown label: real display name from the provider API, plus cost when
// the API reports pricing (omitted gracefully otherwise).
function modelOptionLabel(model) {
  let label = (model && (model.name || model.id)) || '';
  const pricing = model && model.pricing;
  if (pricing && (pricing.input != null || pricing.output != null)) {
    const inP = formatPrice(pricing.input);
    const outP = formatPrice(pricing.output);
    const cost = inP && outP
      ? (inP + ' in / ' + outP + ' out per 1M tokens')
      : (inP || outP) + ' per 1M tokens';
    label = label + ' — ' + cost;
  }
  return truncateOptionLabel(label);
}

// Experiment (2026-09-04): render the model dropdown sorted descending —
// Z→A, case-insensitive, by display name. Applies to every list path (live
// provider lists and the static cli.json fallback). Flip the constant to
// false to restore the provider's natural order.
const MODEL_SORT_DESCENDING = true;

function modelSortName(model) {
  return String((model && (model.name || model.id)) || '');
}

function compareModelsDescending(a, b) {
  return modelSortName(b).localeCompare(modelSortName(a), undefined, { sensitivity: 'base' });
}

// Placeholder option while the live list loads (or as an empty state).
function setModelSelectMessage(text) {
  const select = document.getElementById('modalModelSelect');
  if (!select) return;
  select.innerHTML = '';
  const opt = document.createElement('option');
  opt.value = '';
  opt.textContent = text;
  select.appendChild(opt);
  setModelCustomInput(false);
}

function fillModelSelect(models, selected) {
  const select = document.getElementById('modalModelSelect');
  if (!select) return;
  select.innerHTML = '';
  const list = (Array.isArray(models) ? models : []).filter((m) => m && m.id);
  if (selected && !list.some((m) => m.id === selected)) {
    // Keep the saved model selectable even if the live list changed.
    list.unshift({ id: selected, name: selected, pricing: null });
  }
  if (MODEL_SORT_DESCENDING) list.sort(compareModelsDescending);
  for (const model of list) {
    const opt = document.createElement('option');
    opt.value = model.id;
    opt.textContent = modelOptionLabel(model);
    if (model.id === selected) opt.selected = true;
    select.appendChild(opt);
  }
  // Manual model entry stays available for providers without a list.
  const custom = document.createElement('option');
  custom.value = MODEL_CUSTOM_VALUE;
  custom.textContent = 'Custom model…';
  select.appendChild(custom);
  if (list.length === 0) {
    select.value = MODEL_CUSTOM_VALUE;
    setModelCustomInput(true);
  } else {
    setModelCustomInput(select.value === MODEL_CUSTOM_VALUE);
  }
}

async function loadCliModels(force = false) {
  if (!force && cliModelsCache) return cliModelsCache;
  const data = await api('/api/cli-models');
  const providers = Array.isArray(data.providers)
    ? data.providers
    : (Array.isArray(data.clis) ? data.clis : []);
  cliModelsCache = {
    clis: providers,
    providers,
    cliModels: data.cliModels && typeof data.cliModels === 'object'
      ? data.cliModels
      : (data.providerModels || {}),
    labels: data.labels && typeof data.labels === 'object' ? data.labels : {},
    defaultModel: data.defaultModel || '',
  };
  return cliModelsCache;
}

function fillSelect(select, options, selected, labels) {
  select.innerHTML = '';
  const values = Array.isArray(options) ? options.slice() : [];
  if (selected && !values.includes(selected)) values.unshift(selected);
  if (values.length === 0) {
    const opt = document.createElement('option');
    opt.value = '';
    opt.textContent = '(none available)';
    select.appendChild(opt);
    return;
  }
  const labelMap = labels && typeof labels === 'object' ? labels : {};
  for (const value of values) {
    const opt = document.createElement('option');
    opt.value = value;
    opt.textContent = labelMap[value] || value;
    if (value === selected) opt.selected = true;
    select.appendChild(opt);
  }
}

async function refreshModelOptionsForCli() {
  const cliSelect = document.getElementById('modalCliSelect');
  if (!pendingAgentConfig || !cliSelect) return;
  const provider = cliSelect.value;
  const status = document.getElementById('modalStatus');
  const currentModel = pendingAgentConfig.model || '';
  modelListLoading = true;
  setModelSelectMessage('Loading models…');
  // Beakernet engine: prefer the rich /v1/catalog (availability, caveats,
  // engine-selected entry) over the plain /v1/models list.
  if (provider === 'beakernet') {
    try {
      const data = await fetchBeakernetCatalog();
      modelListLoading = false;
      // Modal/provider changed while we were loading — don't clobber it.
      if (!pendingAgentConfig || !cliSelect.isConnected || cliSelect.value !== provider) return;
      fillCatalogSelect(data && data.catalog, currentModel);
      return;
    } catch (_err) {
      // Engine unreachable — fall through to the generic provider path
      // (static cli.json list + the standard unavailable warning).
    }
  }
  let payload = null;
  try {
    payload = await fetchProviderModels(provider);
  } catch (_err) {
    payload = null; // fall back to the static curated list below
  }
  modelListLoading = false;
  // Modal/provider changed while we were loading — don't clobber it.
  if (!pendingAgentConfig || !cliSelect.isConnected || cliSelect.value !== provider) return;
  let models = payload && Array.isArray(payload.models) ? payload.models : [];
  let source = payload ? String(payload.source || '') : '';
  if (models.length === 0) {
    // Fallback: curated static list from cli.json (ships with providers).
    const staticModels = (cliModelsCache && cliModelsCache.cliModels
      && cliModelsCache.cliModels[provider]) || [];
    models = staticModels.map((id) => ({ id, name: id, pricing: null }));
    if (staticModels.length) source = 'fallback';
  }
  fillModelSelect(models, currentModel);
  if (status) {
    if (source === 'fallback') {
      status.hidden = false;
      status.textContent = 'Live model list unavailable — showing the saved list; pick Custom model… to type one.';
      status.dataset.kind = 'warn';
    } else if (source === 'live') {
      status.hidden = true;
      status.textContent = '';
    }
  }
}

async function showAgentConfigModal(agent) {
  const provider = agent.provider || agent.cliName || '';
  pendingAgentConfig = {
    slug: agent.slug,
    agentName: agent.agentName || agent.slug,
    provider,
    cliName: provider,
    // Roster may show "(unset)" when no product/default model is configured.
    model: agent.model && agent.model !== '(unset)' ? agent.model : '',
  };
  const modal = document.getElementById('configModal');
  const title = document.getElementById('modalTitle');
  const status = document.getElementById('modalStatus');
  const cliSelect = document.getElementById('modalCliSelect');
  const modelSelect = document.getElementById('modalModelSelect');
  if (!modal || !cliSelect || !modelSelect) return;

  title.textContent = `LLM & model — ${pendingAgentConfig.agentName}`;
  if (status) {
    status.hidden = true;
    status.textContent = '';
  }

  try {
    await loadCliModels(true);
  } catch (err) {
    if (status) {
      status.hidden = false;
      status.textContent = err.message || 'Failed to load LLMs';
      status.dataset.kind = 'warn';
    }
  }

  const clis = (cliModelsCache && (cliModelsCache.providers || cliModelsCache.clis)) || [];
  fillSelect(cliSelect, clis, pendingAgentConfig.provider, cliModelsCache && cliModelsCache.labels);
  resetModelCustomInput();
  // Fire-and-forget: the modal opens immediately with a Loading… placeholder.
  refreshModelOptionsForCli().catch(() => {});
  modal.hidden = false;
  cliSelect.focus();
}

function hideAgentConfigModal() {
  const modal = document.getElementById('configModal');
  if (modal) modal.hidden = true;
  pendingAgentConfig = null;
  modelListLoading = false;
  setModelCustomInput(false);
  resetModelCustomInput();
  const status = document.getElementById('modalStatus');
  if (status) {
    status.hidden = true;
    status.textContent = '';
  }
}

async function saveAgentConfigModal() {
  if (!pendingAgentConfig) return;
  const cliSelect = document.getElementById('modalCliSelect');
  const modelSelect = document.getElementById('modalModelSelect');
  const status = document.getElementById('modalStatus');
  const saveBtn = document.getElementById('modalSave');
  const provider = cliSelect ? cliSelect.value.trim() : '';
  let model = '';
  if (modelSelect && modelSelect.value === MODEL_CUSTOM_VALUE) {
    const customInput = document.getElementById('modalModelCustom');
    model = customInput ? customInput.value.trim() : '';
    if (!model) {
      if (status) {
        status.hidden = false;
        status.textContent = 'Enter a custom model id';
        status.dataset.kind = 'warn';
      }
      return;
    }
  } else {
    model = modelSelect ? modelSelect.value.trim() : '';
    if (!model && modelListLoading && pendingAgentConfig.model) {
      // List still loading — keep the agent's current model.
      model = pendingAgentConfig.model;
    }
  }

  if (!provider) {
    if (status) {
      status.hidden = false;
      status.textContent = 'Select an LLM';
      status.dataset.kind = 'warn';
    }
    return;
  }

  // Beakernet plug-and-play: the engine serves whatever model is selected
  // globally (generation calls need no model field), so saving a beakernet
  // model first switches the engine — a synchronous call that returns only
  // once the new model is serving (a 27B cold load takes ~4-5 minutes).
  // Skipped when the engine already reports the model as selected.
  if (provider === 'beakernet' && model) {
    const alreadySelected = !!(beakernetCatalog && Array.isArray(beakernetCatalog.data)
      && beakernetCatalog.data.some((m) => m && m.id === model && m.selected === true));
    if (!alreadySelected) {
      if (saveBtn) saveBtn.disabled = true;
      if (status) {
        status.hidden = false;
        status.textContent = `Switching the BeakerNet engine to ${model} — a cold load can take 4–5 minutes…`;
        status.dataset.kind = 'pending';
      }
      try {
        await api('/api/beakernet/catalog/select', {
          method: 'POST',
          body: JSON.stringify({ id: model }),
        });
      } catch (err) {
        if (status) {
          status.hidden = false;
          status.textContent = err.message || 'Model switch failed';
          status.dataset.kind = 'warn';
        }
        if (saveBtn) saveBtn.disabled = false;
        return;
      }
    }
  }

  if (saveBtn) saveBtn.disabled = true;
  if (status) {
    status.hidden = false;
    status.textContent = 'Saving…';
    status.dataset.kind = 'pending';
  }
  try {
    await api(`/api/agent/${encodeURIComponent(pendingAgentConfig.slug)}/config`, {
      method: 'PUT',
      body: JSON.stringify({ provider, cliName: provider, model }),
    });
    hideAgentConfigModal();
    // Force re-render even if only model/provider changed.
    lastAgentsJson = '';
    await refreshStatus();
  } catch (err) {
    if (status) {
      status.hidden = false;
      status.textContent = err.message || 'Failed to save';
      status.dataset.kind = 'warn';
    }
  } finally {
    if (saveBtn) saveBtn.disabled = false;
  }
}

function bindAgentConfigModal() {
  const modal = document.getElementById('configModal');
  if (!modal || modal.dataset.bound === '1') return;
  modal.dataset.bound = '1';
  const close = () => hideAgentConfigModal();
  const modalClose = document.getElementById('modalClose');
  const modalCancel = document.getElementById('modalCancel');
  const modalSave = document.getElementById('modalSave');
  const cliSelect = document.getElementById('modalCliSelect');
  const modelSelect = document.getElementById('modalModelSelect');
  if (modelSelect) {
    modelSelect.addEventListener('change', () => {
      const isCustom = modelSelect.value === MODEL_CUSTOM_VALUE;
      setModelCustomInput(isCustom, isCustom);
    });
  }
  if (modalClose) modalClose.addEventListener('click', close);
  if (modalCancel) modalCancel.addEventListener('click', close);
  if (modalSave) modalSave.addEventListener('click', () => { saveAgentConfigModal(); });
  if (cliSelect) {
    cliSelect.addEventListener('change', () => {
      if (pendingAgentConfig) {
        // When CLI changes, pick a model from the new CLI's list.
        pendingAgentConfig.model = '';
      }
      refreshModelOptionsForCli();
    });
  }
  modal.addEventListener('click', (e) => {
    if (e.target === modal) close();
  });
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && modal && !modal.hidden) close();
  });
}

function renderAgentProjects(detail, projects) {
  // No innerHTML reset here: the detail panel is freshly created per render and
  // already holds the model line (appended first). Wiping it would delete that.
  const list = document.createElement('ul');
  list.className = 'agent-projects';
  const items = Array.isArray(projects) ? projects : [];
  if (items.length === 0) {
    const empty = document.createElement('li');
    empty.className = 'agent-project agent-project--empty';
    empty.textContent = 'No projects';
    list.appendChild(empty);
  } else {
    for (const project of items) {
      const li = document.createElement('li');
      li.className = 'agent-project';
      li.textContent = project.name || project.path || '—';
      if (project.path) li.title = project.path;
      list.appendChild(li);
    }
  }
  detail.appendChild(list);
}

// Turn-age display for running agent lights (2026-11-21 rework): line 2 of the
// agent card reads "Agent X running 12:34" — live elapsed mm:ss, tiered so a
// long turn is visible at a glance: default color, amber from 25 min, bold
// bright red from 40 min (the 45-min watchdog approaches). Age comes from the
// live lock age in /api/state; the 1s ticker below advances the label between
// state pushes. The auto-stop limit stays in the light's tooltip.
const TURN_AGE_WARN_SECS = 25 * 60;
const TURN_AGE_CRIT_SECS = 40 * 60;

function turnAgeSecsOf(agent) {
  const secs = Number(agent && agent.turn_age_secs || 0);
  if (!agent || !agent.active || !Number.isFinite(secs) || secs <= 0) return 0;
  // Belt-and-suspenders (2026-11-21 incident): a stale server could still send
  // an epoch-sized value — never render it as minutes.
  if (secs > 24 * 3600) return 0;
  return secs;
}

function turnAgeMmSs(secs) {
  const s = Math.max(0, Math.floor(Number(secs) || 0));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
}

function turnAgeTier(secs) {
  if (secs >= TURN_AGE_CRIT_SECS) return 'crit';
  if (secs >= TURN_AGE_WARN_SECS) return 'warn';
  return '';
}

function turnAgeTitle(agent) {
  const secs = turnAgeSecsOf(agent);
  if (!secs) return '';
  const limit = lastHealthData && Number(lastHealthData.turn_timeout_secs) > 0
    ? Math.round(Number(lastHealthData.turn_timeout_secs) / 60)
    : 0;
  return `${turnAgeMmSs(secs)}${limit > 0 ? ` — auto-stop at ${limit}m` : ''}`;
}

// Live elapsed between state pushes: every rendered age span carries its base
// age and the sampling time; the ticker recomputes mm:ss + tier each second.
function tickTurnAges() {
  document.querySelectorAll('[data-turn-age]').forEach((el) => {
    const base = Number(el.dataset.turnAge || 0);
    const at = Number(el.dataset.turnAgeAt || 0);
    if (!(base > 0) || !(at > 0)) return;
    const secs = base + (Date.now() - at) / 1000;
    el.textContent = turnAgeMmSs(secs);
    const tier = turnAgeTier(secs);
    el.classList.toggle('warn', tier === 'warn');
    el.classList.toggle('crit', tier === 'crit');
  });
}
setInterval(tickTurnAges, 1000);

function renderAgents(agents) {
  const root = document.getElementById('agents');
  root.innerHTML = '';
  lastAgentsList = Array.isArray(agents) ? agents : [];
  updateAttachRecipientOptions();
  // Sort agents alphabetically by product name, keeping PTL first
  const sorted = [...agents].sort((a, b) => {
    const aIsPTL = a.agentName === 'Agent PTL' || a.slug === 'hub';
    const bIsPTL = b.agentName === 'Agent PTL' || b.slug === 'hub';
    if (aIsPTL && !bIsPTL) return -1;
    if (!aIsPTL && bIsPTL) return 1;
    return (a.name || a.agentName || a.slug || '').localeCompare(b.name || b.agentName || b.slug || '');
  });
  sorted.forEach((agent) => {
    const isExpanded = expandedAgentSlugs.has(agent.slug);
    const row = document.createElement('div');
    row.className = 'agent-row';
    row.setAttribute('role', 'button');
    row.setAttribute('aria-expanded', String(isExpanded));
    row.tabIndex = 0;

    const light = document.createElement('span');
    light.className = `status-light ${agent.hasMail ? 'on' : ''} ${agent.active ? 'running' : ''}`;
    const turnAge = turnAgeTitle(agent);
    light.title = agent.active
      ? `Stop ${agent.agentName || agent.slug} (running${turnAge ? ` — ${turnAge}` : ''})`
      : (agent.hasMail ? 'Inbox has mail' : 'Inbox empty');
    light.addEventListener('click', (e) => {
      e.stopPropagation();
      // Always prefer hard-stop for the clicked slug when the server says it is
      // active. Fallback: Escape-equivalent stopThinking only when this row is
      // idle but a hub thinking stream is open (legacy path).
      if (agent.active) {
        stopAgent(agent.slug);
      } else if (agent.slug === 'hub' && thinkingActive()) {
        stopThinking();
      }
    });

    const labels = document.createElement('div');
    labels.className = 'agent-labels';

    // Line 1 (top, large): product name.
    const product = document.createElement('span');
    product.className = 'agent-product';
    product.textContent = agent.name || agent.agentName || agent.slug;
    labels.appendChild(product);

    // Line 2: agent name (+ live turn age on running lights, 2026-11-21).
    const name = document.createElement('span');
    name.className = 'agent-name';
    if (agent.active) {
      name.textContent = `${agent.agentName} running `;
      const ageSecs = turnAgeSecsOf(agent);
      if (ageSecs > 0) {
        const age = document.createElement('span');
        age.className = 'agent-turn-age';
        const tier = turnAgeTier(ageSecs);
        if (tier) age.classList.add(tier);
        age.dataset.turnAge = String(ageSecs);
        age.dataset.turnAgeAt = String(Date.now());
        age.textContent = turnAgeMmSs(ageSecs);
        name.appendChild(age);
      }
    } else {
      name.textContent = agent.agentName;
    }
    labels.appendChild(name);

    const chevron = document.createElement('span');
    chevron.className = 'expand-chevron';
    chevron.textContent = '▸';
    chevron.setAttribute('aria-hidden', 'true');

    row.appendChild(light);
    row.appendChild(labels);
    row.appendChild(chevron);

    const detail = document.createElement('div');
    detail.className = 'agent-detail';
    if (isExpanded) detail.classList.add('expanded');
    detail.dataset.status = agent.hasMail ? 'on' : '';

    // Model link first, directly under the product/agent name (click opens config),
    // so it keeps a fixed position instead of sitting under an arbitrary-length
    // project list.
    const cliLine = document.createElement('button');
    cliLine.type = 'button';
    cliLine.className = 'agent-cli-line';
    const modelName = agent.model || '(unset)';
    cliLine.textContent = modelName;
    cliLine.title = 'Change LLM and model';
    cliLine.addEventListener('click', (e) => {
      e.preventDefault();
      e.stopPropagation();
      showAgentConfigModal(agent);
    });
    detail.appendChild(cliLine);

    // Run now (2026-11-21): one-click launch for an idle agent with pending
    // work — clears dispatch markers/holds so the next tick runs immediately.
    if (!agent.active && agent.hasMail) {
      const runNow = document.createElement('button');
      runNow.type = 'button';
      runNow.className = 'agent-run-now';
      runNow.textContent = 'Run now';
      runNow.title = 'Run this agent\'s pending mail immediately';
      runNow.addEventListener('click', async (e) => {
        e.preventDefault();
        e.stopPropagation();
        runNow.disabled = true;
        try {
          await api(`/api/agent/${encodeURIComponent(agent.slug)}/run`, { method: 'POST' });
        } catch (_err) {
          runNow.disabled = false;
          return;
        }
        runNow.textContent = 'Queued';
      });
      detail.appendChild(runNow);
    }

    if (typeof renderAgentProjects === 'function') {
      renderAgentProjects(detail, agent.projects);
    }

    const toggle = () => {
      const expanded = row.getAttribute('aria-expanded') === 'true';
      const next = !expanded;
      row.setAttribute('aria-expanded', String(next));
      detail.classList.toggle('expanded', next);
      if (next) expandedAgentSlugs.add(agent.slug);
      else expandedAgentSlugs.delete(agent.slug);
    };
    row.addEventListener('click', toggle);
    row.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' || e.key === ' ') {
        e.preventDefault();
        toggle();
      }
    });

    root.appendChild(row);
    root.appendChild(detail);
  });
}

function messageClassName(msg) {
  if (msg.role === 'user') return 'message user';
  if (msg.role === 'status') {
    if (msg.kind === 'form-request') return 'message status form-request';
    if (msg.kind === 'form-submitted') return 'message status form-submitted';
    const kind = msg.kind === 'error' ? 'error' : (msg.kind === 'launch-ack' ? 'launch-ack' : '');
    return `message status${kind ? ` ${kind}` : ''}`;
  }
  return 'message system';
}

// --- DGen form requests (sensitive input; bypasses chat history) -----------
// The server parses the agent's DGen markup; the browser only ever sees the
// parsed JSON. Submitted values POST to /api/forms/submit and are written to
// an ephemeral 0600 file for the requesting agent — never into the chat.

let pendingFormRequest = null;

function submittedFormIds(messages) {
  const ids = new Set();
  (messages || []).forEach((m) => {
    if (m && m.role === 'status' && m.kind === 'form-submitted' && m.form_id) {
      ids.add(m.form_id);
    }
  });
  return ids;
}

function buildFormRequestCard(msg, submitted) {
  const card = document.createElement('div');
  card.className = 'form-request-card';
  const head = document.createElement('div');
  head.className = 'form-request-head';
  const title = document.createElement('strong');
  title.textContent = (msg.form && msg.form.title) || 'Information request';
  head.appendChild(title);
  const agent = document.createElement('span');
  agent.className = 'form-request-agent';
  agent.textContent = `requested by ${msg.agent || 'hub'}`;
  head.appendChild(agent);
  card.appendChild(head);
  if (msg.form && msg.form.description) {
    const desc = document.createElement('div');
    desc.className = 'form-request-desc';
    desc.textContent = msg.form.description;
    card.appendChild(desc);
  }
  const fields = (msg.form && Array.isArray(msg.form.fields)) ? msg.form.fields : [];
  const names = fields.map((f) => f.label || f.id).filter(Boolean);
  if (names.length) {
    const list = document.createElement('div');
    list.className = 'form-request-fields';
    list.textContent = `Fields: ${names.join(', ')}`;
    card.appendChild(list);
  }
  const note = document.createElement('div');
  note.className = 'form-request-note';
  note.textContent = 'Values bypass the chat history and are deleted after the agent uses them.';
  card.appendChild(note);
  const btn = document.createElement('button');
  btn.type = 'button';
  btn.className = 'form-request-open';
  btn.textContent = submitted ? 'Submitted ✓' : 'Provide information';
  btn.disabled = !!submitted;
  btn.addEventListener('click', () => {
    if (!submitted) openFormModal(msg);
  });
  card.appendChild(btn);
  return card;
}

function formModalInputForField(field) {
  const wrap = document.createElement('div');
  wrap.className = 'form-field';
  const id = `formField_${field.id}`;
  const isCheck = field.type === 'checkbox';
  let input;
  if (isCheck) {
    wrap.className = 'form-field form-field--check';
    input = document.createElement('input');
    input.type = 'checkbox';
    input.checked = !!field.default;
    const label = document.createElement('label');
    label.htmlFor = id;
    label.textContent = field.inline || field.label || field.id;
    input.id = id;
    input.dataset.formField = field.id;
    wrap.appendChild(input);
    wrap.appendChild(label);
    return wrap;
  }
  const label = document.createElement('label');
  label.htmlFor = id;
  label.textContent = field.label || field.id;
  wrap.appendChild(label);
  if (field.type === 'textarea') {
    input = document.createElement('textarea');
    input.rows = field.rows || 3;
  } else if (field.type === 'dropdown') {
    input = document.createElement('select');
    (field.options || []).forEach((opt) => {
      const option = document.createElement('option');
      option.value = opt.value;
      option.textContent = opt.label;
      input.appendChild(option);
    });
    if (field.default) input.value = field.default;
  } else if (field.type === 'number') {
    input = document.createElement('input');
    input.type = 'number';
    if (field.min !== undefined) input.min = field.min;
    if (field.max !== undefined) input.max = field.max;
  } else {
    input = document.createElement('input');
    input.type = field.type === 'password' ? 'password' : 'text';
    if (field.type === 'password') {
      input.autocomplete = 'off';
    }
  }
  if (field.type === 'link') {
    // Links are display-only; nothing is submitted.
    const a = document.createElement('a');
    a.href = field.default || '#';
    a.target = '_blank';
    a.rel = 'noopener noreferrer';
    a.textContent = field.default || field.label || 'Link';
    a.id = id;
    wrap.appendChild(a);
    return wrap;
  }
  input.id = id;
  input.dataset.formField = field.id;
  if (field.maxlen) input.maxLength = field.maxlen;
  if (field.default !== undefined && field.default !== '' && field.type !== 'dropdown') {
    input.value = field.default;
  }
  wrap.appendChild(input);
  return wrap;
}

function openFormModal(msg) {
  const modal = document.getElementById('formModal');
  const title = document.getElementById('formModalTitle');
  const desc = document.getElementById('formModalDesc');
  const container = document.getElementById('formModalFields');
  const status = document.getElementById('formModalStatus');
  const submitBtn = document.getElementById('formModalSubmit');
  const cancelBtn = document.getElementById('formModalCancel');
  if (!modal || !container) return;
  const form = msg.form || {};
  pendingFormRequest = {
    formId: msg.form_id,
    agent: msg.agent || 'hub',
    form,
  };
  title.textContent = form.title || 'Information request';
  if (desc) {
    desc.hidden = !form.description;
    desc.textContent = form.description || '';
  }
  container.innerHTML = '';
  (form.fields || []).forEach((field) => {
    if (field.type === 'button' || field.type === 'link') return;
    container.appendChild(formModalInputForField(field));
  });
  if (status) {
    status.hidden = true;
    status.textContent = '';
  }
  // Footer buttons from the DGen spec: a `cancel` button closes; the last
  // non-cancel button labels the submit action.
  const buttons = (form.buttons || []).filter((b) => b.id !== 'cancel');
  const cancelSpec = (form.buttons || []).find((b) => b.id === 'cancel');
  if (cancelBtn) cancelBtn.textContent = (cancelSpec && cancelSpec.label) || 'Cancel';
  if (submitBtn) {
    submitBtn.textContent = buttons.length ? (buttons[buttons.length - 1].label || 'Submit') : 'Submit';
    submitBtn.dataset.buttonId = buttons.length ? buttons[buttons.length - 1].id : 'submit';
  }
  if (!modal.dataset.bound) {
    modal.dataset.bound = '1';
    const close = () => hideFormModal();
    const closeBtn = document.getElementById('formModalClose');
    if (closeBtn) closeBtn.addEventListener('click', close);
    if (cancelBtn) cancelBtn.addEventListener('click', close);
    if (submitBtn) submitBtn.addEventListener('click', submitFormModal);
  }
  modal.hidden = false;
  const first = container.querySelector('input, select, textarea');
  if (first) first.focus();
}

function hideFormModal() {
  const modal = document.getElementById('formModal');
  if (modal) modal.hidden = true;
  pendingFormRequest = null;
}

async function submitFormModal() {
  if (!pendingFormRequest) return;
  const container = document.getElementById('formModalFields');
  const status = document.getElementById('formModalStatus');
  const submitBtn = document.getElementById('formModalSubmit');
  const fields = {};
  container.querySelectorAll('[data-form-field]').forEach((el) => {
    fields[el.dataset.formField] = el.type === 'checkbox' ? el.checked : el.value;
  });
  if (submitBtn) submitBtn.disabled = true;
  if (status) {
    status.hidden = false;
    status.textContent = 'Submitting…';
    status.dataset.kind = 'pending';
  }
  try {
    await api('/api/forms/submit', {
      method: 'POST',
      body: JSON.stringify({
        form_id: pendingFormRequest.formId,
        agent: pendingFormRequest.agent,
        button: (submitBtn && submitBtn.dataset.buttonId) || 'submit',
        fields,
        conversation_id: currentConversation || '',
      }),
    });
    hideFormModal();
    if (currentConversation) softReloadConversation(currentConversation).catch(() => {});
  } catch (err) {
    if (status) {
      status.hidden = false;
      status.textContent = err.message || 'Submit failed';
      status.dataset.kind = 'warn';
    }
  } finally {
    if (submitBtn) submitBtn.disabled = false;
  }
}

// --- Console TTS (oddbeaker-tts HTTP preferred; browser speechSynthesis fallback) ---
// Patterns adapted from Jobe PWA buildSpokenText / cleanLineForSpeech.
// Server proxy: POST /api/tts/synthesize → local oddbeaker-tts :9201 (Kokoro).
//
// Chrome speechSynthesis pitfalls this module hardens against:
// - Utterances must be retained (GC mid-speak → silence after reply #1).
// - cancel() often leaves synth.paused=true; resume() before every speak.
// - Long idle / multi-utterance sessions need a resume keepalive.
// - speak() right after cancel() can no-op; microtask + retry once.
const TTS_STORAGE_KEY = 'bizagent.tts.enabled';
const TTS_DEBUG = (() => {
  try { return __storage.getItem('bizagent.tts.debug') === '1'; } catch (_) { return false; }
})();
let ttsEnabled = false;
/** After first paint of a conversation, only *new* hub replies are spoken. */
let ttsPrimed = false;
let lastSpokenHubKey = '';
/** One-shot console warn for speak failures (autoplay / missing voices). */
let ttsSpeakErrorLogged = false;
/** UI state when neither server nor browser TTS is usable. */
let ttsUnavailableReason = '';
/** Cached oddbeaker-tts availability (null = not probed yet). */
let ttsServerAvailable = null;
/** ms timestamp of last successful/failed probe (for sticky-false recovery). */
let ttsServerProbedAt = 0;
/** Re-check oddbeaker-tts after this long when last result was unavailable. */
const TTS_REPROBE_MS = 15000;
/** Generation token so late async audio is dropped after stop/new speak. */
let ttsPlayGen = 0;
/** Active HTMLAudioElement for server WAV playback (if any). */
let ttsAudioEl = null;
/** Object URL for the active server WAV (revoked on stop/end). */
let ttsObjectUrl = null;
/** Web Audio graph for Kokoro WAV (unlocked under toggle-ON gesture). */
let ttsAudioCtx = null;
let ttsAudioSource = null;
/**
 * MUST retain current utterance(s) — Chrome GC's unreferenced SpeechSynthesisUtterance
 * and speech dies after the first async hub reply.
 */
let ttsCurrentUtterance = null;
let ttsUtteranceQueue = [];
/** Interval that resumes a stuck paused+speaking synth (Chrome ~15s bug). */
let ttsKeepAliveTimer = null;
/** True after toggle-ON gesture unlocked HTMLAudio / synth this tab session. */
let ttsGestureUnlocked = false;

function hubMessageKey(msg) {
  if (!msg || msg.role !== 'hub') return '';
  return `${msg.created_at || ''}|${String(msg.content || '').length}|${String(msg.content || '').slice(0, 80)}`;
}

/** Key used by a TLDR re-speak button; falls back for non-hub replies. */
function tldrMessageKey(msg) {
  if (!msg) return '';
  return hubMessageKey(msg)
    || `${msg.role || 'msg'}|${msg.created_at || ''}|${String(msg.content || '').length}`;
}

/** message key → raw reply content, so a TLDR button can resolve its reply text. */
const tldrContentByKey = new Map();

function getSpeechSynthesis() {
  if (typeof window === 'undefined') return null;
  return window.speechSynthesis || null;
}

function getTtsVoices() {
  const synth = getSpeechSynthesis();
  if (!synth) return [];
  try {
    return synth.getVoices() || [];
  } catch (_) {
    return [];
  }
}

function ttsSynthSnapshot() {
  const synth = getSpeechSynthesis();
  if (!synth) return { synth: false };
  let pending = 0;
  let speaking = false;
  let paused = false;
  try {
    speaking = !!synth.speaking;
    paused = !!synth.paused;
    pending = typeof synth.pending === 'boolean' ? (synth.pending ? 1 : 0) : 0;
  } catch (_) { /* ignore */ }
  return {
    synth: true,
    enabled: ttsEnabled,
    speaking,
    paused,
    pending,
    voices: getTtsVoices().length,
    server: ttsServerAvailable,
    gen: ttsPlayGen,
    gesture: ttsGestureUnlocked,
  };
}

function logTtsDebug(label, extra) {
  if (!TTS_DEBUG) return;
  try {
    console.info('[bizagent TTS]', label, ttsSynthSnapshot(), extra || '');
  } catch (_) { /* ignore */ }
}

function stopTtsKeepAlive() {
  if (ttsKeepAliveTimer) {
    try { clearInterval(ttsKeepAliveTimer); } catch (_) { /* ignore */ }
    ttsKeepAliveTimer = null;
  }
}

function startTtsKeepAlive() {
  stopTtsKeepAlive();
  ttsKeepAliveTimer = setInterval(() => {
    if (!ttsEnabled) return;
    const synth = getSpeechSynthesis();
    if (!synth) return;
    try {
      // Chrome: speaking+paused stuck mid-utterance until resume().
      if (synth.speaking && synth.paused) {
        logTtsDebug('keepalive resume');
        synth.resume();
      }
    } catch (_) { /* ignore */ }
  }, 4000);
}

function revokeTtsObjectUrl() {
  if (!ttsObjectUrl) return;
  try { URL.revokeObjectURL(ttsObjectUrl); } catch (_) { /* ignore */ }
  ttsObjectUrl = null;
}

function stopTtsAudioGraph() {
  try {
    if (ttsAudioSource) {
      try { ttsAudioSource.stop(0); } catch (_) { /* ignore */ }
      try { ttsAudioSource.disconnect(); } catch (_) { /* ignore */ }
      ttsAudioSource = null;
    }
  } catch (_) { /* ignore */ }
}

/**
 * Stop all in-flight TTS (server WAV + browser synth).
 * @param {{ hard?: boolean }} [opts] hard=true (toggle OFF / logout): do not
 *   resume speechSynthesis after cancel, and suspend AudioContext so a late
 *   BufferSource.start() after we null ttsAudioSource cannot be heard.
 *   Soft stop (default) still resumes synth so the next speak works in Chrome.
 */
function stopTtsSpeech(opts) {
  const hard = !!(opts && opts.hard);
  ttsPlayGen += 1;
  stopTtsKeepAlive();
  ttsCurrentUtterance = null;
  ttsUtteranceQueue = [];
  stopTtsAudioGraph();
  try {
    if (ttsAudioEl) {
      ttsAudioEl.pause();
      ttsAudioEl.removeAttribute('src');
      try { ttsAudioEl.load(); } catch (_) { /* ignore */ }
      ttsAudioEl = null;
    }
  } catch (_) { /* ignore */ }
  revokeTtsObjectUrl();
  if (hard && ttsAudioCtx) {
    try {
      if (ttsAudioCtx.state === 'running') ttsAudioCtx.suspend();
    } catch (_) { /* ignore */ }
  }
  try {
    const synth = getSpeechSynthesis();
    if (synth) {
      synth.cancel();
      // Soft stop only: cancel() frequently leaves paused=true; clear it so the
      // next speak works. Hard stop (disable) must NOT resume — that can let a
      // just-canceled utterance continue on some Chrome builds.
      if (!hard) {
        try { if (synth.paused) synth.resume(); } catch (_) { /* ignore */ }
      }
    }
  } catch (_) { /* ignore */ }
  if (hard) logTtsDebug('hard stop (disabled)');
}

/** Resume if cancel()/browser left synth paused (common Chrome gotcha). */
function ensureTtsResumed() {
  const synth = getSpeechSynthesis();
  if (!synth) return;
  try {
    if (synth.paused) synth.resume();
  } catch (_) { /* ignore */ }
}

/**
 * TTS is ON by default (operator decision 2026-11-08).
 * Absent key = fresh profile = ON. An explicit choice always wins: '1' = ON,
 * '0' = explicit OFF — OFF is *stored*, not removed, so it survives reloads.
 */
function loadTtsEnabled() {
  try {
    const raw = __storage.getItem(TTS_STORAGE_KEY);
    if (raw === null || raw === undefined) return true;
    return raw === '1';
  } catch (_) {
    return true;
  }
}

function saveTtsEnabled(on) {
  try {
    __storage.setItem(TTS_STORAGE_KEY, on ? '1' : '0');
  } catch (_) { /* ignore */ }
}

function updateTtsToggleUi() {
  const btn = document.getElementById('ttsToggle');
  if (!btn || !btn.classList) return;
  btn.classList.toggle('active', ttsEnabled);
  const label = btn.querySelector('.nav-drawer-link-label');
  if (label) label.textContent = ttsEnabled ? 'TTS ✓' : 'TTS';
  if (typeof btn.setAttribute === 'function') {
    btn.setAttribute('aria-pressed', ttsEnabled ? 'true' : 'false');
    btn.setAttribute('aria-checked', ttsEnabled ? 'true' : 'false');
  }
  if (ttsUnavailableReason) {
    btn.title = ttsUnavailableReason;
    btn.classList.add('tts-unavailable');
  } else {
    btn.classList.remove('tts-unavailable');
    let title = ttsEnabled
      ? 'Text-to-speech ON (click to disable)'
      : 'Text-to-speech OFF (click to enable)';
    if (ttsEnabled && ttsServerAvailable === true) {
      title += ' · oddbeaker-tts';
    } else if (ttsEnabled && ttsServerAvailable === false) {
      title += ' · browser voice fallback';
    }
    // Default-on has no user gesture yet, so browsers can still block speech.
    if (ttsEnabled && !ttsGestureUnlocked) title += ' · click once to unlock speech';
    btn.title = title;
  }
}

function setTtsUnavailable(reason) {
  ttsUnavailableReason = reason || '';
  updateTtsToggleUi();
}

/**
 * Default-on state with no user gesture yet: when neither engine could speak,
 * show that on the toggle rather than failing silently.
 */
function noteTtsNeedsGesture() {
  if (ttsUnavailableReason || ttsGestureUnlocked) return;
  setTtsUnavailable('TTS on by default — click TTS once to unlock speech');
}

function logTtsSpeakErrorOnce(err) {
  if (ttsSpeakErrorLogged) return;
  ttsSpeakErrorLogged = true;
  try {
    console.warn(
      '[bizagent TTS] speak failed (service down, autoplay, or no voices):',
      err || '',
      ttsSynthSnapshot(),
    );
  } catch (_) { /* ignore */ }
}

/**
 * Play-only failure (Kokoro synthesized fine, local playback refused).
 * Normally stay on the server path — never speechSynthesis (that was the
 * unwanted fallback the operator heard). Exception: TTS is default-ON and this
 * tab has had no user gesture yet, so Web Audio / HTMLAudio are autoplay
 * blocked — browser speechSynthesis is the graceful fallback there.
 */
function ttsPlayFailureAllowsBrowserFallback(err) {
  if (!ttsGestureUnlocked) return true;
  return !(err && (err.code === 'tts_play_failed' || err.serverOk));
}

/**
 * Probe control-plane → oddbeaker-tts health.
 * Caches positives indefinitely until a real failure; re-probes sticky-false
 * after TTS_REPROBE_MS so a pre-login 401 or brief outage does not pin browser TTS.
 */
async function probeTtsServer(force) {
  const now = Date.now();
  if (!force && ttsServerAvailable === true) return true;
  if (
    !force
    && ttsServerAvailable === false
    && ttsServerProbedAt
    && (now - ttsServerProbedAt) < TTS_REPROBE_MS
  ) {
    return false;
  }
  try {
    const res = await fetch('/api/tts/health', { credentials: 'same-origin' });
    if (!res.ok) {
      // 401 before session is ready is not "service down" — leave cache unset.
      if (res.status === 401 || res.status === 403) {
        logTtsDebug('probe auth not ready', res.status);
        return ttsServerAvailable === true;
      }
      ttsServerAvailable = false;
      ttsServerProbedAt = now;
      return false;
    }
    const data = await res.json().catch(() => ({}));
    ttsServerAvailable = !!(data && data.available);
    ttsServerProbedAt = now;
    return ttsServerAvailable;
  } catch (_) {
    ttsServerAvailable = false;
    ttsServerProbedAt = now;
    return false;
  }
}

/** Ensure AudioContext exists and is running (call under user gesture when possible). */
async function ensureTtsAudioContext() {
  const AC = typeof window !== 'undefined'
    && (window.AudioContext || window.webkitAudioContext);
  if (!AC) return null;
  if (!ttsAudioCtx) {
    try { ttsAudioCtx = new AC(); } catch (_) { return null; }
  }
  try {
    if (ttsAudioCtx.state === 'suspended') await ttsAudioCtx.resume();
  } catch (_) { /* ignore */ }
  return ttsAudioCtx;
}

/**
 * Play a WAV ArrayBuffer via Web Audio (preferred) or HTMLAudio blob URL.
 * Web Audio stays unlocked after toggle-ON resume(), so async hub replies
 * do not hit the HTMLMediaElement autoplay gate that forced speechSynthesis.
 * @returns {'webaudio'|'element'} which path started
 */
/** True when this play generation is still current and TTS is still enabled. */
function ttsPlayStillActive(gen) {
  return gen === ttsPlayGen && !!ttsEnabled;
}

/**
 * Pad trailing silence onto a decoded AudioBuffer so the last phoneme is not
 * clipped when BufferSource.onended / output latency cuts the tail short.
 * Does not change the WAV on disk — playback only.
 */
function padTtsAudioBuffer(ctx, decoded, padSec) {
  const pad = Math.max(0, Number(padSec) || 0);
  if (!decoded || !ctx || pad <= 0) return decoded;
  const sampleRate = decoded.sampleRate || ctx.sampleRate || 24000;
  const extra = Math.max(1, Math.floor(sampleRate * pad));
  const channels = Math.max(1, decoded.numberOfChannels || 1);
  const total = decoded.length + extra;
  let out;
  try {
    out = ctx.createBuffer(channels, total, sampleRate);
  } catch (_) {
    return decoded;
  }
  for (let ch = 0; ch < channels; ch += 1) {
    const src = decoded.getChannelData(ch);
    const dst = out.getChannelData(ch);
    dst.set(src, 0);
    // remaining samples stay 0 (silence)
  }
  return out;
}

async function playTtsWavBuffer(arrayBuffer, gen) {
  if (!ttsPlayStillActive(gen)) return 'webaudio';
  const ctx = await ensureTtsAudioContext();
  if (!ttsPlayStillActive(gen)) return 'webaudio';
  if (ctx && typeof ctx.decodeAudioData === 'function') {
    // copy: decodeAudioData may detach the buffer
    const copy = arrayBuffer.slice ? arrayBuffer.slice(0) : arrayBuffer;
    let decoded;
    try {
      decoded = await ctx.decodeAudioData(copy);
    } catch (err) {
      logTtsDebug('decodeAudioData failed', String(err && err.message || err));
      decoded = null;
    }
    // Re-check after await: toggle OFF bumps gen and may suspend the context.
    if (!ttsPlayStillActive(gen)) return 'webaudio';
    if (decoded) {
      stopTtsAudioGraph();
      // Ensure context is running only when still enabled (hard-stop may have suspended it).
      try {
        if (ctx.state === 'suspended') await ctx.resume();
      } catch (_) { /* ignore */ }
      if (!ttsPlayStillActive(gen)) return 'webaudio';
      // ~200ms tail pad: last word was getting clipped at BufferSource end on some
      // Chromium builds even though the WAV itself still contained the phonemes.
      const playBuffer = padTtsAudioBuffer(ctx, decoded, 0.2);
      const source = ctx.createBufferSource();
      source.buffer = playBuffer;
      source.connect(ctx.destination);
      ttsAudioSource = source;
      logTtsDebug('server webaudio play', {
        seconds: playBuffer.duration,
        rawSeconds: decoded.duration,
      });
      await new Promise((resolve, reject) => {
        let settled = false;
        let watch = null;
        const finish = (err) => {
          if (settled) return;
          settled = true;
          if (watch) {
            try { clearInterval(watch); } catch (_) { /* ignore */ }
            watch = null;
          }
          if (ttsAudioSource === source) ttsAudioSource = null;
          if (err) reject(err instanceof Error ? err : new Error(String(err)));
          else resolve();
        };
        source.onended = () => finish(null);
        // Poll often so toggle-OFF cuts audio immediately (not up to 200ms later).
        watch = setInterval(() => {
          if (!ttsPlayStillActive(gen)) {
            try { source.stop(0); } catch (_) { /* ignore */ }
            try { source.disconnect(); } catch (_) { /* ignore */ }
            if (ttsAudioSource === source) ttsAudioSource = null;
            finish(null);
          }
        }, 50);
        // Final gate: never start if disable won the race after assign.
        if (!ttsPlayStillActive(gen)) {
          try { source.disconnect(); } catch (_) { /* ignore */ }
          if (ttsAudioSource === source) ttsAudioSource = null;
          finish(null);
          return;
        }
        try {
          source.start(0);
        } catch (err) {
          finish(err);
        }
      });
      return 'webaudio';
    }
  }

  // Fallback: blob URL + HTMLAudio (still better than speechSynthesis when Kokoro worked).
  if (!ttsPlayStillActive(gen)) return 'webaudio';
  revokeTtsObjectUrl();
  const blob = new Blob([arrayBuffer], { type: 'audio/wav' });
  const objUrl = URL.createObjectURL(blob);
  ttsObjectUrl = objUrl;
  const audio = new Audio(objUrl);
  ttsAudioEl = audio;
  logTtsDebug('server element play', { bytes: arrayBuffer.byteLength || 0 });
  try {
    await new Promise((resolve, reject) => {
      let settled = false;
      let watch = null;
      const finish = (err) => {
        if (settled) return;
        settled = true;
        if (watch) {
          try { clearInterval(watch); } catch (_) { /* ignore */ }
          watch = null;
        }
        if (err) reject(err instanceof Error ? err : new Error(String(err)));
        else resolve();
      };
      audio.onended = () => finish(null);
      audio.onerror = () => finish(new Error('audio element error'));
      watch = setInterval(() => {
        if (!ttsPlayStillActive(gen)) {
          try { audio.pause(); } catch (_) { /* ignore */ }
          finish(null);
        }
      }, 50);
      if (!ttsPlayStillActive(gen)) {
        try { audio.pause(); } catch (_) { /* ignore */ }
        finish(null);
        return;
      }
      const p = audio.play();
      if (p && typeof p.then === 'function') {
        p.then(() => { /* playing */ }).catch((err) => finish(err));
      }
    });
  } finally {
    if (ttsAudioEl === audio) ttsAudioEl = null;
    if (ttsObjectUrl === objUrl) revokeTtsObjectUrl();
  }
  return 'element';
}

/**
 * Speak via oddbeaker-tts (server proxy).
 * Returns true when Kokoro produced audio (or nothing-to-speak) — caller must NOT
 * fall back to speechSynthesis after a successful synthesize, even if local play fails.
 * Throws only on transport/API failure (real service-down → browser fallback OK).
 */
async function speakViaServerTts(spokenText, gen) {
  if (!ttsPlayStillActive(gen)) return false;
  const res = await fetch('/api/tts/synthesize', {
    method: 'POST',
    credentials: 'same-origin',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ text: spokenText, raw: true }),
  });
  if (!ttsPlayStillActive(gen)) return false;
  if (!res.ok) {
    ttsServerAvailable = false;
    ttsServerProbedAt = Date.now();
    throw new Error(`synthesize HTTP ${res.status}`);
  }
  const data = await res.json().catch(() => ({}));
  if (!ttsPlayStillActive(gen)) return false;
  // Empty / nothing_to_speak: success with no audio (do not fall back to browser noise).
  if (!data || data.nothing_to_speak || !data.audio_url) {
    logTtsDebug('server nothing to speak');
    ttsServerAvailable = true;
    ttsServerProbedAt = Date.now();
    return true;
  }
  // Proxy must rewrite /tts/x.wav → /api/tts/audio/x.wav. If rewrite failed, real failure.
  if (typeof data.audio_url !== 'string' || !data.audio_url.startsWith('/api/tts/')) {
    ttsServerAvailable = false;
    ttsServerProbedAt = Date.now();
    throw new Error('synthesize missing proxied audio_url');
  }
  ttsServerAvailable = true;
  ttsServerProbedAt = Date.now();

  // Fetch WAV as blob (credentials) so playback does not depend on media element
  // re-requesting a cookie'd URL, and so Web Audio can decode it.
  const audioRes = await fetch(data.audio_url, { credentials: 'same-origin' });
  if (!ttsPlayStillActive(gen)) return false;
  if (!audioRes.ok) {
    // Synthesize succeeded; audio fetch failed — treat as play error, not "use browser TTS".
    throw new Error(`tts audio HTTP ${audioRes.status}`);
  }
  const buf = await audioRes.arrayBuffer();
  if (!ttsPlayStillActive(gen)) return false;
  if (!buf || !buf.byteLength) {
    throw new Error('tts audio empty body');
  }

  try {
    await playTtsWavBuffer(buf, gen);
  } catch (err) {
    // Kokoro already synthesized successfully. Do not signal browser fallback.
    // Tag so speakTtsText keeps server preferred and stays silent rather than
    // switching to speechSynthesis (the operator-visible bug).
    const playErr = err instanceof Error ? err : new Error(String(err || 'play failed'));
    playErr.code = 'tts_play_failed';
    playErr.serverOk = true;
    throw playErr;
  }
  return true;
}

function cleanLineForSpeech(line) {
  return String(line || '')
    .replace(/\*\*([^*]+)\*\*/g, '$1')
    .replace(/\*([^*]+)\*/g, '$1')
    .replace(/#{1,6}\s+/g, '')
    .replace(/\[([^\]]+)\]\([^)]+\)/g, '$1')
    .replace(/https?:\/\/[^\s]+/g, 'link')
    // Keep code-span *words* (`` `test` `` → "test"); only drop the backticks.
    .replace(/`([^`]+)`/g, '$1')
    .replace(/<[^>]+>/g, '')
    .replace(/[\u{1F600}-\u{1F64F}\u{1F300}-\u{1F5FF}\u{1F680}-\u{1F6FF}\u{1F1E0}-\u{1F1FF}\u{2600}-\u{27BF}\u{2300}-\u{23FF}\u{2B50}\u{FE0F}\u{200D}\u{20E3}\u{E0020}-\u{E007F}\u{1F900}-\u{1F9FF}\u{1FA00}-\u{1FA6F}\u{1FA70}-\u{1FAFF}\u{2702}-\u{27B0}]/gu, '')
    .replace(/\s{2,}/g, ' ')
    .trim();
}

/**
 * Convert a filesystem path into a speakable word form (speak path only).
 * "/workspace/viewlog.sh" → "workspace viewlog dot sh"; "~/a/b" → "home a b".
 * On-screen markdown is never passed through this — TTS string only.
 */
function pathToSpeech(path) {
  return String(path || '')
    .split(/[\/\\]+/)
    .filter((s) => s && s !== '.' && s !== '..')
    .map((seg) => {
      if (seg === '~') return 'home';
      if (/^~[\w.-]+$/.test(seg)) return `${seg.slice(1)} home`;
      if (/^[A-Za-z]:$/.test(seg)) return `${seg[0]} drive`;
      // Dot-separated filename/extension → "dot" (viewlog.sh → "viewlog dot sh").
      if (seg.includes('.')) return seg.split('.').filter(Boolean).join(' dot ');
      return seg;
    })
    .join(' ')
    .trim();
}

/**
 * Convert filenames, SHAs, and other dense tokens into speakable form instead
 * of dropping them. Dropping ate sentence-final tokens ("The change is in
 * server.js." → "The change is in."); converting keeps the sentence whole.
 * Paths are spoken (via pathToSpeech); filenames/hex/identifiers likewise.
 * Used by hub-reply summary mode (not the lighter buildSpokenText path).
 */
function scrubDenseSpeechTokens(text) {
  let t = String(text || '');
  // Speak-only: keep approx tildes as words before path/punct wipes
  // (otherwise "~280" is eaten as a home-path or stripped to bare "280").
  t = t.replace(/(\d+(?:,\d{3})*(?:\.\d+)?)\s*~\s*(\d+(?:,\d{3})*(?:\.\d+)?)/g, '$1 to $2');
  t = t.replace(/~\s*(\d+(?:,\d{3})*(?:\.\d+)?)/g, 'about $1');
  t = t.replace(/\babout\s+about\b/gi, 'about');
  // Speak-only slash/colon tokens (fractions, word chains, unit slashes, clock
  // times) BEFORE the path wipes, so prose chains are not eaten as paths.
  // Absolute/dotted/hyphenated paths are left for the path regexes below.
  t = pronounceSlashColonTokens(t);
  // Speak-only: slash-separated alternatives "keep/delete" → "keep or delete".
  // Guarded so multi-segment paths (/a/b, a/b/c, ~/x) still hit the path wipes below.
  t = t.replace(/\band\/or\b/gi, 'and or');
  t = t.replace(/(^|[^\/])\b([A-Za-z]+)\/([A-Za-z]+)\b(?!\/)(?!\.\w)/g, '$1$2 or $3');
  // Absolute / home / relative multi-segment paths (with or without trailing slash).
  // Home paths require "/" after ~ or ~user so bare "~280" is not treated as a path.
  // Speak paths instead of dropping them (on-screen markdown unchanged).
  t = t.replace(/(?:(?:~[\w.-]*)\/|\/|\.{1,2}\/)(?:[\w.-]+\/)*[\w.-]+\/?/g, (m) => ` ${pathToSpeech(m)} `);
  t = t.replace(/\b(?:[\w.-]+\/){1,}[\w.-]*\/?/g, (m) => ` ${pathToSpeech(m)} `);
  t = t.replace(/\b[A-Za-z]:\\[^\s]+/g, (m) => ` ${pathToSpeech(m)} `);
  // Bare filenames with common extensions → speakable ("server.js" →
  // "server dot js"), not dropped — dropping ate sentence-final filenames
  // ("You can find it in the README.md." → "You can find it in the.").
  t = t.replace(
    /\b[\w.-]+\.(?:js|jsx|ts|tsx|mjs|cjs|py|rb|go|rs|java|kt|md|markdown|txt|json|jsonc|ya?ml|toml|ini|env|sh|bash|zsh|ps1|css|scss|html?|vue|svelte|wasm|lock|wav|mp3|png|jpe?g|gif|svg|webp|ico|puml|sql|proto|gradle|xml|csv|tsv|log|diff|patch)\b/gi,
    (m) => ` ${pathToSpeech(m)} `
  );
  // Short git SHAs / commit-ish hex → spelled out ("a4c139f" → "a 4 c 1 3 9 f"),
  // not dropped — dropping ate sentence-final hashes ("The commit hash is
  // a4c139fc8d8b2fd6." → "The commit hash is."). Requires at least one digit
  // AND one a-f letter so plain numbers ("2880000") and hex-letter English
  // words ("defaced") are left alone.
  t = t.replace(
    /\b(?=[0-9a-f]*\d)(?=[0-9a-f]*[a-f])[0-9a-f]{7,40}\b/gi,
    (m) => ` ${m.split('').join(' ')} `
  );
  // Long kebab or snake identifiers (agent slugs, once-keys, etc.) → speakable
  // ("user-profile-settings-handler" → "user profile settings handler"), not
  // dropped — dropping ate sentence-final identifiers.
  t = t.replace(/\b[a-z][a-z0-9]*(?:-[a-z0-9]+){3,}\b/g, (m) => ` ${m.replace(/[-_]+/g, ' ')} `);
  t = t.replace(/\b[a-z][a-z0-9]*(?:_[a-z0-9]+){3,}\b/g, (m) => ` ${m.replace(/_+/g, ' ')} `);
  // Collapse leftover punctuation / connector noise after token drops
  t = t.replace(/[`*_#~<>[\](){}|\\/]/g, ' ');
  // Hollow residue ("Updated and scripts See agents." after path wipes): clear
  // it ONLY when the whole sentence is verbs/connectors/file-ish words. Never
  // delete a tail when real content precedes it — that ate sentences like
  // "You should check the docs." down to "You should" (same bug class as the
  // dangling-connector last-word cut below).
  if (
    /^(?:\s*(?:updated|changed|modified|edited|touched|fixed|added|removed|deleted|see|check|review)\b(?:\s+(?:and|or|with|via|from|to|in|on|at|of|for|the|a|an|also|files?|paths?|scripts?|docs?|commits?|agents?|repos?|branches?|main|master))*)+\s*[.:]?\s*$/i.test(
      t
    )
  ) {
    t = '';
  }
  // Dangling connectors only when stacked or sentence-initial residue
  // (" and or .", leading "to."). Do NOT strip a real final word like
  // "…toggle on." / "…ship it to production." — that was cutting the last word.
  t = t.replace(
    /(?:^|\s)(?:and|or|with|via|from|to|in|on|at|of|for|see|also)(?:\s+(?:and|or|with|via|from|to|in|on|at|of|for|see|also))+\s*(?=[,.;:!?]|$)/gi,
    ' '
  );
  t = t.replace(/^(?:and|or|with|via|from|to|in|on|at|of|for|see|also)\s*(?=[,.;:!?]|$)/gi, '');
  t = t.replace(/(?:^|\s)(?:and|or)\s+(?=and\b|or\b|[,.;:!?]|$)/gi, ' ');
  t = t.replace(/\s{2,}/g, ' ');
  t = t.replace(/\s+([,.;:!?])/g, '$1');
  t = t.replace(/([,.;:!?]){2,}/g, '$1');
  t = t.replace(/^[,.;:\s]+|[,.;:\s]+$/g, '');
  // Drop hollow lead-ins left after scrubbing objects ("Updated.", "Changed files:")
  t = t.replace(
    /^(?:updated|changed|modified|edited|touched|fixed|added|removed|deleted|see|files?|paths?|commits?|scripts?|docs?|agents?)\s*[:.]?\s*$/i,
    ''
  );
  return t.trim();
}

/**
 * Protect no-space dotted tokens (hostnames, decimals, versions) so sentence
 * splitters do not treat bare "." as end-of-sentence. Also protects
 * abbreviation periods followed by a space ("This vs. that", "etc. however",
 * "Dr. Smith") — hub dispatch 2026-11-26. Inverse: restoreProtectedDots.
 */
// Abbreviation tokens whose period never ends a sentence when text follows.
// Case-sensitive on purpose: "No."/"St." are protected only in their
// capitalized forms so a real sentence ending in the word "no." still splits.
// The following word may be capitalized (Dr. Smith) or numeric (No. 5,
// approx. 50) — known abbreviations are protected regardless of what follows.
const SPEECH_ABBREV_DOT_RE = /(\b(?:[Vv]s|[Vv]|etc|Etc|e\.?g|E\.?g|i\.?e|I\.?e|I\.?E|cf|Cf|approx|Approx|ca|viz|al|[Dd]r|[Mm]rs?|[Mm]s|[Ss]t|No|Jr|Sr|Prof|Sgt|Capt|Lt|Col|Gen|Sen|Rep|Gov|Rev|Hon|Pres|Inc|Ltd|Corp?|Dept|Univ|Fig|Eq|Ave|Blvd|Rd|Mt|Ft|Ph\.?D))\.(?=\s)/g;
// General rule (same dispatch): a period followed by a space and a lowercase
// non-sentence-start continuation word is not a boundary either ("vs. that",
// "etc. however", "e.g. this" even when unlisted). A CAPITALIZED word after
// an unlisted period still ends the sentence.
const SPEECH_CONTINUATION_RE = /([a-z)\uE000])\.(\s+)(?=(?:the|a|an|and|or|but|nor|for|yet|so|that|this|these|those|which|who|whose|whom|what|when|where|why|how|if|then|than|as|at|by|in|of|on|to|with|from|into|onto|over|under|after|before|during|between|through|about|against|is|are|was|were|be|been|being|has|have|had|do|does|did|will|would|can|could|should|may|might|must|not|it|its|he|she|they|we|you|his|her|their|our|your|my|however|therefore|thus|hence|also|both|each|every|all|some|any|more|most|less|very|just|only|even|still|again|while|since|because|although|though|unless|until|whether|either|neither|per|via|plus)\b)/g;

function protectSpeechDots(text) {
  return String(text || '')
    // Abbreviation periods before a space ("vs. that", "Dr. Smith") — run
    // BEFORE the no-space pass so "e.g." (whose inner dot becomes \uE000
    // below) still matches here via its literal-dot form.
    .replace(SPEECH_ABBREV_DOT_RE, '$1\uE000')
    .replace(SPEECH_CONTINUATION_RE, '$1\uE000$2')
    // Digit chains (3.2.1): protect every digit-preceded dot followed by a
    // digit — lookahead keeps overlapping dots (3.2.1, 1.2.3.4) fully covered.
    .replace(/(\d)\.(?=\d)/g, '$1\uE000')
    .replace(/([A-Za-z0-9])\.([A-Za-z0-9])/g, (_, a, b) => `${a}\uE000${b}`);
}

function restoreProtectedDots(text) {
  return String(text || '').replace(/\uE000/g, '.');
}

// --- Speak-only slash/colon pronunciation (hub dispatch 2026-11-19) --------
// Number words for clock times ("12:34" → "twelve hours, thirty four
// minutes"). 0–999 covers every h/m/s component; anything larger stays
// numeric for the engine to read.
const SPEECH_NUM_ONES = [
  'zero', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight',
  'nine', 'ten', 'eleven', 'twelve', 'thirteen', 'fourteen', 'fifteen',
  'sixteen', 'seventeen', 'eighteen', 'nineteen',
];
const SPEECH_NUM_TENS = [
  '', '', 'twenty', 'thirty', 'forty', 'fifty', 'sixty', 'seventy', 'eighty', 'ninety',
];
function speakNumberWords(n) {
  n = Number(n);
  if (!Number.isFinite(n) || n < 0 || n > 999) return String(n);
  if (n < 20) return SPEECH_NUM_ONES[n];
  if (n < 100) {
    const tens = SPEECH_NUM_TENS[Math.floor(n / 10)];
    const rest = n % 10;
    return rest ? `${tens} ${SPEECH_NUM_ONES[rest]}` : tens;
  }
  const hundreds = Math.floor(n / 100);
  const rest = n % 100;
  return rest
    ? `${SPEECH_NUM_ONES[hundreds]} hundred ${speakNumberWords(rest)}`
    : `${SPEECH_NUM_ONES[hundreds]} hundred`;
}

const SPEECH_METRIC_PREFIX = { k: 'kilo', m: 'mega', g: 'giga', t: 'tera', p: 'peta' };
// Colon pairs that are near-always ratios (aspect ratios, odds, scores), so
// they read "by" instead of being misread as clock times ("9:16", "16:10").
const SPEECH_RATIO_COLONS = new Set([
  '1:1', '2:1', '1:2', '3:1', '1:3', '3:2', '2:3', '4:3', '3:4', '5:4', '4:5',
  '5:3', '3:5', '8:5', '5:8', '12:5', '16:9', '9:16', '16:10', '10:16',
  '21:9', '9:21', '32:9', '9:32', '64:27',
]);

/**
 * Speak-only transforms for slash- and colon-separated tokens. Runs BEFORE the
 * path wipes in scrubDenseSpeechTokens (so prose chains are not eaten as
 * paths) and again inside pronounceForSpeech — idempotent, because every
 * output form contains no slashes or colons. Absolute paths (leading "/"),
 * dotted/hyphenated path-ish tokens and filenames are left for the existing
 * pathToSpeech wipes; on-screen markdown is never passed through this.
 */
function pronounceSlashColonTokens(t) {
  // Common idioms before the generic numeric rules ("24/7" is not "24 of 7").
  t = t.replace(/(^|[^\/\w.])24\/7\/365(?!\d)/g, '$1twenty four seven three sixty five');
  t = t.replace(/(^|[^\/\w.])24\/7(?!\d)/g, '$1twenty four seven');
  t = t.replace(/(^|[^\/\w.])50\/50(?!\d)/gi, '$1fifty fifty');
  t = t.replace(/(^|[^\/\w.])9\/11(?!\d)/g, '$1nine eleven');

  // Unit slashes with a per-readable expansion. Longer/specific forms first;
  // the [^A-Za-z] prefix guard keeps "km/s" from matching the m/s rule and
  // leaves identifiers like "Xkm/h" alone. A space is added so a glued unit
  // ("90km/h") does not merge with the number; doubles collapse downstream.
  t = t.replace(/(^|[^A-Za-z])([kKmMgGtT])B\/s\b/g,
    (_, pre, p) => `${pre} ${SPEECH_METRIC_PREFIX[p.toLowerCase()]}bytes per second`);
  t = t.replace(/(^|[^A-Za-z])([kKmMgGtT])b\/s\b/g,
    (_, pre, p) => `${pre} ${SPEECH_METRIC_PREFIX[p.toLowerCase()]}bits per second`);
  t = t.replace(/(^|[^A-Za-z])km\/h\b/gi, '$1 kilometers per hour');
  t = t.replace(/(^|[^A-Za-z])km\/s\b/gi, '$1 kilometers per second');
  t = t.replace(/(^|[^A-Za-z])mi\/h\b/gi, '$1 miles per hour');
  t = t.replace(/(^|[^A-Za-z])ft\/s\b/gi, '$1 feet per second');
  t = t.replace(/(^|[^A-Za-z])cm\/s\b/gi, '$1 centimeters per second');
  t = t.replace(/(^|[^A-Za-z])m\/s\b/gi, '$1 meters per second');
  // Single-letter abbreviations the word rules below can never match.
  t = t.replace(/(^|[^A-Za-z])w\/(?=\s)/gi, '$1with ');
  t = t.replace(/(^|[^A-Za-z])c\/o\b/gi, '$1care of');

  // 3+ numeric segments (dates like 11/19/2026, multi ratios) → "slash" join —
  // never "of" chains; a 3-part numeric token is far more likely a date than
  // a nested fraction. The [^\/\w.] prefix guard keeps absolute paths and
  // version-ish tokens (v1/2/3) out.
  t = t.replace(/(^|[^\/\w.])((?:\d+(?:\.\d+)?\/){2,}\d+(?:\.\d+)?)/g,
    (_, pre, chain) => `${pre}${chain.split('/').join(' slash ')}`);

  // numeric/numeric → fraction/ratio "of" ("3/5" → "3 of 5", "3.5/10" →
  // "3.5 of 10"; the decimal→point rule runs later). Trailing lookahead keeps
  // a leftover "a/b/" path tail from partial-matching.
  t = t.replace(/(^|[^\/\w.])(\d+(?:\.\d+)?)\/(\d+(?:\.\d+)?)(?![\/\d])/g, '$1$2 of $3');

  // 3+ word chains ("this/that/other/etc") → comma-joined ("this, that,
  // other, etc"). Guards: pure alphabetic segments only (paths with dots,
  // digits or hyphens fall through to the path wipes), no leading slash
  // (absolute paths stay paths), and no ".ext" tail (filenames stay paths).
  t = t.replace(/(^|[^\w\/.-])([A-Za-z]+(?:\/[A-Za-z]+){2,})(?!\.[A-Za-z0-9]|[/\w-])/g,
    (_, pre, chain) => `${pre}${chain.split('/').join(', ')}`);

  // Clock times: "12:34:56" → "twelve hours, thirty four minutes, fifty six
  // seconds"; "12:34" → "twelve hours, thirty four minutes" (singular forms
  // when the component is 1). An optional trailing Z/UTC marker ("09:34Z",
  // hub dispatch 2026-12-23) is spoken as "UTC". Out-of-range or ratio-shaped
  // tokens read "by".
  t = t.replace(/(^|[^\/.\w:])(\d{1,2}):(\d{1,2}):(\d{1,2})((?:[Zz](?: ?UTC)?| ?UTC)(?![A-Za-z]))?(?![\d:])/g, (m, pre, h, mi, s, z) => {
    const hh = +h; const mm = +mi; const ss = +s;
    if (hh <= 23 && mm <= 59 && ss <= 59) {
      return `${pre}${speakNumberWords(hh)} ${hh === 1 ? 'hour' : 'hours'}, `
        + `${speakNumberWords(mm)} ${mm === 1 ? 'minute' : 'minutes'}, `
        + `${speakNumberWords(ss)} ${ss === 1 ? 'second' : 'seconds'}${z ? ' UTC' : ''}`;
    }
    return `${pre}${hh} by ${mm} by ${ss}${z || ''}`;
  });
  // Precedence (hub dispatch 2026-12-23): a valid clock shape wins over the
  // generic one-digit ratio catch-all — a leading-zero hour ("09:05") or any
  // 00-23 hour with 00-59 minutes reads as a time, never "9 by 5". The
  // explicit SPEECH_RATIO_COLONS set still wins for non-leading-zero hours
  // ("3:4" scorelines, "16:9" aspect ratios).
  t = t.replace(/(^|[^\/.\w:])(\d{1,4}):(\d{1,4})((?:[Zz](?: ?UTC)?| ?UTC)(?![A-Za-z]))?(?![\d:])/g, (m, pre, a, b, z) => {
    const aa = +a; const bb = +b;
    const clockShaped = aa <= 23 && bb <= 59;
    const leadingZeroHour = a.length === 2 && a[0] === '0';
    if (clockShaped && (leadingZeroHour || !SPEECH_RATIO_COLONS.has(`${aa}:${bb}`))) {
      return `${pre}${speakNumberWords(aa)} ${aa === 1 ? 'hour' : 'hours'}, `
        + `${speakNumberWords(bb)} ${bb === 1 ? 'minute' : 'minutes'}${z ? ' UTC' : ''}`;
    }
    return `${pre}${aa} by ${bb}${z || ''}`;
  });
  return t;
}

// --- UTC/Zulu/GMT timestamp → operator-local conversion (hub dispatch 2026-12-31) ---
// Agent-authored time mentions ("timer set for 20:44Z", ISO stamps with a Z
// or +00:00 offset) read as UTC while the operator thinks in local time — the
// same reason chat bubble stamps render local. Both the chat display and the
// TTS speak path run prose through convertUtcTimesToLocal; fenced code blocks
// and inline code spans are left untouched (literal data). nowRef is
// injectable so tests are deterministic across DST boundaries.

// ISO 8601 with an explicit UTC designator: date + T/space + time + Z/z or a
// zero offset (+00:00 / -00:00 / +0000 / -0000).
const UTC_STAMP_ISO_RE = /(\d{4}-\d{2}-\d{2})[Tt ](\d{2}):(\d{2})(?::(\d{2})(?:\.\d{1,9})?)?(?:Z|z|\+00:00|-00:00|\+0000|-0000)(?![\dA-Za-z])/g;

// Time-of-day with a trailing UTC marker: "20:44Z", "09:34:05Z", "20:44 UTC",
// "20:44 GMT", "20:44 Zulu" — including doubled markers ("09:34Z UTC"). An
// offset sign after the marker ("UTC+2") means a non-UTC zone: no conversion.
const UTC_STAMP_TIME_RE = /(^|[^\dA-Za-z:])(\d{1,2}):(\d{2})(?::(\d{2}))?(?:[ ]?(?:Zulu|UTC|GMT|[Zz]))(?:[ ]+(?:Zulu|UTC|GMT|[Zz]))*(?![A-Za-z0-9+-])/g;

/** Local wall-clock time in the same style as the chat bubble stamps. */
function formatUtcConvertedTime(d) {
  try {
    return d.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' });
  } catch (_) {
    const h = d.getHours();
    const m = String(d.getMinutes()).padStart(2, '0');
    const h12 = h % 12 || 12;
    return `${h12}:${m} ${h < 12 ? 'AM' : 'PM'}`;
  }
}

/** Local date + time for full ISO stamps ("Dec 31, 3:44 PM"). */
function formatUtcConvertedDateTime(d) {
  try {
    return d.toLocaleString(undefined, { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });
  } catch (_) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    return `${months[d.getMonth()]} ${d.getDate()}, ${formatUtcConvertedTime(d)}`;
  }
}

/**
 * Rewrite UTC/Zulu/GMT timestamps in prose to the browser's local timezone.
 * Time-only stamps ("20:44Z") assume the current UTC date (the usual "timer
 * set for 20:44Z" case); full ISO stamps carry their own date, so midnight
 * rollovers resolve correctly. Out-of-range components (25:00Z) and non-UTC
 * offsets ("09:34 UTC+2") are left as written. Idempotent: converted output
 * carries no UTC markers, so re-running is a no-op.
 */
function convertUtcTimesToLocal(text, nowRef) {
  const src = String(text || '');
  if (!src) return src;
  const convertChunk = (chunk) => {
    let t = chunk.replace(UTC_STAMP_ISO_RE, (match, date, hh, mm, ss) => {
      const h = +hh; const m = +mm; const s = ss == null ? 0 : +ss;
      if (h > 23 || m > 59 || s > 59) return match;
      const d = new Date(Date.UTC(+date.slice(0, 4), +date.slice(5, 7) - 1, +date.slice(8, 10), h, m, s));
      if (Number.isNaN(d.getTime())) return match;
      return formatUtcConvertedDateTime(d);
    });
    t = t.replace(UTC_STAMP_TIME_RE, (match, pre, hh, mm, ss) => {
      const h = +hh; const m = +mm; const s = ss == null ? 0 : +ss;
      if (h > 23 || m > 59 || s > 59) return match;
      const ref = nowRef instanceof Date && !Number.isNaN(nowRef.getTime()) ? nowRef : new Date();
      const d = new Date(Date.UTC(ref.getUTCFullYear(), ref.getUTCMonth(), ref.getUTCDate(), h, m, s));
      return `${pre}${formatUtcConvertedTime(d)}`;
    });
    return t;
  };
  // Convert prose only. Fenced code blocks and inline `code` spans hold
  // literal data — timestamps there stay exactly as written — EXCEPT the
  // agent-authored ```tts summary fence, whose body is spoken prose and
  // converts like the rest of the reply.
  const parts = src.split(/(```[^\n]*\n[\s\S]*?(?:```|$)|`[^`\n]*`)/g);
  return parts.map((part, i) => {
    if (i % 2 === 0) return convertChunk(part);
    const fence = part.match(/^```([^\n]*)\n([\s\S]*)$/);
    if (fence && /(?:^|[\s.])tts\b/i.test(fence[1])) {
      return '```' + fence[1] + '\n' + convertChunk(fence[2]);
    }
    return part;
  }).join('');
}

/**
 * Speak-only pronunciation: numeric decimals → "point"; other no-space dotted
 * tokens (hostnames, file.tar.gz, v2.x labels after decimals handled) → "dot".
 * Sentence-ending ". " / ".\n" left alone. Optional light URL soften.
 * On-screen markdown is never passed through this — TTS string only.
 */
function pronounceForSpeech(text) {
  let t = String(text || '');
  if (!t) return t;

  // Soften raw URLs when they survived earlier scrub (optional / cheap).
  t = t.replace(/\bhttps?:\/\/[^\s<>\]]+/gi, (url) => {
    let u = url.replace(/^https?:\/\//i, '');
    u = u.replace(/[/?#].*$/, ''); // host only
    u = u.replace(/\/+/g, ' ');
    return u.trim() || 'link';
  });

  // Tilde approximations (speak-only): "~280" → "about 280"; "10~20" → "10 to 20".
  // Also applied earlier in scrubDenseSpeechTokens so path/punct wipes cannot drop them.
  t = t.replace(/(\d+(?:,\d{3})*(?:\.\d+)?)\s*~\s*(\d+(?:,\d{3})*(?:\.\d+)?)/g, '$1 to $2');
  t = t.replace(/~\s*(\d+(?:,\d{3})*(?:\.\d+)?)/g, 'about $1');
  t = t.replace(/\babout\s+about\b/gi, 'about');

  // Slash-separated alternatives (speak-only): "keep/delete" → "keep or delete".
  t = pronounceSlashColonTokens(t);
  t = t.replace(/\band\/or\b/gi, 'and or');
  t = t.replace(/(^|[^\/])\b([A-Za-z]+)\/([A-Za-z]+)\b(?!\/)(?!\.\w)/g, '$1$2 or $3');

  // 1) digit.digit → point (lookahead keeps 3.1.4-style version chains fully
  //    covered — "3.2.1" → "3 point 2 point 1", not "3 point 2 dot 1")
  t = t.replace(/(\d)\.(?=\d)/g, '$1 point ');
  // Collapse accidental double spaces from chained replaces
  t = t.replace(/\s{2,}/g, ' ');

  // 2) remaining no-space letter/digit joins across "." → dot
  //    (beakerboard.net, foo.bar.baz, file.tar.gz, api.v2 leftover labels)
  t = t.replace(/([A-Za-z0-9])\.([A-Za-z0-9])/g, '$1 dot $2');

  return t.replace(/\s{2,}/g, ' ').trim();
}

/**
 * Split cleaned prose into sentence-ish chunks for summary selection.
 * Protects dotted hostnames/decimals so "beakerboard.net" is one token.
 */
function splitSpeechSentences(text) {
  const src = protectSpeechDots(String(text || '').replace(/\s+/g, ' ').trim());
  if (!src) return [];
  const parts = src.match(/[^.!?]+[.!?]+|[^.!?]+$/g) || [];
  return parts
    .map((p) => restoreProtectedDots(p).trim())
    .filter((p) => p.length > 1);
}

/**
 * Finish a spoken sentence with terminal punctuation when missing.
 * Does not clip length — preserves the full grammatical sentence.
 */
function ensureSpokenSentence(sentence) {
  let s = String(sentence || '').replace(/\s+/g, ' ').trim();
  if (!s) return '';
  s = s.replace(/^\W+/, '').trim();
  if (!s) return '';
  if (!/[.!?]$/.test(s)) s = `${s.replace(/[,:;\-–—]+$/g, '').trim()}.`;
  return s.replace(/\s{2,}/g, ' ').trim();
}

/**
 * Extract a TTS summary marker from a hub reply (speak path only).
 * Preferred: fenced markdown ```tts … ``` (info string "tts").
 * Legacy: <tts-summary>…</tts-summary>.
 * Captures the COMPLETE marker body — every sentence in the fence is spoken,
 * since the fence is the agent-authored summary (no two-sentence cap).
 * Returns null when absent. Renderer keeps the inner prose and drops only the
 * fence/tags.
 */
function extractTtsSummaryTag(text) {
  const raw = String(text || '');
  if (!raw) return null;
  let inner = null;
  // Prefer markdown fence: ```tts / ``` tts (optional trailing info).
  const fence = raw.match(/(?:^|\n)```\s*tts\b[^\n]*\n([\s\S]*?)\n```[ \t]*(?=\n|$)/i);
  if (fence) {
    inner = fence[1];
  } else {
    const tag = raw.match(/<tts-summary\b[^>]*>([\s\S]*?)<\/tts-summary>/i);
    if (tag) inner = tag[1];
  }
  if (inner == null) return null;
  let body = cleanLineForSpeech(String(inner || '').replace(/\n+/g, ' '))
    .replace(/\s+/g, ' ')
    .trim();
  // Drop a residual label if a model nested TLDR inside the marker.
  body = body.replace(/^(?:\*\*\s*)?(?:TL\s*;\s*DR|TLDR)(?:\s*\*\*)?\s*:\s*/i, '').trim();
  if (!body) return null;

  // Speak the ENTIRE marker body — the fence is the agent-authored summary,
  // so every sentence in it is spoken (no two-sentence cap here). The
  // two-sentence limit only applies to the unlabeled prose fallback.
  const sentences = splitSpeechSentences(body)
    .map((s) => scrubDenseSpeechTokens(s))
    .map((s) => s.replace(/^\W+/, '').trim())
    .filter((s) => s && s.length > 1)
    .map((s) => ensureSpokenSentence(s))
    .filter(Boolean);
  if (!sentences.length) return null;
  let result = sentences.join(' ').replace(/\.{2,}/g, '.').replace(/\s{2,}/g, ' ').trim();
  if (!result) return null;
  return result;
}

/**
 * Extract a leading labeled TLDR block from a hub reply (speak path only).
 * Accepts **TLDR:** / TLDR: / **TL;DR:** / TL;DR: (case-insensitive) at the
 * start of the reply. Speaks the ENTIRE TLDR block — the label is the
 * agent-authored summary, so every sentence in it is spoken (the two-sentence
 * brevity is enforced when the summary is written, not by clipping playback;
 * operator report 2026-10-21: a two-sentence summary with internal periods,
 * e.g. "v2.1" / "e.g.", was clipped at the second period). Strips the label
 * word so it is not spoken. Returns null when absent.
 */
function extractLabeledTldr(text) {
  const raw = String(text || '').replace(/^\uFEFF/, '').trimStart();
  if (!raw) return null;
  // Leading label only (liberal markdown bold / TL;DR variants).
  const m = raw.match(
    /^(?:\*\*\s*)?(?:TL\s*;\s*DR|TLDR)(?:\s*\*\*)?\s*:\s*/i
  );
  if (!m) return null;
  let rest = raw.slice(m[0].length);
  // TLDR body ends at first blank line (then full answer), else end of text.
  const blank = rest.search(/\n\s*\n/);
  if (blank >= 0) rest = rest.slice(0, blank);
  // Soften markdown on the TLDR span only; keep pronounce/scrub for later.
  let body = cleanLineForSpeech(rest.replace(/\n+/g, ' ')).replace(/\s+/g, ' ').trim();
  // Drop any residual label token if bold/spacing left it behind.
  body = body.replace(/^(?:TL\s*;\s*DR|TLDR)\s*:\s*/i, '').trim();
  if (!body) return null;

  // Speak the ENTIRE TLDR block — the label marks the agent-authored summary,
  // so every sentence in it is spoken. Sentence splitters see abbreviation
  // periods ("e.g.", "v2.1") as boundaries, so a two-sentence summary can
  // yield more than two chunks; capping chunks clipped the summary at the
  // second period (operator report 2026-10-21).
  const sentences = splitSpeechSentences(body)
    .map((s) => scrubDenseSpeechTokens(s))
    .map((s) => s.replace(/^\W+/, '').trim())
    .filter((s) => s && s.length > 1)
    .map((s) => ensureSpokenSentence(s))
    .filter(Boolean);
  if (!sentences.length) return null;
  let result = sentences.join(' ').replace(/\.{2,}/g, '.').replace(/\s{2,}/g, ' ').trim();
  if (!result) return null;
  return result;
}

/**
 * Hub-reply TTS summary: prefer ```tts fence (or legacy <tts-summary>), then a
 * leading labeled TLDR (entire block spoken), otherwise the first two complete sentences
 * of the cleaned prose lead. Never a mid-sentence clip or full multi-paragraph
 * body dump. Full markdown stays on screen (fence/tags unwrapped by renderer).
 * Returns null when nothing usable remains (caller uses minimal fallback —
 * short acks may stay silent/fallback).
 */
function buildSpokenSummary(text) {
  const tagged = extractTtsSummaryTag(text);
  if (tagged) return tagged;

  const tldr = extractLabeledTldr(text);
  if (tldr) return tldr;

  // Ignore TTS markers if present so fallback prose is not polluted by fence lines.
  const stripped = String(text || '')
    .replace(/(?:^|\n)```\s*tts\b[^\n]*\n[\s\S]*?\n```[ \t]*(?=\n|$)/gi, '\n')
    .replace(/<tts-summary\b[^>]*>[\s\S]*?<\/tts-summary>/gi, ' ')
    .replace(/<\/?tts-summary\b[^>]*>/gi, ' ');
  const blocks = stripped.split(/\n{2,}/);
  const proseChunks = [];
  let inCodeBlock = false;
  let hadCode = false;
  let hadTable = false;
  let listHints = [];

  for (const block of blocks) {
    const trimmed = block.trim();
    if (!trimmed) continue;
    const lines = trimmed.split(/\n/);
    const fenceCount = (trimmed.match(/```/g) || []).length;

    if (inCodeBlock) {
      if (fenceCount % 2 === 1) inCodeBlock = false;
      continue;
    }
    if (trimmed.startsWith('```') || /^```/m.test(trimmed)) {
      if (fenceCount % 2 === 1) inCodeBlock = true;
      hadCode = true;
      continue;
    }

    const tableLines = lines.filter((l) => l.trim().startsWith('|'));
    if (tableLines.length >= 2) {
      hadTable = true;
      continue;
    }

    const listLines = lines.filter((l) => /^\s*(?:[-*]|\d+\.)\s/.test(l));
    if (listLines.length >= 2) {
      // Keep at most one short list cue from the first item — not the whole list.
      if (listHints.length < 1) {
        const first = scrubDenseSpeechTokens(
          cleanLineForSpeech(listLines[0].replace(/^\s*(?:[-*]|\d+\.)\s+/, ''))
        );
        if (first && first.length >= 12 && first.length <= 160) listHints.push(first);
      }
      // Also keep any non-list lead-in line in the same block (e.g. "Done when:")
      const lead = lines
        .filter((l) => !/^\s*(?:[-*]|\d+\.)\s/.test(l) && !/^\s*```/.test(l))
        .map((l) => scrubDenseSpeechTokens(cleanLineForSpeech(l)))
        .filter(Boolean)
        .join('. ');
      if (lead) proseChunks.push(lead);
      continue;
    }

    const prose = scrubDenseSpeechTokens(
      lines.map((l) => cleanLineForSpeech(l)).join('. ')
    );
    if (prose) proseChunks.push(prose);
  }

  let combined = proseChunks.join('. ').replace(/\s{2,}/g, ' ').trim();
  // Drop leftover empty shells after scrub
  combined = scrubDenseSpeechTokens(combined)
    .replace(/(?:^|\s)(?:link|path|file)(?:\s|$)/gi, ' ')
    .replace(/\s{2,}/g, ' ')
    .replace(/\.\s*\./g, '.')
    .trim();

  const sentences = splitSpeechSentences(combined)
    .map((s) => scrubDenseSpeechTokens(s))
    .map((s) => s.replace(/^\W+/, '').trim())
    .filter((s) => {
      if (!s || s.length < 10) return false;
      // Reject leftover path-heavy, symbol-heavy, or hollow fragments
      const words = s.split(/\s+/).filter((w) => /[A-Za-z]{2,}/.test(w));
      if (words.length < 2) return false;
      // Need at least one content word that is not a weak verb/noun shell
      const content = words.filter((w) =>
        !/^(?:updated|changed|modified|edited|touched|fixed|added|removed|deleted|see|check|files?|paths?|commits?|scripts?|docs?|agents?|and|or|with|the|a|an|to|of|in|on|at|for|from|via|also|main|master|public|live|hub|static|applied)$/i.test(w)
      );
      if (content.length < 1 && words.length < 4) return false;
      const wordChars = (s.match(/[A-Za-z]/g) || []).length;
      return wordChars >= 8 && wordChars / Math.max(s.length, 1) > 0.5;
    });

  let result = '';
  if (sentences.length) {
    // Contract: speak up to two complete lead sentences — no word/char mid-cuts.
    // One usable sentence (short ack / single-line) stays one sentence; never invent a second.
    result = sentences
      .slice(0, 2)
      .map((s) => ensureSpokenSentence(s))
      .filter(Boolean)
      .join(' ')
      .replace(/\.{2,}/g, '.')
      .replace(/\s{2,}/g, ' ')
      .trim();
  }

  // If prose was empty but structure existed, give a tiny structural cue.
  if (!result) {
    if (listHints.length) {
      const cue = ensureSpokenSentence(listHints[0]);
      result = cue
        ? `Reply covers ${cue.replace(/[.!?]+$/g, '')}. Details are on screen.`
        : '';
    } else if (hadCode || hadTable) {
      result = 'Reply ready — see the console.';
    }
  }

  if (!result) return null;
  result = result.replace(/\.{2,}/g, '.').replace(/\s{2,}/g, ' ').trim();
  // Guard absurdly short noise
  if (result.length < 12) return null;
  return result;
}

/** Minimal fallback when summary generation yields nothing useful. */
const TTS_REPLY_FALLBACK = 'Reply ready — see the console.';

function buildSpokenText(text) {
  const blocks = String(text || '').split(/\n{2,}/);
  const spoken = [];
  let inCodeBlock = false;

  for (const block of blocks) {
    const trimmed = block.trim();
    if (!trimmed) continue;
    const lines = trimmed.split(/\n/);
    const fenceCount = (trimmed.match(/```/g) || []).length;

    if (inCodeBlock) {
      if (fenceCount % 2 === 1) inCodeBlock = false;
      continue;
    }
    if (trimmed.startsWith('```')) {
      if (fenceCount % 2 === 1) inCodeBlock = true;
      spoken.push("Here's a code snippet.");
      continue;
    }

    const tableLines = lines.filter((l) => l.trim().startsWith('|'));
    if (tableLines.length >= 2) {
      const dataRows = tableLines.filter((l) => !/^[\s|:-]+$/.test(l));
      spoken.push(`Here's a table with ${Math.max(dataRows.length - 1, 0)} rows.`);
      continue;
    }

    const listLines = lines.filter((l) => /^\s*(?:[-*]|\d+\.)\s/.test(l));
    if (listLines.length >= 2) {
      if (listLines.length <= 3) {
        const items = listLines.map((l) =>
          cleanLineForSpeech(l.replace(/^\s*(?:[-*]|\d+\.)\s+/, ''))
        );
        spoken.push(`${items.join('. ')}.`);
      } else {
        const first = cleanLineForSpeech(listLines[0].replace(/^\s*(?:[-*]|\d+\.)\s+/, ''));
        const second = cleanLineForSpeech(listLines[1].replace(/^\s*(?:[-*]|\d+\.)\s+/, ''));
        spoken.push(`Here are ${listLines.length} items, including ${first}, and ${second}.`);
      }
      continue;
    }

    const prose = lines.map((l) => cleanLineForSpeech(l)).join('. ');
    if (prose.length > 800) {
      const cutoff = prose.substring(0, 500);
      const lastPeriod = cutoff.lastIndexOf('.');
      if (lastPeriod > 100) spoken.push(prose.substring(0, lastPeriod + 1));
      else spoken.push(`${cutoff}.`);
      spoken.push('You can read the rest on screen.');
    } else if (prose) {
      spoken.push(prose);
    }
  }

  let result = spoken.join(' ').trim();
  result = result.replace(/\.{2,}/g, '.').replace(/\s{2,}/g, ' ');
  return result || null;
}

/**
 * Chunk long text so Chrome does not silently drop multi-minute utterances.
 * Prefer sentence boundaries under ~180 chars.
 */
function chunkSpokenText(text, maxLen) {
  const limit = maxLen || 180;
  const src = String(text || '').replace(/\s+/g, ' ').trim();
  if (!src) return [];
  if (src.length <= limit) return [src];
  const parts = [];
  let rest = src;
  while (rest.length > limit) {
    let cut = -1;
    const window = rest.slice(0, limit + 1);
    const m = window.match(/.*[.!?][\s]/);
    if (m && m[0].length > 40) cut = m[0].length;
    if (cut < 0) {
      const sp = rest.lastIndexOf(' ', limit);
      cut = sp > 40 ? sp : limit;
    }
    parts.push(rest.slice(0, cut).trim());
    rest = rest.slice(cut).trim();
  }
  if (rest) parts.push(rest);
  return parts.filter(Boolean);
}

function clearBrowserUtteranceState() {
  ttsCurrentUtterance = null;
  ttsUtteranceQueue = [];
  stopTtsKeepAlive();
}

/**
 * Queue and speak via speechSynthesis. Retains utterance refs (Chrome GC fix).
 * @param {string} spokenText already-built spoken text
 * @param {number} gen play generation — abort if stopTtsSpeech advanced it
 * @returns {boolean}
 */
function speakViaBrowserTts(spokenText, gen) {
  const playGen = gen == null ? ttsPlayGen : gen;
  const synth = getSpeechSynthesis();
  if (!synth) {
    setTtsUnavailable('No TTS (oddbeaker-tts down; speechSynthesis missing)');
    logTtsSpeakErrorOnce('speechSynthesis missing');
    return false;
  }
  // Disabled or superseded — never queue browser speech.
  if (!ttsPlayStillActive(playGen)) return false;

  const chunks = chunkSpokenText(spokenText, 180);
  if (!chunks.length) return false;

  ensureTtsResumed();
  const voices = getTtsVoices();
  if (!voices.length) {
    setTtsUnavailable('No TTS (oddbeaker-tts down; empty browser voice list)');
  } else if (ttsUnavailableReason) {
    setTtsUnavailable('');
  }

  let preferred = null;
  try {
    preferred = voices.find((v) =>
      v.name.includes('Google') || v.name.includes('Samantha') || v.name.includes('Daniel')
    ) || null;
  } catch (_) { /* ignore */ }

  const utterances = chunks.map((chunk) => {
    // Chrome speechSynthesis often clips the final word/syllable. A trailing
    // pause marker keeps the real last word fully inside the spoken span.
    const padded = /[.!?…]\s*$/.test(chunk) ? `${chunk} ` : `${chunk}. `;
    const u = new SpeechSynthesisUtterance(padded);
    u.rate = 1.0;
    u.pitch = 1.0;
    u.volume = 1.0;
    if (preferred) {
      try { u.voice = preferred; } catch (_) { /* ignore */ }
    }
    return u;
  });

  // Retain ALL chunks so GC cannot kill mid-queue speech.
  ttsUtteranceQueue = utterances;
  ttsCurrentUtterance = utterances[0] || null;
  startTtsKeepAlive();
  logTtsDebug('browser speak start', { chunks: chunks.length, chars: spokenText.length });

  let idx = 0;
  const finishOk = () => {
    if (!ttsPlayStillActive(playGen)) return;
    clearBrowserUtteranceState();
    logTtsDebug('browser speak end');
  };

  const speakNext = () => {
    if (!ttsPlayStillActive(playGen)) return;
    if (idx >= utterances.length) {
      finishOk();
      return;
    }
    const u = utterances[idx];
    ttsCurrentUtterance = u;
    let settled = false;
    const advance = () => {
      if (settled) return;
      settled = true;
      idx += 1;
      // Yield a tick between chunks so cancel/resume state settles.
      setTimeout(speakNext, 0);
    };
    u.onend = () => advance();
    u.onerror = (ev) => {
      const errName = ev && ev.error ? String(ev.error) : 'error';
      // 'interrupted' / 'canceled' are expected when we stop for a newer reply.
      if (errName === 'interrupted' || errName === 'canceled') {
        logTtsDebug('utterance interrupted', errName);
        // Do not advance — stopTtsSpeech owns the gen bump; leave queue.
        return;
      }
      logTtsSpeakErrorOnce(errName);
      logTtsDebug('utterance error', errName);
      advance();
    };

    const doSpeak = (isRetry) => {
      // Toggle OFF / newer speak must never call synth.speak.
      if (!ttsPlayStillActive(playGen)) return;
      try {
        ensureTtsResumed();
        synth.speak(u);
        ensureTtsResumed();
        // If speak() no-op'd (Chrome after cancel), retry once shortly.
        if (!isRetry) {
          setTimeout(() => {
            if (!ttsPlayStillActive(playGen) || settled) return;
            try {
              if (!synth.speaking && !synth.pending) {
                logTtsDebug('browser speak retry (idle after speak)');
                doSpeak(true);
              }
            } catch (err) {
              logTtsSpeakErrorOnce(err);
            }
          }, 50);
        }
      } catch (err) {
        logTtsSpeakErrorOnce(err);
        advance();
      }
    };

    // First chunk: yield after cancel() so Chrome accepts the new utterance.
    if (idx === 0) setTimeout(() => doSpeak(false), 0);
    else doSpeak(false);
  };

  speakNext();
  return true;
}

/**
 * Speak text: prefer oddbeaker-tts via /api/tts/*; fall back to speechSynthesis
 * ONLY when the service is actually down/unreachable — never after a successful
 * Kokoro synthesize whose local play hit autoplay/decode issues.
 * @param {string} text raw or already-built spoken text
 * @param {{ raw?: boolean, summary?: boolean }} [opts]
 *   raw=true skips preprocess (confirmation phrases).
 *   summary=true (hub replies) speaks ```tts fence contents when present
 *   (legacy <tts-summary> still accepted), else a leading labeled TLDR
 *   (entire block, label not spoken), else the first two complete lead
 *   sentences — never a mid-sentence clip and never the full multi-paragraph
 *   body. Short single-sentence acks stay one sentence. Summary text is
 *   normalized through the hub's AI spoken-form layer (/api/tts/normalize,
 *   same as Library Listen) before synthesis; no summarizer sidecar is
 *   called. On summary failure uses TTS_REPLY_FALLBACK (or silence if even
 *   that is empty) — never dumps the full reply.
 * @returns {boolean} true if a speak attempt was started (may finish async)
 */
function speakTtsText(text, opts) {
  if (!ttsEnabled) return false;
  // Agent-authored UTC/Zulu/GMT timestamps are converted to the operator's
  // local time up front so every speak path (raw, summary extraction, full
  // text) matches what the chat display shows (hub dispatch 2026-12-31).
  const src = convertUtcTimesToLocal(String(text || ''));
  let spokenText = null;
  let pendingSummary = null;
  let preGen = null;
  if (opts && opts.raw) {
    spokenText = src.trim();
  } else if (opts && opts.summary) {
    // Hub-written summary bubbles only (2026-11-30): agent-authored ```tts
    // fence / labeled TLDR stay primary; fence-less replies use the inline
    // two-sentence lead summary.
    let summaryText = null;
    try {
      summaryText = extractTtsSummaryTag(src) || extractLabeledTldr(src);
    } catch (err) {
      logTtsDebug('summary failed', String(err && err.message || err));
    }
    if (!summaryText) {
      try {
        summaryText = buildSpokenSummary(src);
      } catch (err) {
        logTtsDebug('summary failed', String(err && err.message || err));
      }
    }
    const fallbackText = summaryText || TTS_REPLY_FALLBACK;
    // Stop prior speech now (instant Stop semantics); the normalized summary
    // only speaks if this generation is still current when it lands.
    stopTtsSpeech();
    preGen = ttsPlayGen;
    pendingSummary = normalizeSummarySpeech(fallbackText);
  } else {
    spokenText = buildSpokenText(src);
  }
  if (pendingSummary) {
    pendingSummary
      .then((resolved) => { speakResolvedTtsText(resolved, opts, preGen); })
      .catch(() => { speakResolvedTtsText(TTS_REPLY_FALLBACK, opts, preGen); });
    return true;
  }
  return speakResolvedTtsText(spokenText, opts, preGen);
}

/**
 * Shared tail of the speak pipeline: pronounce → generation check →
 * server/browser synthesis. preGen is set only for the async summary path
 * (hub-written summary normalized via /api/tts/normalize before speaking),
 * where prior speech was already stopped before the await began.
 */
function speakResolvedTtsText(spokenText, opts, preGen) {
  if (!ttsEnabled) return false;
  // Pronounce domains/decimals for speech engines; skip raw confirmations.
  if (spokenText && !(opts && opts.raw)) {
    spokenText = pronounceForSpeech(spokenText);
  }
  if (!spokenText) return false;

  let gen;
  if (preGen != null) {
    gen = preGen;
    if (!ttsPlayStillActive(gen)) return false;
  } else {
    // Bump gen + stop prior audio/utterance.
    stopTtsSpeech();
    gen = ttsPlayGen;
    // Disable can race the lines above; never start a new speak when already off.
    if (!ttsEnabled || !ttsPlayStillActive(gen)) return false;
  }
  logTtsDebug('speakTtsText', { raw: !!(opts && opts.raw), chars: spokenText.length });

  // Always try server unless a recent probe proved it down (sticky-false expires).
  const tryServer = ttsServerAvailable !== false
    || !ttsServerProbedAt
    || (Date.now() - ttsServerProbedAt) >= TTS_REPROBE_MS;

  if (tryServer) {
    (async () => {
      let allowBrowserFallback = true;
      try {
        if (ttsServerAvailable !== true) await probeTtsServer(false);
        // Toggle OFF must win over any in-flight synthesize/play.
        if (!ttsPlayStillActive(gen)) return;
        // Probe said down → browser. Probe unknown/true → attempt synthesize.
        if (ttsServerAvailable === false) {
          logTtsDebug('server unavailable → browser');
        } else {
          const ok = await speakViaServerTts(spokenText, gen);
          if (!ttsPlayStillActive(gen)) return;
          if (ok) {
            if (ttsUnavailableReason) setTtsUnavailable('');
            updateTtsToggleUi();
            return;
          }
          // Declined without throw (gen race / empty) — do not browser-noise.
          allowBrowserFallback = false;
          logTtsDebug('server speak declined (no browser fallback)');
        }
      } catch (err) {
        const msg = String(err && err.message || err || '');
        const playOnly = !!(err && (err.code === 'tts_play_failed' || err.serverOk));
        if (playOnly) {
          if (ttsPlayFailureAllowsBrowserFallback(err)) {
            // Default-on with no gesture yet: playback refused by the autoplay
            // gate — fall back to browser speech instead of failing silently.
            allowBrowserFallback = true;
            logTtsSpeakErrorOnce(err);
            logTtsDebug('server play blocked (no user gesture yet) → browser', msg);
          } else {
            // Kokoro synthesized OK; local play failed. Stay on server path — never
            // speechSynthesis (that was the unwanted fallback the operator heard).
            allowBrowserFallback = false;
            ttsServerAvailable = true;
            logTtsSpeakErrorOnce(err);
            logTtsDebug('server play failed (no browser fallback)', msg);
            if (ttsUnavailableReason) setTtsUnavailable('');
            updateTtsToggleUi();
          }
        } else {
          // Transport/API failure — real service problem.
          if (/synthesize HTTP|missing proxied|Failed to fetch|NetworkError|TTS unavailable|502|503|401|403/i.test(msg)
            || /tts audio HTTP|TypeError/i.test(msg)) {
            ttsServerAvailable = false;
            ttsServerProbedAt = Date.now();
          }
          if (!ttsPlayStillActive(gen)) return;
          logTtsSpeakErrorOnce(err);
          logTtsDebug('server speak failed → browser', msg);
        }
      }
      if (!ttsPlayStillActive(gen)) return;
      if (!allowBrowserFallback) return;
      softUnlockBrowserSynth();
      if (!speakViaBrowserTts(spokenText, gen)) noteTtsNeedsGesture();
      updateTtsToggleUi();
    })();
    return true;
  }

  softUnlockBrowserSynth();
  const browserSpoke = speakViaBrowserTts(spokenText, gen);
  if (!browserSpoke) noteTtsNeedsGesture();
  return browserSpoke;
}

function speakHubReply(text) {
  // Hub replies: full markdown stays in the console UI; TTS gets
  // ```tts fence body (or legacy <tts-summary>) when present, else labeled
  // TLDR (entire block), else first two complete lead sentences.
  logTtsDebug('speakHubReply', { chars: String(text || '').length, mode: 'summary' });
  speakTtsText(text, { summary: true });
}

/**
 * AI spoken-form normalization for summary speech (hub dispatch 2026-11-30):
 * summary-bubble text goes through the same normalization layer the Library
 * Listen pipeline uses (POST /api/tts/normalize — the hub LLM rewrites
 * symbol-heavy / numeric prose into spoken form) before synthesis. Cheap
 * pre-filter: text with no digits and no symbol-prone tokens skips the LLM
 * entirely (zero added latency for plain prose). Any failure returns the
 * un-normalized text — normalization can never block or degrade the speak
 * path. Normalization can never block or degrade the speak path.
 */
const TTS_NORMALIZE_TOKEN_RE = /[\d\/&%@#+=<>|\\*~^$[\]{}]/;

async function normalizeSummarySpeech(text) {
  const source = String(text || '');
  if (!TTS_NORMALIZE_TOKEN_RE.test(source)) return source;
  const t0 = Date.now();
  try {
    const res = await fetch('/api/tts/normalize', {
      method: 'POST',
      credentials: 'same-origin',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ text: source }),
    });
    if (!res.ok) {
      logTtsDebug('normalize HTTP ' + res.status);
      return source;
    }
    const data = await res.json().catch(() => null);
    const out = data && typeof data.normalized === 'string' ? data.normalized.trim() : '';
    if (!out) {
      logTtsDebug('normalize returned no text');
      return source;
    }
    // Hallucination guard (incident 2026-12-27): the summary is the
    // agent-authored fence body — the spoken text must never grow into a
    // full-reply-sized monologue or grow markdown structure the summary does
    // not have. A "rewrite" that is far longer than its input or still
    // carries ``` fences is not a translation; speak the un-normalized
    // summary instead (always safe, matches the on-screen bubble).
    if (out.length > source.length * 2 + 80 || /```/.test(out)) {
      logTtsDebug('normalize rejected (unfaithful rewrite)', {
        inChars: source.length,
        outChars: out.length,
      });
      return source;
    }
    logTtsDebug('normalize used', { ms: Date.now() - t0, chars: out.length });
    return out;
  } catch (err) {
    logTtsDebug('normalize failed', String(err && err.message || err));
    return source;
  }
}

/**
 * Unlock media under the toggle-ON user gesture:
 * 1) AudioContext.resume() — primary path for async Kokoro WAV via Web Audio
 * 2) silent HTMLAudio data-URI — secondary unlock for element fallback
 */
function unlockHtmlAudioGesture() {
  // Web Audio unlock (survives across async synthesize → hub replies).
  try {
    ensureTtsAudioContext().catch(() => {});
  } catch (_) { /* ignore */ }
  try {
    if (typeof Audio === 'undefined') return;
    // Minimal valid WAV (very short silence).
    const silent = new Audio(
      'data:audio/wav;base64,UklGRiQAAABXQVZFZm10IBAAAAABAAEARKwAAIhYAQACABAAZGF0YQAAAAA='
    );
    silent.volume = 0.01;
    const p = silent.play();
    if (p && typeof p.then === 'function') {
      p.then(() => {
        try { silent.pause(); } catch (_) { /* ignore */ }
      }).catch(() => { /* autoplay still blocked — Web Audio path may still work */ });
    }
  } catch (_) { /* ignore */ }
}

/**
 * Soft browser unlock used when starting a speak outside the original click
 * (hub replies). Does not cancel in-flight speech; only resumes synth + AudioContext.
 */
function softUnlockBrowserSynth() {
  try {
    if (ttsAudioCtx && ttsAudioCtx.state === 'suspended') {
      ttsAudioCtx.resume().catch(() => {});
    }
  } catch (_) { /* ignore */ }
  const synth = getSpeechSynthesis();
  if (!synth) return;
  try {
    ensureTtsResumed();
    if (synth.paused) synth.resume();
  } catch (_) { /* ignore */ }
}

/** Unlock autoplay + confirm enable inside the user-gesture click chain. */
function primeTtsOnEnable() {
  ttsGestureUnlocked = true;
  // Warm browser synth + unlock Web Audio / HTMLAudio under this click.
  // Hard-stop on disable may have left AudioContext suspended and synth paused.
  try {
    const synth = getSpeechSynthesis();
    if (synth) {
      synth.cancel();
      ensureTtsResumed();
      getTtsVoices();
    }
  } catch (err) {
    logTtsSpeakErrorOnce(err);
  }
  unlockHtmlAudioGesture();
  // Explicit resume under this user gesture (survives prior hard-stop suspend).
  try {
    ensureTtsAudioContext().catch(() => {});
  } catch (_) { /* ignore */ }
  // Re-probe so toggle-ON picks up a newly started oddbeaker-tts daemon
  // (and clears any sticky-false from a pre-login 401 probe).
  ttsServerAvailable = null;
  ttsServerProbedAt = 0;
  const ok = speakTtsText('Text to speech on.', { raw: true });
  if (ok) setTtsUnavailable('');
  updateTtsToggleUi();
  logTtsDebug('primed on enable');
}

function maybeSpeakNewHubReplies(messages) {
  const list = Array.isArray(messages) ? messages : [];
  let latestHub = null;
  for (let i = list.length - 1; i >= 0; i -= 1) {
    const m = list[i];
    if (!m || m.role !== 'hub') continue;
    if (!String(m.content || '').trim()) continue;
    latestHub = m;
    break;
  }
  const key = hubMessageKey(latestHub);
  if (!ttsPrimed) {
    ttsPrimed = true;
    lastSpokenHubKey = key;
    logTtsDebug('prime baseline hub key', key ? key.slice(0, 60) : '');
    return;
  }
  if (!key || key === lastSpokenHubKey) return;
  lastSpokenHubKey = key;
  if (ttsEnabled && latestHub) {
    softUnlockBrowserSynth();
    speakHubReply(latestHub.content);
  }
}

function setTtsEnabled(on, opts) {
  const next = !!on;
  const wasOn = ttsEnabled;
  // Set flag first so in-flight async speak paths see disabled immediately.
  ttsEnabled = next;
  saveTtsEnabled(ttsEnabled);
  updateTtsToggleUi();
  if (!ttsEnabled) {
    // Hard stop: cancel audio/synth, suspend Web Audio, do not resume synth.
    stopTtsSpeech({ hard: true });
    return;
  }
  // Prime only on user toggle ON (click gesture unlocks later async speaks).
  if (opts && opts.prime && !wasOn) {
    primeTtsOnEnable();
  }
}

/** Probe oddbeaker-tts after session is ready (avoids sticky-false from pre-login 401). */
function refreshTtsServerProbe() {
  probeTtsServer(true).then(() => updateTtsToggleUi()).catch(() => {});
}

// --- Mic button: dictation via oddbeaker-stt (2026-11-18) -------------------

let sttAvailable = null; // null = unknown, true/false after probe
let sttProbedAt = 0;
const STT_REPROBE_MS = 5 * 60 * 1000;
let micRecording = false;
let micRecorder = null;
let micStream = null;
let micChunks = [];
let sttDownLogged = false;
let sttLastError = '';
let sttLastUrl = '';
/** Multipart field name for the audio blob, as reported by the STT proxy
 * health endpoint (matches the configured backend; oddbeaker-stt = "file"). */
let sttField = 'file';
let sttReprobeTimer = null;
let sttReprobeStep = 0;
const STT_REPROBE_STEPS_MS = [10 * 1000, 20 * 1000, 40 * 1000];
const STT_REPROBE_CAP_MS = 60 * 1000;

/** While STT is believed down, keep re-probing (10s → 20s → 40s, then 60s cap)
 * so a transient failure (engine still loading its model after a restart,
 * control-plane restart, brief network hiccup) recovers on its own instead of
 * leaving the mic disabled until the next page reload. */
function scheduleSttReprobe() {
  if (typeof setTimeout !== 'function') return;
  if (sttReprobeTimer) clearTimeout(sttReprobeTimer);
  const delay = sttReprobeStep < STT_REPROBE_STEPS_MS.length
    ? STT_REPROBE_STEPS_MS[sttReprobeStep]
    : STT_REPROBE_CAP_MS;
  sttReprobeStep += 1;
  sttReprobeTimer = setTimeout(() => {
    sttReprobeTimer = null;
    if (sttAvailable === false) probeSttServer(true).catch(() => {});
  }, delay);
}

/** Re-probe as soon as the tab is looked at again or the network returns. */
function bindSttReprobeListeners() {
  if (bindSttReprobeListeners.bound) return;
  bindSttReprobeListeners.bound = true;
  if (typeof document !== 'undefined' && document.addEventListener) {
    document.addEventListener('visibilitychange', () => {
      if (!document.hidden && sttAvailable === false) probeSttServer(true).catch(() => {});
    });
  }
  if (typeof window !== 'undefined' && window.addEventListener) {
    window.addEventListener('online', () => {
      if (sttAvailable === false) probeSttServer(true).catch(() => {});
    });
  }
}

/** Probe the STT service (via the control-plane proxy) and update the mic button. */
async function probeSttServer(force) {
  const now = Date.now();
  if (!force && sttAvailable === true) return true;
  if (!force && sttAvailable === false && (now - sttProbedAt) < STT_REPROBE_MS) {
    return false;
  }
  try {
    const res = await fetch('/api/stt/health', { credentials: 'same-origin' });
    if (!res.ok) {
      // 401/403 before the session is ready is not "service down" — leave unknown.
      if (res.status === 401 || res.status === 403) return sttAvailable === true;
      sttAvailable = false;
      sttProbedAt = now;
      sttLastError = `health check failed (HTTP ${res.status})`;
      updateMicButtonUi();
      scheduleSttReprobe();
      return false;
    }
    const data = await res.json().catch(() => ({}));
    sttAvailable = !!(data && data.available);
    sttProbedAt = now;
    if (sttAvailable) {
      sttLastError = '';
      sttLastUrl = '';
      sttField = (data && typeof data.field === 'string' && data.field) ? data.field : 'file';
      sttReprobeStep = 0;
      if (sttReprobeTimer) { clearTimeout(sttReprobeTimer); sttReprobeTimer = null; }
    } else {
      sttLastError = (data && data.error) || 'service reported unavailable';
      sttLastUrl = (data && data.url) || '';
      scheduleSttReprobe();
    }
  } catch (_) {
    sttAvailable = false;
    sttProbedAt = now;
    sttLastError = 'health check unreachable';
    scheduleSttReprobe();
  }
  updateMicButtonUi();
  return sttAvailable === true;
}

/** Show the mic only when the browser can record; grey it out when STT is down. */
function updateMicButtonUi() {
  const btn = document.getElementById('micBtn');
  if (!btn) return;
  const MicAudioCtx = window.AudioContext || window.webkitAudioContext;
  const hasMedia = typeof navigator !== 'undefined'
    && navigator.mediaDevices
    && typeof navigator.mediaDevices.getUserMedia === 'function'
    && (typeof MicAudioCtx === 'function' || typeof window.MediaRecorder === 'function');
  if (!hasMedia) {
    // Never hide the button silently: on insecure origins (http:// over a LAN
    // IP) browsers hide navigator.mediaDevices entirely, which read as "the
    // mic button vanished after the upgrade". Show it disabled with the fix.
    const insecure = typeof window.isSecureContext === 'boolean' && !window.isSecureContext;
    btn.hidden = false;
    btn.disabled = true;
    btn.classList.remove('recording');
    btn.title = insecure
      ? 'Microphone needs a secure context — open the console via https:// or http://localhost'
      : 'Microphone not supported in this browser';
    if (insecure) {
      try { console.info('BizAgent: mic disabled — page is not a secure context (open via https:// or http://localhost)'); } catch (_) { /* ignore */ }
    }
    return;
  }
  btn.hidden = false;
  btn.classList.toggle('recording', !!micRecording);
  if (sttAvailable === false) {
    // Greyed but CLICKABLE: a disabled button never fires click events, which
    // made the click-to-re-probe path unreachable — one transient probe
    // failure (e.g. the engine still loading its model after a restart, so
    // the port refuses connections while systemctl already says "running")
    // then kept the mic disabled until the next page reload.
    btn.classList.remove('recording');
    btn.classList.add('stt-down');
    btn.setAttribute('aria-disabled', 'true');
    // Observable, not silent: the tooltip carries the exact recovery command
    // plus the last probe failure, so a wrong BIZAGENT_STT_URL or an outdated
    // control plane (HTTP 404) is diagnosable instead of reading as "down".
    btn.title = 'Voice input unavailable: STT not running — start with: systemctl --user start oddbeaker-stt'
      + (sttLastError ? ` (last check: ${sttLastError}${sttLastUrl ? ` at ${sttLastUrl}` : ''})` : '');
    if (!sttDownLogged) {
      sttDownLogged = true;
      try {
        console.info(
          'BizAgent: voice input unavailable — STT service not running.'
          + ' Health: http://127.0.0.1:9202/health (proxied at /api/stt/health).'
          + ' Restart: systemctl --user restart oddbeaker-stt'
          + ' (or re-run scripts/install-oddbeaker-stt.sh).'
          + (sttLastError ? ` Last check: ${sttLastError}${sttLastUrl ? ` at ${sttLastUrl}` : ''}.` : '')
        );
      } catch (_) { /* ignore */ }
    }
  } else {
    sttDownLogged = false;
    btn.disabled = false;
    btn.classList.remove('stt-down');
    btn.removeAttribute('aria-disabled');
    btn.title = micRecording ? 'Stop recording' : 'Dictate (speech to text)';
  }
}

/** Small error hint without touching the chat input. */
function showMicHint(message) {
  setAuthStatus(message, 'warn');
}

/** Insert transcribed text into the composer input (never auto-sends). */
function insertTranscript(text) {
  const input = document.getElementById('messageInput');
  if (!input) return;
  const trimmed = String(text || '').trim();
  if (!trimmed) return;
  const existing = input.value;
  // Remember the pre-insertion value so the edit watcher can diff the user's
  // corrections against exactly what STT produced (voice dictionary learning).
  const before = existing;
  input.value = existing && !/\s$/.test(existing) ? `${existing} ${trimmed}` : existing + trimmed;
  input.focus();
  // Move the caret to the end.
  try {
    input.setSelectionRange(input.value.length, input.value.length);
  } catch (_) { /* ignore */ }
  armSttEditWatcher(before, trimmed);
}

async function transcribeMicBlob(blob) {
  const form = new FormData();
  const type = (blob && blob.type) || '';
  const ext = type.includes('wav') ? 'wav' : type.includes('webm') ? 'webm' : 'audio';
  // Field name comes from the STT proxy health payload (BIZAGENT_STT_FIELD on
  // the server, default "file" for oddbeaker-stt). Sending the wrong name made
  // the FastAPI upstream reject every recording with 422 "Field required".
  form.append(sttField, blob, `dictation.${ext}`);
  let res;
  try {
    res = await fetch('/api/stt/transcribe', {
      method: 'POST',
      credentials: 'same-origin',
      body: form,
    });
  } catch (_) {
    const err = new Error('STT service unreachable');
    err.sttDown = true;
    throw err;
  }
  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    const err = new Error(data && data.error ? data.error : `STT failed (${res.status})`);
    // Only a control-plane→engine transport failure means "service down";
    // a 4xx/5xx from the engine itself means the engine is UP but the request
    // failed (bad audio, engine error) — disabling the mic there was wrong.
    err.sttDown = res.status === 502 || res.status === 503;
    throw err;
  }
  return data;
}

async function toggleMicRecording() {
  if (micRecording) {
    // Stop: onstop handler transcribes and inserts the text.
    try { micRecorder.stop(); } catch (_) { cleanupMicRecording(); }
    return;
  }
  if (sttAvailable === false) {
    // Re-probe once on click; if still down, surface a hint.
    const ok = await probeSttServer(true);
    if (!ok) {
      showMicHint('Speech to text unavailable — STT service is down. Chat input unaffected.');
      return;
    }
  }
  const MicAudioCtx = window.AudioContext || window.webkitAudioContext;
  if (!navigator.mediaDevices || (!MicAudioCtx && !window.MediaRecorder)) {
    showMicHint('This browser does not support audio recording.');
    return;
  }
  let stream;
  try {
    stream = await navigator.mediaDevices.getUserMedia({ audio: true });
  } catch (err) {
    showMicHint('Microphone access denied or unavailable.');
    return;
  }
  micStream = stream;
  micChunks = [];
  let recorder;
  try {
    // Prefer raw PCM capture encoded as WAV: the STT backend decodes uploads
    // with soundfile (libsndfile), which cannot open the compressed containers
    // MediaRecorder produces (webm/opus in Chrome, ogg/opus in Firefox) —
    // every recording failed with "Format not recognised". WAV is universally
    // decodable; MediaRecorder stays only as a legacy-browser fallback.
    recorder = MicAudioCtx ? createWavMicRecorder(stream, MicAudioCtx) : new MediaRecorder(stream);
  } catch (err) {
    cleanupMicRecording();
    showMicHint('Audio recording is not supported in this browser.');
    return;
  }
  micRecorder = recorder;
  if (typeof recorder.ondataavailable !== 'undefined') {
    recorder.ondataavailable = (event) => {
      if (event.data && event.data.size > 0) micChunks.push(event.data);
    };
  }
  recorder.onstop = async () => {
    const blob = recorder.blob || new Blob(micChunks, { type: recorder.mimeType || 'audio/webm' });
    cleanupMicRecording();
    if (!blob.size) {
      showMicHint('No audio captured — try again.');
      return;
    }
    setAuthStatus('Transcribing...', 'pending');
    try {
      const data = await transcribeMicBlob(blob);
      insertTranscript(data.cleaned || data.text || data.verbatim || '');
      setAuthStatus(displayName ? `Signed in as ${displayName}` : 'Signed in', 'ok');
    } catch (err) {
      showMicHint(err.message || 'Speech to text failed. Chat input unaffected.');
      if (err && err.sttDown) {
        sttAvailable = false;
        sttProbedAt = Date.now();
        sttLastError = err.message || 'transcribe unreachable';
        updateMicButtonUi();
        scheduleSttReprobe();
      }
    }
  };
  recorder.onerror = () => {
    cleanupMicRecording();
    showMicHint('Recording failed. Chat input unaffected.');
  };
  try {
    if (typeof recorder.start === 'function') recorder.start();
  } catch (err) {
    cleanupMicRecording();
    showMicHint('Could not start recording. Chat input unaffected.');
    return;
  }
  micRecording = true;
  updateMicButtonUi();
}

/** Concatenate recorded Float32 chunks into one mono buffer. */
function mergeFloat32Chunks(chunks) {
  let total = 0;
  for (const c of chunks) total += c.length;
  const out = new Float32Array(total);
  let off = 0;
  for (const c of chunks) {
    out.set(c, off);
    off += c.length;
  }
  return out;
}

/** Encode mono float samples (-1..1) as a 16-bit PCM WAV Blob. */
function encodeWavBlob(samples, sampleRate) {
  const pcm = new Int16Array(samples.length);
  for (let i = 0; i < samples.length; i++) {
    const s = Math.max(-1, Math.min(1, samples[i]));
    pcm[i] = s < 0 ? s * 0x8000 : s * 0x7fff;
  }
  const header = new ArrayBuffer(44);
  const view = new DataView(header);
  const writeStr = (off, str) => {
    for (let i = 0; i < str.length; i++) view.setUint8(off + i, str.charCodeAt(i));
  };
  writeStr(0, 'RIFF');
  view.setUint32(4, 36 + pcm.length * 2, true);
  writeStr(8, 'WAVE');
  writeStr(12, 'fmt ');
  view.setUint32(16, 16, true); // fmt chunk size
  view.setUint16(20, 1, true); // PCM
  view.setUint16(22, 1, true); // mono
  view.setUint32(24, sampleRate, true);
  view.setUint32(28, sampleRate * 2, true); // byte rate
  view.setUint16(32, 2, true); // block align
  view.setUint16(34, 16, true); // bits per sample
  writeStr(36, 'data');
  view.setUint32(40, pcm.length * 2, true);
  return new Blob([header, pcm.buffer], { type: 'audio/wav' });
}

/**
 * Capture raw PCM from the mic and expose a MediaRecorder-like recorder whose
 * stop() assembles a WAV blob. The STT backend's soundfile decoder cannot open
 * MediaRecorder containers (webm/opus), so the mic button posts WAV instead.
 */
function createWavMicRecorder(stream, AudioCtx) {
  const ctx = new AudioCtx();
  const source = ctx.createMediaStreamSource(stream);
  const processor = ctx.createScriptProcessor(4096, 1, 1);
  // Force mono downmix so getChannelData(0) is the whole signal.
  processor.channelCount = 1;
  processor.channelCountMode = 'explicit';
  const sink = ctx.createGain();
  sink.gain.value = 0; // keep the graph pulling audio without echoing to speakers
  const chunks = [];
  let stopped = false;
  processor.onaudioprocess = (event) => {
    if (stopped) return;
    chunks.push(new Float32Array(event.inputBuffer.getChannelData(0)));
  };
  source.connect(processor);
  processor.connect(sink);
  sink.connect(ctx.destination);
  const recorder = {
    mimeType: 'audio/wav',
    blob: null,
    onstop: null,
    onerror: null,
    stop() {
      if (stopped) return;
      stopped = true;
      try {
        recorder.blob = encodeWavBlob(mergeFloat32Chunks(chunks), ctx.sampleRate);
      } catch (_) {
        recorder.blob = null; // onstop reports "No audio captured"
      } finally {
        try { source.disconnect(); } catch (_) { /* ignore */ }
        try { processor.disconnect(); } catch (_) { /* ignore */ }
        try { sink.disconnect(); } catch (_) { /* ignore */ }
        try { ctx.close(); } catch (_) { /* ignore */ }
        try { if (recorder.onstop) recorder.onstop(); } catch (_) { /* ignore */ }
      }
    },
  };
  return recorder;
}

function cleanupMicRecording() {
  micRecording = false;
  micRecorder = null;
  micChunks = [];
  if (micStream) {
    try { micStream.getTracks().forEach((t) => t.stop()); } catch (_) { /* ignore */ }
    micStream = null;
  }
  updateMicButtonUi();
}

function bindMicButton() {
  const btn = document.getElementById('micBtn');
  if (!btn || btn.dataset.bound === '1') return;
  btn.dataset.bound = '1';
  btn.addEventListener('click', (event) => {
    event.preventDefault();
    toggleMicRecording();
  });
  updateMicButtonUi();
}

/** Probe STT after the session is ready (same pattern as refreshTtsServerProbe). */
function refreshSttProbe() {
  bindMicButton();
  bindSttReprobeListeners();
  probeSttServer(true).catch(() => {});
}

// --- Voice dictionary: learn corrections from user edits of STT text -------

/** Pending dictation the user may now be correcting: {before, sttText, at}. */
let sttPendingEdit = null;
let sttEditTimer = null;
const STT_EDIT_DEBOUNCE_MS = 1500;
const STT_EDIT_WINDOW_MS = 3 * 60 * 1000;

/** After dictation inserts text, watch for edits; a quiet pause ends a
 * correction round. Cleared on send (input emptied) or after the window. */
function armSttEditWatcher(beforeValue, sttText) {
  sttPendingEdit = { before: String(beforeValue || ''), sttText: String(sttText || ''), at: Date.now() };
  const input = document.getElementById('messageInput');
  if (!input) return;
  if (input.dataset.sttEditBound !== '1') {
    input.dataset.sttEditBound = '1';
    input.addEventListener('input', onSttEditInput);
  }
  scheduleSttCorrectionCheck();
}

function onSttEditInput() {
  if (!sttPendingEdit) return;
  const input = document.getElementById('messageInput');
  if (input && input.value.trim() === '') {
    clearSttEditWatcher(); // message sent or cleared — nothing to learn
    hideSttLearnBar();
    return;
  }
  scheduleSttCorrectionCheck();
}

function scheduleSttCorrectionCheck() {
  if (typeof setTimeout !== 'function') return;
  if (sttEditTimer) clearTimeout(sttEditTimer);
  sttEditTimer = setTimeout(runSttCorrectionCheck, STT_EDIT_DEBOUNCE_MS);
}

function clearSttEditWatcher() {
  sttPendingEdit = null;
  if (sttEditTimer) { clearTimeout(sttEditTimer); sttEditTimer = null; }
}

function runSttCorrectionCheck() {
  sttEditTimer = null;
  if (!sttPendingEdit) return;
  if (Date.now() - sttPendingEdit.at > STT_EDIT_WINDOW_MS) {
    clearSttEditWatcher();
    return;
  }
  const input = document.getElementById('messageInput');
  if (!input) return;
  const diff = window.sttDiff || {};
  const pairs = (diff.extractCorrections || function () { return []; })(
    sttPendingEdit.before, input.value
  );
  const relevant = (diff.correctionsFromSttInsert || function () { return []; })(
    pairs, sttPendingEdit.sttText
  );
  if (!relevant.length) {
    scheduleSttCorrectionCheck(); // keep watching while the user keeps editing
    return;
  }
  showSttLearnBar(relevant);
  clearSttEditWatcher();
}

/** One-click confirm bar above the composer: learn these corrections? */
function showSttLearnBar(pairs) {
  const bar = document.getElementById('sttLearnBar');
  if (!bar) return;
  const list = bar.querySelector('.stt-learn-pairs');
  if (list) {
    list.textContent = '';
    for (const p of pairs.slice(0, 5)) {
      const item = document.createElement('div');
      item.className = 'stt-learn-pair';
      item.textContent = `“${p.said}” → “${p.meant}”`;
      list.appendChild(item);
    }
    if (pairs.length > 5) {
      const more = document.createElement('div');
      more.className = 'stt-learn-pair';
      more.textContent = `…and ${pairs.length - 5} more`;
      list.appendChild(more);
    }
  }
  bar.hidden = false;
  bar.dataset.pending = JSON.stringify(pairs);
  const addBtn = bar.querySelector('.stt-learn-add');
  if (addBtn) addBtn.focus();
}

function hideSttLearnBar() {
  const bar = document.getElementById('sttLearnBar');
  if (bar) bar.hidden = true;
}

async function acceptSttLearnBar() {
  const bar = document.getElementById('sttLearnBar');
  if (!bar || bar.hidden) return;
  let pairs = [];
  try { pairs = JSON.parse(bar.dataset.pending || '[]'); } catch (_) { pairs = []; }
  hideSttLearnBar();
  if (!pairs.length) return;
  try {
    await api('/api/stt/dictionary', {
      method: 'POST',
      body: JSON.stringify({ entries: pairs }),
    });
    setAuthStatus(`Voice dictionary updated (${pairs.length} entr${pairs.length === 1 ? 'y' : 'ies'}) — future dictation will use it.`, 'ok');
  } catch (err) {
    setAuthStatus(err.message || 'Could not save voice dictionary entry', 'warn');
  }
}

async function refreshSttDictModal() {
  const listEl = document.getElementById('sttDictList');
  const statusEl = document.getElementById('sttDictStatus');
  if (!listEl) return;
  listEl.textContent = '';
  if (statusEl) statusEl.hidden = true;
  let entries = [];
  try {
    const data = await api('/api/stt/dictionary');
    entries = Array.isArray(data.entries) ? data.entries : [];
  } catch (err) {
    if (statusEl) {
      statusEl.textContent = err.message || 'Could not load the voice dictionary';
      statusEl.hidden = false;
    }
    return;
  }
  if (!entries.length) {
    const empty = document.createElement('p');
    empty.className = 'form-modal-desc';
    empty.textContent = 'No entries yet. Dictate something, edit the text, and the corrections you accept are learned here.';
    listEl.appendChild(empty);
    return;
  }
  for (const entry of entries) {
    const row = document.createElement('div');
    row.className = 'stt-dict-row';
    const label = document.createElement('span');
    label.className = 'stt-dict-pair';
    label.textContent = `“${entry.said}” → “${entry.meant}”`;
    row.appendChild(label);
    const remove = document.createElement('button');
    remove.type = 'button';
    remove.className = 'btn-secondary stt-dict-remove';
    remove.textContent = 'Remove';
    remove.addEventListener('click', async () => {
      try {
        await api(`/api/stt/dictionary?said=${encodeURIComponent(entry.said)}`, { method: 'DELETE' });
        await refreshSttDictModal();
      } catch (err) {
        if (statusEl) {
          statusEl.textContent = err.message || 'Could not remove the entry';
          statusEl.hidden = false;
        }
      }
    });
    row.appendChild(remove);
    listEl.appendChild(row);
  }
}

function openSttDictModal() {
  const modal = document.getElementById('sttDictModal');
  if (!modal) return;
  modal.hidden = false;
  refreshSttDictModal().catch(() => {});
}

function bindSttDictionaryUi() {
  if (bindSttDictionaryUi.bound) return;
  bindSttDictionaryUi.bound = true;
  const bar = document.getElementById('sttLearnBar');
  if (bar) {
    const add = bar.querySelector('.stt-learn-add');
    if (add) add.addEventListener('click', (event) => { event.preventDefault(); acceptSttLearnBar(); });
    const dismiss = bar.querySelector('.stt-learn-dismiss');
    if (dismiss) dismiss.addEventListener('click', (event) => { event.preventDefault(); hideSttLearnBar(); });
    const manage = bar.querySelector('.stt-learn-manage');
    if (manage) manage.addEventListener('click', (event) => { event.preventDefault(); openSttDictModal(); });
  }
  const modal = document.getElementById('sttDictModal');
  if (modal) {
    const close = modal.querySelector('.modal-close');
    if (close) close.addEventListener('click', (event) => { event.preventDefault(); modal.hidden = true; });
    const done = modal.querySelector('.stt-dict-done');
    if (done) done.addEventListener('click', (event) => { event.preventDefault(); modal.hidden = true; });
  }
  const micBtn = document.getElementById('micBtn');
  if (micBtn) {
    // Right-click (or long-press context menu) on the mic opens the manager:
    // the only always-available entry point to view/edit learned entries.
    micBtn.addEventListener('contextmenu', (event) => {
      event.preventDefault();
      openSttDictModal();
    });
  }
}

let allowConcurrency = true;
let concurrencyEnvForcedOff = false;
let concurrencyBusy = false;

function updateConcurrencyToggleUi() {
  const btn = document.getElementById('concurrencyToggle');
  if (!btn || !btn.classList) return;
  btn.classList.toggle('active', allowConcurrency);
  const label = btn.querySelector('.nav-drawer-link-label');
  if (label) label.textContent = allowConcurrency ? 'Allow concurrency ✓' : 'Allow concurrency';
  if (typeof btn.setAttribute === 'function') {
    btn.setAttribute('aria-pressed', allowConcurrency ? 'true' : 'false');
    btn.setAttribute('aria-checked', allowConcurrency ? 'true' : 'false');
  }
  if (concurrencyEnvForcedOff) {
    btn.title = 'Concurrency forced off (BIZAGENT_ALLOW_CONCURRENCY=0)';
    btn.classList.add('concurrency-forced-off');
  } else {
    btn.classList.remove('concurrency-forced-off');
    btn.title = allowConcurrency
      ? 'Allow concurrency ON (multiple agents may run at once)'
      : 'Allow concurrency OFF (only one agent at a time)';
  }
}

async function refreshConcurrencyToggle() {
  const btn = document.getElementById('concurrencyToggle');
  if (!btn) return;
  try {
    const data = await api('/api/settings/dispatch');
    allowConcurrency = data.allow_concurrency !== false;
    concurrencyEnvForcedOff = !!data.env_forced_off;
    updateConcurrencyToggleUi();
  } catch (_) {
    updateConcurrencyToggleUi();
  }
}

async function setAllowConcurrency(on) {
  if (concurrencyBusy) return;
  concurrencyBusy = true;
  const next = !!on;
  try {
    const data = await api('/api/settings/dispatch', {
      method: 'POST',
      body: JSON.stringify({ allow_concurrency: next }),
    });
    allowConcurrency = data.allow_concurrency !== false;
    concurrencyEnvForcedOff = !!data.env_forced_off;
    updateConcurrencyToggleUi();
  } catch (_) {
    updateConcurrencyToggleUi();
  } finally {
    concurrencyBusy = false;
  }
}

function bindConcurrencyToggle() {
  updateConcurrencyToggleUi();
  const btn = document.getElementById('concurrencyToggle');
  if (!btn || btn.dataset.bound === '1') return;
  btn.dataset.bound = '1';
  btn.addEventListener('click', (event) => {
    if (event && typeof event.preventDefault === 'function') event.preventDefault();
    setAllowConcurrency(!allowConcurrency);
  });
}

function bindTtsToggle() {
  ttsEnabled = loadTtsEnabled();
  updateTtsToggleUi();
  const btn = document.getElementById('ttsToggle');
  if (!btn || btn.dataset.bound === '1') return;
  btn.dataset.bound = '1';
  btn.addEventListener('click', (event) => {
    if (event && typeof event.preventDefault === 'function') event.preventDefault();
    // Toggle OFF: stop. Toggle ON: enable + speak confirmation in this gesture.
    setTtsEnabled(!ttsEnabled, { prime: true });
  });
  // Do NOT probe here — page script runs before login cookie is proven.
  // boot()/login success calls refreshTtsServerProbe().
  try {
    const synth = getSpeechSynthesis();
    if (synth) {
      getTtsVoices();
      synth.onvoiceschanged = () => {
        try {
          const voices = getTtsVoices();
          // Only surface browser-voice warnings when server TTS is known down.
          if (ttsServerAvailable) {
            if (ttsUnavailableReason) setTtsUnavailable('');
            return;
          }
          if (voices.length && ttsUnavailableReason) setTtsUnavailable('');
          else if (!voices.length && ttsEnabled && ttsServerAvailable === false) {
            setTtsUnavailable('No TTS (oddbeaker-tts down; empty browser voice list)');
          }
        } catch (_) { /* ignore */ }
      };
    }
  } catch (_) { /* ignore */ }
}

function renderMessages(messages) {
  const root = document.getElementById('messages');
  root.innerHTML = '';
  tldrContentByKey.clear();
  const list = Array.isArray(messages) ? messages : [];
  lastRenderedMessages = list;
  const bannerKeys = bannerDisplayedErrorKeys(lastHealthData);
  lastChatDedupeKeys = bannerKeys;
  list.forEach((msg) => {
    // Already shown as a card in the health banner — skip the duplicate bubble.
    if (chatBubbleIsCoveredByBanner(msg, bannerKeys)) return;
    const el = document.createElement('div');
    el.className = messageClassName(msg);
    const key = tldrMessageKey(msg);
    if (key) tldrContentByKey.set(key, String(msg.content || ''));
    const author = messageAuthorLabel(msg);
    const timeLabel = messageTimeLabel(msg);
    if (author || timeLabel) {
      const label = document.createElement('div');
      label.className = 'message-author';
      if (author) {
        const nameEl = document.createElement('span');
        nameEl.className = 'message-author-name';
        nameEl.textContent = author;
        label.appendChild(nameEl);
      }
      if (timeLabel) {
        const timeEl = document.createElement('span');
        timeEl.className = 'message-time';
        timeEl.textContent = timeLabel;
        timeEl.title = msg.created_at || '';
        label.appendChild(timeEl);
      }
      el.appendChild(label);
    }
    const body = document.createElement('div');
    body.className = 'message-body';
    // Live thinking: a launch-ack becomes a streaming "thinking" block instead
    // of the static "Working. Stand by..." text. Replaced by the real reply
    // when the conversation updates (the launch-ack is stripped on reply).
    if (msg.role === 'status' && msg.kind === 'launch-ack') {
      body.innerHTML = '';
      const label = document.createElement('div');
      label.className = 'thinking-label';
      label.textContent = 'Thinking…';
      const log = document.createElement('pre');
      log.className = 'thinking-log';
      log.setAttribute('data-thinking-log', '1');
      log.setAttribute('data-thinking-ack', String(msg.created_at || ''));
      body.appendChild(label);
      body.appendChild(log);
      // New turn → follow again from the start (mirrors scrollLogsToBottom);
      // the fresh log element carries no paused state, and the render's own
      // snap-to-bottom below clears any root pause via the scroll watcher.
      bindThinkingScrollWatchers();
    } else if (msg.role === 'status' && msg.kind === 'form-request') {
      body.innerHTML = '';
      body.appendChild(buildFormRequestCard(msg, submittedFormIds(messages).has(msg.form_id)));
    } else if (msg.role === 'status' && msg.kind === 'form-submitted') {
      body.innerHTML = renderMarkdown('✅ Form submitted — values were delivered to the requesting agent without entering the chat.');
    } else {
      // Agent-authored UTC/Zulu/GMT timestamps read as local time (hub
      // dispatch 2026-12-31); user text is shown exactly as written.
      const shown = msg.role === 'user' ? msg.content : convertUtcTimesToLocal(msg.content);
      body.innerHTML = renderMarkdown(shown, key);
    }
    el.appendChild(body);
    if (Array.isArray(msg.attachments) && msg.attachments.length) {
      const row = document.createElement('div');
      row.className = 'message-attachments';
      msg.attachments.forEach((a) => {
        const chip = document.createElement('span');
        chip.className = 'message-attach-chip';
        const name = a.name || (a.path && a.path.split('/').pop()) || 'file';
        const to = a.to ? ` → ${a.to}` : '';
        chip.textContent = `${name}${to}`;
        chip.title = a.path || name;
        row.appendChild(chip);
      });
      el.appendChild(row);
    }
    root.appendChild(el);
  });
  root.scrollTop = root.scrollHeight;
  syncThinking();
  maybeSpeakNewHubReplies(messages);
}

// --- Live thinking log (streams in-flight turn output) ---
// Auto-follow state, mirroring the logs page pattern (logs.js): only auto-scroll
// while the reader is at/near the bottom; pause the moment they scroll up, and
// resume when they return to the bottom. Follow state and the smooth-scroll
// guard live on the element itself (`data-follow-paused` / `__thinkingAutoScroll`)
// because the log and the messages pane scroll independently and logs are
// recreated on every message render.
function isNearBottom(el) {
  if (!el) return true;
  return el.scrollHeight - el.scrollTop - el.clientHeight < 48;
}

function followPaused(el) {
  return !!el && el.dataset.followPaused === '1';
}

function setFollowPaused(el, paused) {
  if (el) el.dataset.followPaused = paused ? '1' : '';
}

function smoothScrollToBottom(el) {
  if (!el) return;
  // Smooth scrolling fires intermediate scroll events; mark the element so the
  // scroll watcher ignores our own glide instead of pausing follow on it.
  el.__thinkingAutoScroll = true;
  el.scrollTo({ top: el.scrollHeight, behavior: 'smooth' });
  clearTimeout(el.__thinkingAutoScrollTimer);
  el.__thinkingAutoScrollTimer = setTimeout(() => { el.__thinkingAutoScroll = false; }, 600);
}

function bindThinkingScrollWatchers() {
  if (bindThinkingScrollWatchers.bound) return;
  bindThinkingScrollWatchers.bound = true;
  // 'scroll' does not bubble — capture phase sees scrolls on any descendant,
  // including thinking logs created later in the DOM.
  document.addEventListener('scroll', (ev) => {
    const t = ev.target;
    if (!(t instanceof Element)) return;
    const isLog = t.hasAttribute('data-thinking-log');
    const isRoot = t.id === 'messages';
    if (!isLog && !isRoot) return;
    if (t.__thinkingAutoScroll) {
      // Our own glide — only clear the guard once it lands at the bottom.
      if (isNearBottom(t)) t.__thinkingAutoScroll = false;
      return;
    }
    setFollowPaused(t, !isNearBottom(t));
  }, true);
}

function closeThinkingStream() {
  try { if (thinkingSource) thinkingSource.close(); } catch (_) {}
  thinkingSource = null;
  thinkingConv = null;
  thinkingAck = null;
  hideThinkingStall();
}

function thinkingLogEl() {
  return document.querySelector('[data-thinking-log="1"]');
}

function thinkingActive() {
  return !!thinkingSource && !!thinkingConv;
}

function showThinkingStall(secs) {
  let line = document.querySelector('[data-thinking-stall="1"]');
  if (!line) {
    const log = thinkingLogEl();
    if (!log || !log.parentNode) return;
    line = document.createElement('div');
    line.className = 'thinking-stall';
    line.setAttribute('data-thinking-stall', '1');
    log.parentNode.appendChild(line);
  }
  line.textContent = `[running — no output for ${secs}s]`;
}

function hideThinkingStall() {
  const line = document.querySelector('[data-thinking-stall="1"]');
  if (line) line.remove();
}

function openThinkingStream(convId) {
  if (!convId) return;
  const log = thinkingLogEl();
  if (!log) { closeThinkingStream(); return; }
  // Reopen whenever the conversation OR the launch-ack (turn) changes, so the
  // stream always starts at the new turn's log offset — never old thinking.
  const ack = log.getAttribute('data-thinking-ack') || '';
  // A done for this exact ack already arrived — do not busy-reopen while the
  // (still visible) launch-ack waits for its reply.
  if (ack && thinkingDone && thinkingDone.conv === convId && thinkingDone.ack === ack
      && Date.now() - thinkingDone.at < 30000) {
    closeThinkingStream();
    return;
  }
  if (!ack) thinkingDone = null;
  if (thinkingConv === convId && thinkingAck === ack) return;
  closeThinkingStream();
  thinkingConv = convId;
  thinkingAck = ack;
  hideThinkingStall();
  thinkingSource = new EventSource(`/api/thinking/stream?conv=${encodeURIComponent(convId)}`);
  thinkingSource.onmessage = (ev) => {
    let msg;
    try { msg = JSON.parse(ev.data); } catch (_) { return; }
    if (msg && msg.done) {
      thinkingDone = { conv: convId, ack, at: Date.now() };
      closeThinkingStream();
      // Turn ended server-side — soft-refresh messages so a stripped launch-ack /
      // real reply replaces Thinking… if the push was missed.
      // MUST NOT call loadConversation(): that resets ttsPrimed + stopTtsSpeech(),
      // which cancels Kokoro/browser speech for the hub reply and marks it as the
      // baseline (toggle speaks, subsequent hub replies stay silent).
      if (currentConversation === convId) {
        softReloadConversation(convId).catch(() => {});
      }
      return;
    }
    if (msg && msg.stall) {
      // Process alive but log silent — explicit line instead of blank pane.
      showThinkingStall(Number(msg.silent_for) || 0);
      return;
    }
    if (msg && msg.text) {
      hideThinkingStall();
      const el = thinkingLogEl();
      if (!el) { closeThinkingStream(); return; }
      el.textContent += msg.text;
      // Auto-scroll the thinking log itself (it has its own overflow area).
      // Follow the logs-page pattern: glide (not snap) only while the reader
      // hasn't scrolled away; never fight them for scroll position after they
      // scroll up — resume when they return to the bottom.
      if (!followPaused(el)) smoothScrollToBottom(el);
      const root = document.getElementById('messages');
      if (root && !followPaused(root)) smoothScrollToBottom(root);
    }
  };
  thinkingSource.onerror = () => { /* SSE will retry; close on done */ };
}

/** Open the thinking stream when a launch-ack is visible; close it otherwise. */
function syncThinking() {
  const hasAck = !!document.querySelector('[data-thinking-log="1"]');
  if (hasAck && currentConversation) {
    openThinkingStream(currentConversation);
  } else if (!hasAck) {
    closeThinkingStream();
  }
}

/** Hard-stop the in-flight turn (operator pressed Escape). */
async function stopThinking() {
  const convId = thinkingConv || currentConversation;
  closeThinkingStream();
  try {
    await api('/api/thinking/stop', {
      method: 'POST',
      body: JSON.stringify({ conversationId: convId || '' }),
    });
  } catch (_err) { /* best-effort */ }
  // Soft reload: keep TTS priming/in-flight speech rules intact.
  if (currentConversation) await softReloadConversation(currentConversation);
  try { await refreshStatus(); } catch (_err) { /* ignore */ }
}

async function stopAgent(slug) {
  try {
    // Hub light: same stop path as Escape so warm-daemon cancel is used.
    if (slug === 'hub') {
      await stopThinking();
      return;
    }
    await api(`/api/agent/${encodeURIComponent(slug)}/stop`, {
      method: 'POST',
      body: JSON.stringify({}),
    });
    // Soft reload so the status line appears without waiting for the next poll.
    if (currentConversation) {
      try { await softReloadConversation(currentConversation); } catch (_err) { /* ignore */ }
    }
    try { await refreshStatus(); } catch (_err) { /* ignore */ }
  } catch (err) {
    console.error('Failed to stop agent', err);
  }
}

async function loadProfile() {
  const profile = await api('/api/profile');
  displayName = (profile && profile.display_name) || '';
  return profile;
}

function showNamePanel(required) {
  const panel = document.getElementById('namePanel');
  panel.hidden = false;
  panel.dataset.required = required ? '1' : '0';
  const input = document.getElementById('displayNameInput');
  input.value = displayName || '';
  setNameStatus(required ? 'Required before chatting' : '', required ? 'warn' : 'neutral');
  input.focus();
}

function hideNamePanel() {
  document.getElementById('namePanel').hidden = true;
  setNameStatus('');
}

async function ensureDisplayName() {
  await loadProfile();
  if (displayName) {
    hideNamePanel();
    return true;
  }
  showNamePanel(true);
  return false;
}

async function saveDisplayName() {
  const input = document.getElementById('displayNameInput');
  const name = (input.value || '').trim();
  if (!name) {
    setNameStatus('Name is required', 'warn');
    return false;
  }
  setNameStatus('Saving...', 'pending');
  try {
    const profile = await api('/api/profile', {
      method: 'PUT',
      body: JSON.stringify({ display_name: name }),
    });
    displayName = profile.display_name || name;
    hideNamePanel();
    setAuthStatus(`Signed in as ${displayName}`, 'ok');
    if (currentConversation) await loadConversation(currentConversation);
    return true;
  } catch (err) {
    setNameStatus(err.message || 'Could not save name', 'warn');
    return false;
  }
}

// --- Chat-product binding (2026-11-08) -------------------------------------
// A chat is bound to up to 3 registry products, or explicitly to none. An
// unassigned chat is a chat-only scratch channel: the hub answers directly and
// no product agent work is attributed to it. The UI shows the state explicitly
// instead of guessing a product from the chat name ("None?").
const MAX_BOUND_PRODUCTS = 3;

function productDisplayName(slug) {
  const agent = (lastAgentsList || []).find((a) => a && a.slug === slug);
  return (agent && (agent.name || agent.agentName)) || slug;
}

/** Explicit product-state label for a chat — never an inferred guess. */
function conversationProductLabel(conv) {
  if (!conv) return 'no product';
  const products = Array.isArray(conv.products) ? conv.products : [];
  if (!products.length) return conv.unassigned === true ? 'no product' : 'unbound';
  const names = products.map(productDisplayName);
  return names.join(', ') + (conv.products_inferred ? ' (inferred)' : '');
}

function conversationOptionLabel(conv) {
  // Product names stay out of the dropdown (operator request 2026-11-09);
  // they render on the smaller line below the select instead.
  return conv && conv.name ? conv.name : '';
}

/** Products currently bound to the open conversation (slugs). */
let currentConversationProducts = [];

function renderChatProducts(conv) {
  // Product name(s) render on their own line directly below the conversation
  // dropdown, in a smaller font — not inside the dropdown options.
  const line = document.getElementById('conversationProductsLine');
  currentConversationProducts = conv && Array.isArray(conv.products) ? conv.products.slice() : [];
  if (!line) return;
  const products = currentConversationProducts;
  line.textContent = conversationProductLabel(conv);
  line.className = `conversation-products-line${products.length ? '' : ' is-none'}`;
}

async function setChatProducts(products) {
  if (!currentConversation) return null;
  const conv = await api(`/api/conversations/${encodeURIComponent(currentConversation)}`, {
    method: 'PATCH',
    body: JSON.stringify({ products }),
  });
  const select = document.getElementById('conversationSelect');
  const option = select && select.querySelector ? select.querySelector(`option[value="${conv.id}"]`) : null;
  if (option) option.textContent = conversationOptionLabel(conv);
  renderChatProducts(conv);
  return conv;
}

// Last selected conversation persists across reloads (operator request 2026-11-09).
const LAST_CONVERSATION_KEY = 'BIZAGENT_LAST_CONVERSATION';
function readLastConversationId() {
  try { return localStorage.getItem(LAST_CONVERSATION_KEY) || ''; } catch (_) { return ''; }
}
function saveLastConversation(id) {
  try { if (id) localStorage.setItem(LAST_CONVERSATION_KEY, String(id)); } catch (_) {}
}

async function loadConversations() {
  let convs = await api('/api/conversations');
  if (convs.length === 0) {
    const created = await api('/api/conversations', { method: 'POST', body: JSON.stringify({ name: 'Main' }) });
    convs = [{ id: created.id, name: created.name }];
  }
  // Alphabetical by display name (operator request 2026-11-09); the server
  // sends most-recently-updated first.
  convs = convs.slice().sort((a, b) => conversationOptionLabel(a).localeCompare(conversationOptionLabel(b)));
  const select = document.getElementById('conversationSelect');
  select.innerHTML = '';
  convs.forEach((conv) => {
    const option = document.createElement('option');
    option.value = conv.id;
    option.textContent = conversationOptionLabel(conv);
    select.appendChild(option);
  });
  // Prefer installer Welcome / first-run chat so the first bubble is visible (and TTS can speak it).
  if (!currentConversation) {
    const welcome = convs.find((c) => {
      const n = String(c.name || '').toLowerCase();
      return n === 'welcome' || n.includes('first-run') || n.includes('first run');
    });
    // Restore the last selected conversation across reloads (operator request
    // 2026-11-09); with no saved selection keep the previous default: the
    // Welcome/first-run chat, else the most recently updated conversation
    // (independent of the alphabetical sort above).
    const savedId = readLastConversationId();
    const saved = savedId && convs.find((c) => c.id === savedId);
    const mostRecent = convs.slice().sort((a, b) => String(b.updated_at || '').localeCompare(String(a.updated_at || '')))[0];
    currentConversation = (saved && saved.id) || (welcome && welcome.id) || (mostRecent && mostRecent.id) || convs[0].id;
  }
  select.value = currentConversation;
  await loadConversation(currentConversation);
}

/**
 * Soft refresh of the open conversation (thinking done, stop, missed push).
 * Applies new messages via applyConversation — does NOT reset TTS priming or
 * cancel in-flight speech. New hub replies still speak via maybeSpeakNewHubReplies.
 */
async function softReloadConversation(id) {
  if (!id || id !== currentConversation) return;
  try {
    const conv = await api(`/api/conversations/${encodeURIComponent(id)}`);
    applyConversation(id, conv);
  } catch (err) {
    logTtsDebug('softReloadConversation failed', String(err && err.message || err));
  }
}

async function loadConversation(id) {
  const switching = id !== currentConversation;
  currentConversation = id;
  saveLastConversation(id);
  // Prefer WS subscribe for conversation feed; falls back to SSE inside subscribeConversation.
  subscribeConversation(id);
  const conv = await api(`/api/conversations/${encodeURIComponent(id)}`);
  const messages = conv.messages || [];
  lastConversationStamp = conversationPollStamp(conv);
  renderChatProducts(conv);
  // Only reset TTS baseline when opening/switching conversations (not soft reloads).
  // Hard load always re-baselines so history is not read aloud.
  ttsPrimed = false;
  lastSpokenHubKey = '';
  stopTtsSpeech();
  if (switching) {
    logTtsDebug('loadConversation switch', id);
    animateConversationSwitch();
  }
  renderMessages(messages);
  // Operator is now viewing this conversation — drop its waiting indicator.
  clearCrossChatAlertsFor(id);
}

// --- Conversation-switch transition (subtle, ~250ms) ---
// Dropdown switches render instantly; this makes the change perceptible
// without adding any delay. CSS disables it under prefers-reduced-motion.
function animateConversationSwitch() {
  const panel = document.getElementById('messages');
  if (!panel) return;
  panel.classList.remove('conv-switching');
  void panel.offsetWidth; // restart the animation on rapid switches
  panel.classList.add('conv-switching');
  panel.addEventListener('animationend', (ev) => {
    if (ev.target === panel && ev.animationName === 'convSwitchIn') {
      panel.classList.remove('conv-switching');
    }
  }, { once: true });
}

async function refreshStatus() {
  const state = await api('/api/state');
  applyState(state);
}

function applyState(state) {
  if (!titleSet && state && state.org) {
    document.title = `BizAgent — ${state.org}`;
    titleSet = true;
  }
  const json = state ? JSON.stringify(state.agents) : '';
  if (json === lastAgentsJson) return;
  lastAgentsJson = json;
  if (state) renderAgents(state.agents);
}

async function pollConversation() {
  if (!currentConversation) return;
  const conv = await api(`/api/conversations/${encodeURIComponent(currentConversation)}`);
  applyConversation(currentConversation, conv);
}

function applyConversation(id, conv) {
  if (!id || !conv || id !== currentConversation) return;
  const stamp = conversationPollStamp(conv);
  // Same length is not "unchanged": superseding launch-ack with a hub reply
  // keeps messages.length stable while content changes (stuck interim bug).
  if (stamp === lastConversationStamp) return;
  lastConversationStamp = stamp;
  renderMessages(conv.messages || []);
}

async function login() {
  // Operator rule (2026-11-23): trim both fields, lowercase the username
  // before submit so stray whitespace or caps never fail a login.
  const username = document.getElementById('username').value.trim().toLowerCase();
  const password = document.getElementById('password').value.trim();
  setAuthStatus('Checking credentials...', 'pending');
  try {
    await api('/api/login', { method: 'POST', body: JSON.stringify({ username, password }) });
    setAuthenticated(true, `Signed in as ${username}`);
    await boot();
  } catch (err) {
    if (!needsSetup) setAuthenticated(false, err.message || 'Login failed');
  }
}

async function setup() {
  // Same normalization as login(): trimmed fields, lowercased username —
  // the stored credential must match what login() will later submit.
  const username = document.getElementById('username').value.trim().toLowerCase();
  const password = document.getElementById('password').value.trim();
  if (!username || !password) {
    setAuthStatus('Username and password required', 'warn');
    return;
  }
  setAuthStatus('Creating login...', 'pending');
  try {
    await api('/api/setup', { method: 'POST', body: JSON.stringify({ username, password }) });
    // Auth exists now — always leave setup mode so a login failure is recoverable.
    setSetupMode(false);
    await api('/api/login', { method: 'POST', body: JSON.stringify({ username, password }) });
    setAuthenticated(true, `Signed in as ${username}`);
    await boot();
    // End-of-onboarding moment: offer the phone QR once (skippable).
    maybeShowConnectPhoneOnce();
  } catch (err) {
    const msg = err.message || 'Setup failed';
    // If credentials were already created (e.g. prior attempt), switch to login.
    if (/auth already initialized/i.test(msg)) {
      setSetupMode(false);
      setAuthStatus('Login already exists — sign in with your username and password', 'warn');
      return;
    }
    setAuthStatus(msg, 'warn');
  }
}

function syncProductsRail() {
  const drawer = document.querySelector('.rail-drawer');
  if (!drawer || typeof window === 'undefined' || typeof window.matchMedia !== 'function') return;
  const desktop = window.matchMedia('(min-width: 761px)');
  const apply = () => {
    if (desktop.matches) drawer.open = true;
  };
  apply();
  if (typeof desktop.addEventListener === 'function') desktop.addEventListener('change', apply);
  else if (typeof desktop.addListener === 'function') desktop.addListener(apply);
}

async function boot() {
  let sessionActive = false;
  try {
    setAuthStatus('Checking session...', 'pending');
    bindAgentConfigModal();
    syncProductsRail();
    await refreshStatus();
    sessionActive = true;
    const named = await ensureDisplayName();
    setAuthenticated(true, displayName ? `Signed in as ${displayName}` : 'Signed in');
    // Session cookie is valid — probe Kokoro now (not at bindTtsToggle pre-login).
    refreshTtsServerProbe();
    refreshSttProbe();
    if (!named) return;
    // Prefetch CLI/model catalog for the agent config dialog (non-blocking).
    loadCliModels().catch(() => {});
    // Primary: open WS first. Wait for ready (or short timeout) before subscribing.
    // This prevents the race that opens SSE fallbacks while WS is still connecting.
    openWebSocket();
    await waitForWsReadyOrTimeout(1200);
    await loadConversations();
    // Subscribe after WS has had a chance; subscribe* will close SSE if WS is live.
    subscribeAgents();
  } catch (_err) {
    if (!sessionActive && !needsSetup) {
      setAuthenticated(false, 'Login required');
    }
  }
}



// --- Library (named browser tab; full-page repo accordion) ---
const LIBRARY_WINDOW_NAME = 'bizagent-library';

function openLibraryTab() {
  const url = '/library.html';
  try {
    const w = window.open(url, LIBRARY_WINDOW_NAME);
    if (w) {
      try { w.focus(); } catch (_err) { /* ignore */ }
      return w;
    }
  } catch (_err) {
    /* popup blocked — fall through */
  }
  // Popup blocked: navigate this tab.
  if (typeof location !== 'undefined') location.assign(url);
  return null;
}

function bindLibraryPage() {
  const openBtn = document.getElementById('libraryBtn');
  if (openBtn && openBtn.dataset.bound !== '1') {
    openBtn.dataset.bound = '1';
    openBtn.addEventListener('click', (event) => {
      if (event && typeof event.preventDefault === 'function') event.preventDefault();
      openLibraryTab();
    });
  }
  // Deep-link: #/library still opens the named Library tab once.
  if (typeof window !== 'undefined' && !window.__bizagentLibraryHashBound) {
    window.__bizagentLibraryHashBound = true;
    const maybeOpenFromHash = () => {
      const h = String((__loc.hash || '').replace(/^#/, '')).replace(/^\/+/, '');
      if (h === 'library' || h.startsWith('library/')) {
        openLibraryTab();
        try {
          if (typeof history !== 'undefined') history.replaceState(null, '', '#/chat');
        } catch (_err) {
          /* ignore */
        }
      }
    };
    window.addEventListener('hashchange', maybeOpenFromHash);
    maybeOpenFromHash();
  }
}

// --- Thinking logs (named browser tab; live-tail dispatch-*.log) ---
const THINKING_LOGS_WINDOW_NAME = 'bizagent-thinking';

function openThinkingLogsTab() {
  const url = '/logs.html';
  try {
    const w = window.open(url, THINKING_LOGS_WINDOW_NAME);
    if (w) {
      try { w.focus(); } catch (_err) { /* ignore */ }
      return w;
    }
  } catch (_err) {
    /* popup blocked — fall through */
  }
  if (typeof location !== 'undefined') location.assign(url);
  return null;
}

function bindThinkingLogsPage() {
  const openBtn = document.getElementById('thinkingLogsBtn');
  if (openBtn && openBtn.dataset.bound !== '1') {
    openBtn.dataset.bound = '1';
    openBtn.addEventListener('click', (event) => {
      if (event && typeof event.preventDefault === 'function') event.preventDefault();
      openThinkingLogsTab();
    });
  }
}

// --- Composer attachments ---
function formatBytes(n) {
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
  return `${(n / (1024 * 1024)).toFixed(1)} MB`;
}

function updateAttachRecipientOptions() {
  const sel = document.getElementById('attachRecipient');
  if (!sel) return;
  const prev = sel.value || 'hub';
  const agents = (lastAgentsList || []).filter((a) => a && a.slug && a.slug !== 'hub');
  sel.innerHTML = '';
  const opts = [
    { value: 'hub', label: 'This chat (Hub)' },
    ...agents.map((a) => ({
      value: a.slug,
      label: a.agentName || a.agent_name || a.name || a.slug,
    })),
    { value: 'company', label: 'Company / KS' },
  ];
  for (const o of opts) {
    const opt = document.createElement('option');
    opt.value = o.value;
    opt.textContent = o.label;
    sel.appendChild(opt);
  }
  sel.value = opts.some((o) => o.value === prev) ? prev : 'hub';
}

function renderAttachChips() {
  const row = document.getElementById('attachChips');
  const sel = document.getElementById('attachRecipient');
  if (!row) return;
  row.innerHTML = '';
  if (!pendingAttachFiles.length) {
    row.hidden = true;
    if (sel) sel.hidden = true;
    return;
  }
  row.hidden = false;
  if (sel) sel.hidden = false;
  pendingAttachFiles.forEach((file, idx) => {
    const chip = document.createElement('span');
    chip.className = 'attach-chip';
    const name = document.createElement('span');
    name.className = 'attach-chip-name';
    name.textContent = `${file.name} (${formatBytes(file.size || 0)})`;
    name.title = file.name;
    if (file.type && String(file.type).startsWith('image/')) {
      // Pasted/attached image preview chip.
      const thumb = document.createElement('img');
      thumb.className = 'attach-chip-thumb';
      thumb.alt = '';
      try { thumb.src = URL.createObjectURL(file); } catch (_e) { /* preview optional */ }
      chip.appendChild(thumb);
    }
    const rm = document.createElement('button');
    rm.type = 'button';
    rm.className = 'attach-chip-remove';
    rm.setAttribute('aria-label', 'Remove');
    rm.textContent = '×';
    rm.addEventListener('click', () => {
      pendingAttachFiles.splice(idx, 1);
      renderAttachChips();
    });
    chip.appendChild(name);
    chip.appendChild(rm);
    row.appendChild(chip);
  });
}

async function uploadOneAttachment(file, to, conversationId) {
  const fd = new FormData();
  fd.append('file', file, file.name);
  fd.append('to', to || 'hub');
  if (conversationId) fd.append('conversation_id', conversationId);
  if (to === 'company') fd.append('subdir', 'uploads');
  const res = await fetch('/api/uploads', {
    method: 'POST',
    body: fd,
    credentials: 'same-origin',
  });
  const text = await res.text();
  let body = {};
  try { body = JSON.parse(text); } catch (_e) { body = { error: text }; }
  if (!res.ok) throw new Error(body.error || `Upload failed (${res.status})`);
  return {
    name: body.name || file.name,
    path: body.path,
    to: body.to || to,
    size: body.size || file.size,
  };
}

function bindComposerAttachments() {
  const input = document.getElementById('attachInput');
  if (!input || input.dataset.bound === '1') return;
  input.dataset.bound = '1';
  input.addEventListener('change', () => {
    const files = input.files ? Array.from(input.files) : [];
    for (const f of files) {
      if (pendingAttachFiles.length >= 8) break;
      pendingAttachFiles.push(f);
    }
    input.value = '';
    renderAttachChips();
  });
}

// --- Clipboard image paste (vision) ---
// Ctrl/Cmd+V of a screenshot (or any image on the clipboard) drops it into
// the composer attachment list; it then rides the normal upload pipeline
// (.bizagent/uploads/) and the runtime attaches it to the model as vision
// content. Plain-text paste is untouched.
function pastedImageName(type) {
  const ext = (String(type).split('/')[1] || 'png').replace(/[^a-z0-9]/gi, '').toLowerCase() || 'png';
  const d = new Date();
  const pad = (n) => String(n).padStart(2, '0');
  return `pasted-${d.getFullYear()}${pad(d.getMonth() + 1)}${pad(d.getDate())}-${pad(d.getHours())}${pad(d.getMinutes())}${pad(d.getSeconds())}.${ext}`;
}

function clipboardImageFiles(clipboardData) {
  const out = [];
  if (!clipboardData || !clipboardData.items) return out;
  const seen = new Set();
  for (const item of clipboardData.items) {
    if (!item || item.kind !== 'file') continue;
    const type = String(item.type || '');
    if (!type.startsWith('image/')) continue;
    const blob = item.getAsFile && item.getAsFile();
    if (!blob) continue;
    const sig = `${type}|${blob.size}`;
    if (seen.has(sig)) continue; // some browsers report the same image twice
    seen.add(sig);
    out.push({ blob, type, name: pastedImageName(type) });
  }
  return out;
}

function bindComposerPaste() {
  const input = document.getElementById('messageInput');
  if (!input || input.dataset.pasteBound === '1') return;
  input.dataset.pasteBound = '1';
  input.addEventListener('paste', (event) => {
    const images = clipboardImageFiles(event.clipboardData);
    if (images.length === 0) return; // no image on the clipboard — text paste
    event.preventDefault();
    for (const img of images) {
      if (pendingAttachFiles.length >= 8) break;
      pendingAttachFiles.push(new File([img.blob], img.name, { type: img.type }));
    }
    renderAttachChips();
  });
}

// --- Company files (Knowledge Stack inputs on remote hubs) ---
function setCompanyStatus(message, kind = 'neutral') {
  const status = document.getElementById('companyStatus');
  if (!status) return;
  if (!message) {
    status.hidden = true;
    status.textContent = '';
    return;
  }
  status.hidden = false;
  status.textContent = message;
  status.dataset.kind = kind;
}

function hideCompanyModal() {
  const modal = document.getElementById('companyModal');
  if (modal) modal.hidden = true;
  setCompanyStatus('');
  const input = document.getElementById('companyFileInput');
  if (input) input.value = '';
}

async function refreshCompanyFileList() {
  const list = document.getElementById('companyFileList');
  if (!list) return;
  list.innerHTML = '<li class="company-file-empty">Loading…</li>';
  try {
    const data = await api('/api/company/files');
    const files = Array.isArray(data.files) ? data.files : [];
    list.innerHTML = '';
    if (files.length === 0) {
      list.innerHTML = '<li class="company-file-empty">No files in company/ yet.</li>';
      return;
    }
    for (const f of files.slice(0, 100)) {
      const li = document.createElement('li');
      li.className = 'company-file-item';
      const when = f.mtime ? new Date(f.mtime).toLocaleString() : '';
      li.innerHTML = `<span class="company-file-path">${escapeHtml(f.path || f.name || '')}</span>`
        + `<span class="company-file-meta">${formatBytes(f.size || 0)} · ${escapeHtml(when)}</span>`;
      list.appendChild(li);
    }
  } catch (err) {
    list.innerHTML = '';
    setCompanyStatus(err.message || 'Failed to list files', 'warn');
  }
}

async function showCompanyModal() {
  const modal = document.getElementById('companyModal');
  if (!modal) return;
  modal.hidden = false;
  setCompanyStatus('');
  await refreshCompanyFileList();
}

async function uploadCompanyFile(file) {
  if (!file) return;
  const subdirEl = document.getElementById('companySubdir');
  const overwriteEl = document.getElementById('companyOverwrite');
  const subdir = subdirEl ? subdirEl.value : '';
  const overwrite = overwriteEl ? overwriteEl.checked : false;
  setCompanyStatus(`Uploading ${file.name}…`, 'pending');
  try {
    const fd = new FormData();
    fd.append('file', file, file.name);
    if (subdir) fd.append('subdir', subdir);
    if (overwrite) fd.append('overwrite', 'true');
    // Don't set Content-Type — browser sets multipart boundary.
    const res = await fetch('/api/company/files', {
      method: 'POST',
      body: fd,
      credentials: 'same-origin',
    });
    const text = await res.text();
    let body = {};
    try { body = JSON.parse(text); } catch (_e) { body = { error: text }; }
    if (!res.ok) throw new Error(body.error || `Upload failed (${res.status})`);
    setCompanyStatus(`Saved company/${body.path} (${formatBytes(body.size || file.size)})`, 'ok');
    await refreshCompanyFileList();
  } catch (err) {
    setCompanyStatus(err.message || 'Upload failed', 'warn');
  }
}

function bindCompanyModal() {
  const modal = document.getElementById('companyModal');
  if (!modal || modal.dataset.bound === '1') return;
  modal.dataset.bound = '1';
  const openBtn = document.getElementById('companyFilesBtn');
  if (openBtn) openBtn.addEventListener('click', (event) => {
    if (event && typeof event.preventDefault === 'function') event.preventDefault();
    showCompanyModal();
  });
  const close = () => hideCompanyModal();
  const closeBtn = document.getElementById('companyModalClose');
  const doneBtn = document.getElementById('companyModalDone');
  if (closeBtn) closeBtn.addEventListener('click', close);
  if (doneBtn) doneBtn.addEventListener('click', close);
  modal.addEventListener('click', (e) => {
    if (e.target === modal) close();
  });
  const refreshBtn = document.getElementById('companyRefresh');
  if (refreshBtn) refreshBtn.addEventListener('click', () => refreshCompanyFileList());
  const fileInput = document.getElementById('companyFileInput');
  if (fileInput) {
    fileInput.addEventListener('change', async () => {
      const file = fileInput.files && fileInput.files[0];
      if (file) await uploadCompanyFile(file);
      fileInput.value = '';
    });
  }
}

document.getElementById('login').addEventListener('click', () => {
  if (needsSetup) setup();
  else login();
});
document.getElementById('logout').addEventListener('click', async (event) => {
  if (event && typeof event.preventDefault === 'function') event.preventDefault();
  await api('/api/logout', { method: 'POST', body: '{}' }).catch(() => {});
  setAuthenticated(false, 'Signed out');
});
bindCompanyModal();
bindLibraryPage();
bindThinkingLogsPage();
bindNavDrawer();
bindTtsToggle();
bindConcurrencyToggle();
bindComposerAttachments();
bindComposerPaste();
bindSttDictionaryUi();
document.getElementById('newConversation').addEventListener('click', async () => {
  if (!displayName) {
    showNamePanel(true);
    return;
  }
  const name = window.prompt('Conversation name', 'New conversation');
  if (!name) return;
  // New chats start explicitly unassigned (chat-only); bind products with the
  // product picker below, or inherit them from the chat you are in via
  // "new conversation X" in the composer.
  const conv = await api('/api/conversations', {
    method: 'POST',
    body: JSON.stringify({ name, unassigned: true }),
  });
  currentConversation = conv.id;
  await loadConversations();
});

// Chat-product binding: a button opens the product picker dialog (same modal
// style as the other console dialogs). Checkboxes list products alphabetically;
// confirm applies the binding (none checked = explicitly "no product", cap 3).
function setChatProductsModalStatus(text) {
  const el = document.getElementById('chatProductsModalStatus');
  if (!el) return;
  el.textContent = text || '';
  el.hidden = !text;
}

function updateChatProductsModalCap() {
  const list = document.getElementById('chatProductsModalList');
  const note = document.getElementById('chatProductsModalNote');
  if (!list) return;
  const boxes = Array.from(list.querySelectorAll('input[type="checkbox"]'));
  const checked = boxes.filter((b) => b.checked);
  boxes.forEach((b) => { b.disabled = !b.checked && checked.length >= MAX_BOUND_PRODUCTS; });
  if (note) {
    note.textContent = checked.length >= MAX_BOUND_PRODUCTS
      ? `cap ${MAX_BOUND_PRODUCTS} products per chat — uncheck one to change`
      : 'check the products to bind to this chat; none checked = chat-only (no product)';
  }
}

function openChatProductsModal() {
  const modal = document.getElementById('chatProductsModal');
  const list = document.getElementById('chatProductsModalList');
  if (!modal || !list) return;
  const agents = (lastAgentsList || [])
    .filter((a) => a && a.slug && a.slug !== 'hub')
    .map((a) => ({ slug: a.slug, name: a.name || a.agentName || a.slug }))
    .sort((x, y) => x.name.localeCompare(y.name, undefined, { sensitivity: 'base' }));
  list.innerHTML = '';
  agents.forEach((agent) => {
    const row = document.createElement('label');
    row.className = 'chat-products-option';
    const box = document.createElement('input');
    box.type = 'checkbox';
    box.value = agent.slug;
    box.checked = currentConversationProducts.includes(agent.slug);
    box.addEventListener('change', updateChatProductsModalCap);
    const text = document.createElement('span');
    text.textContent = agent.name;
    row.appendChild(box);
    row.appendChild(text);
    list.appendChild(row);
  });
  if (!agents.length) {
    const empty = document.createElement('p');
    empty.className = 'chat-products-note';
    empty.textContent = 'No products registered yet.';
    list.appendChild(empty);
  }
  updateChatProductsModalCap();
  setChatProductsModalStatus('');
  modal.hidden = false;
  const first = list.querySelector('input[type="checkbox"]');
  if (first) first.focus();
}

function closeChatProductsModal() {
  const modal = document.getElementById('chatProductsModal');
  if (modal) modal.hidden = true;
}

async function saveChatProductsModal() {
  const list = document.getElementById('chatProductsModalList');
  if (!list) return;
  const picked = Array.from(list.querySelectorAll('input[type="checkbox"]'))
    .filter((b) => b.checked)
    .map((b) => b.value)
    .filter(Boolean);
  try {
    await setChatProducts(picked);
    closeChatProductsModal();
  } catch (err) {
    setChatProductsModalStatus(err.message || 'Could not save products');
  }
}

const chatProductsButton = document.getElementById('chatProductsButton');
if (chatProductsButton) chatProductsButton.addEventListener('click', openChatProductsModal);
const chatProductsModalSave = document.getElementById('chatProductsModalSave');
if (chatProductsModalSave) chatProductsModalSave.addEventListener('click', saveChatProductsModal);
const chatProductsModalCancel = document.getElementById('chatProductsModalCancel');
if (chatProductsModalCancel) chatProductsModalCancel.addEventListener('click', closeChatProductsModal);
const chatProductsModalClose = document.getElementById('chatProductsModalClose');
if (chatProductsModalClose) chatProductsModalClose.addEventListener('click', closeChatProductsModal);

// --- Connect phone (QR to open BizAgent on a phone) -------------------------
const CONNECT_PHONE_SEEN_KEY = 'BIZAGENT_CONNECT_PHONE_SEEN';

function setConnectPhoneStatus(text, kind = 'neutral') {
  const el = document.getElementById('connectPhoneStatus');
  if (!el) return;
  el.textContent = text || '';
  el.hidden = !text;
  if (text) el.dataset.kind = kind;
}

async function openConnectPhoneModal() {
  const modal = document.getElementById('connectPhoneModal');
  const canvas = document.getElementById('connectPhoneQr');
  const urlEl = document.getElementById('connectPhoneUrl');
  if (!modal || !canvas || !urlEl) return;
  modal.hidden = false;
  setConnectPhoneStatus('Loading connection info...', 'pending');
  urlEl.textContent = '';
  try {
    const info = await api('/api/connect-info');
    const url = info && info.url ? info.url : '';
    urlEl.textContent = url;
    // Show the QR whenever there is a phone-reachable URL — including WSL2
    // NAT mode, where info.url is the Windows host's LAN IP (correct once
    // the one-time portproxy from info.hint is applied). The hint renders as
    // a warning status below the code; the canvas is hidden only when there
    // is no URL to encode at all. (2026-11-17: the old hint branch hid the
    // QR under WSL, which read as "the QR code does not display".)
    const wrap = canvas.parentElement;
    if (wrap) wrap.hidden = !url;
    if (!info) {
      setConnectPhoneStatus('No connection info available', 'warn');
    } else if (url && typeof QrCode !== 'undefined' && QrCode.render) {
      QrCode.render(canvas, url, { scale: 6, quietZone: 4 });
      setConnectPhoneStatus(info.hint || '', info.hint ? 'warn' : 'neutral');
    } else if (url) {
      // QR renderer missing — the URL text below still works.
      setConnectPhoneStatus(
        (info.hint ? info.hint + '\n' : '') +
        'QR rendering unavailable — type the address below into your phone', 'warn');
    } else {
      setConnectPhoneStatus(info.hint || 'No connection info available', 'warn');
    }
  } catch (err) {
    setConnectPhoneStatus(err.message || 'Could not load connection info', 'warn');
  }
}

function closeConnectPhoneModal() {
  const modal = document.getElementById('connectPhoneModal');
  if (modal) modal.hidden = true;
}

// End-of-onboarding: show the QR once after the first-run login is created
// (skippable — closing counts as done; the drawer item is the re-entry point).
function maybeShowConnectPhoneOnce() {
  let seen = false;
  try {
    seen = localStorage.getItem(CONNECT_PHONE_SEEN_KEY) === '1';
    if (!seen) localStorage.setItem(CONNECT_PHONE_SEEN_KEY, '1');
  } catch (_err) {
    return; // no storage (private mode) — the drawer item still works
  }
  if (!seen) openConnectPhoneModal();
}

const connectPhoneBtn = document.getElementById('connectPhoneBtn');
if (connectPhoneBtn) {
  connectPhoneBtn.addEventListener('click', (event) => {
    if (event && typeof event.preventDefault === 'function') event.preventDefault();
    openConnectPhoneModal();
  });
}
const connectPhoneModalDone = document.getElementById('connectPhoneModalDone');
if (connectPhoneModalDone) connectPhoneModalDone.addEventListener('click', closeConnectPhoneModal);
const connectPhoneModalClose = document.getElementById('connectPhoneModalClose');
if (connectPhoneModalClose) connectPhoneModalClose.addEventListener('click', closeConnectPhoneModal);
document.addEventListener('keydown', (event) => {
  if (event.key !== 'Escape') return;
  const modal = document.getElementById('connectPhoneModal');
  if (modal && !modal.hidden) closeConnectPhoneModal();
});
document.getElementById('deleteConversation').addEventListener('click', async () => {
  if (!currentConversation) return;
  const select = document.getElementById('conversationSelect');
  const label = select.options[select.selectedIndex]
    ? select.options[select.selectedIndex].textContent
    : 'this conversation';
  if (!window.confirm(`Delete conversation “${label}”? This cannot be undone.`)) return;
  const deletedId = currentConversation;
  await api(`/api/conversations/${encodeURIComponent(deletedId)}`, { method: 'DELETE' });
  currentConversation = null;
  lastConversationStamp = '';
  await loadConversations();
});
document.getElementById('conversationSelect').addEventListener('change', (event) => loadConversation(event.target.value));
document.getElementById('editDisplayName').addEventListener('click', (event) => {
  if (event && typeof event.preventDefault === 'function') event.preventDefault();
  showNamePanel(false);
});
document.getElementById('saveDisplayName').addEventListener('click', async () => {
  const ok = await saveDisplayName();
  if (ok && !currentConversation) await loadConversations();
});
document.getElementById('displayNameInput').addEventListener('keydown', (event) => {
  if (event.key === 'Enter') {
    event.preventDefault();
    document.getElementById('saveDisplayName').click();
  }
});
document.getElementById('composer').addEventListener('submit', async (event) => {
  event.preventDefault();
  if (!displayName) {
    showNamePanel(true);
    return;
  }
  const input = document.getElementById('messageInput');
  const content = input.value.trim();
  const hasFiles = pendingAttachFiles.length > 0;
  if ((!content && !hasFiles) || !currentConversation) return;
  // Stop prior hub speech when the operator sends a new message.
  stopTtsSpeech();
  const text = content || (hasFiles ? '(attachments)' : '');
  input.value = '';
  // Sending clears the composer — nothing dictation-related left to learn.
  clearSttEditWatcher();
  hideSttLearnBar();
  let attachments = [];
  if (hasFiles) {
    const sel = document.getElementById('attachRecipient');
    const to = (sel && sel.value) || 'hub';
    const files = pendingAttachFiles.slice();
    pendingAttachFiles = [];
    renderAttachChips();
    try {
      for (const file of files) {
        const uploaded = await uploadOneAttachment(file, to, currentConversation);
        attachments.push(uploaded);
      }
    } catch (err) {
      setAuthStatus(err.message || 'Attachment upload failed', 'warn');
      // restore unsent files
      pendingAttachFiles = files;
      renderAttachChips();
      input.value = content;
      return;
    }
  }
  const conv = await api(`/api/conversations/${encodeURIComponent(currentConversation)}/messages`, {
    method: 'POST',
    body: JSON.stringify({ content: text, attachments }),
  });
  currentConversation = conv.id;
  await loadConversations();
});
document.getElementById('messageInput').addEventListener('keydown', (event) => {
  // Shift+Enter remains the native textarea newline; Enter sends the message.
  if (event.key === 'Enter' && !event.shiftKey) {
    event.preventDefault();
    document.getElementById('composer').requestSubmit();
  }
});

// --- Single-channel helpers ---
function closeAllSse() {
  try { if (stateSource) { stateSource.close(); } } catch (_) {}
  try { if (convSource) { convSource.close(); } } catch (_) {}
  stateSource = null;
  convSource = null;
}

function isWsLive() {
  return !!(ws && wsReady && (ws.readyState === 1));
}

// Wait up to ms for WS to become ready. Resolves true if ready, false on timeout.
function waitForWsReadyOrTimeout(ms) {
  return new Promise((resolve) => {
    if (isWsLive()) { resolve(true); return; }
    const t = setTimeout(() => {
      resolve(isWsLive());
    }, Math.max(200, Number(ms) || 1200));
    const check = () => {
      if (isWsLive()) { clearTimeout(t); resolve(true); }
    };
    // Poll readiness briefly; onopen will also set wsReady.
    const iv = setInterval(() => {
      if (isWsLive()) { clearInterval(iv); clearTimeout(t); resolve(true); }
    }, 50);
    // Safety: if WS never opens we resolve false after timeout above.
    setTimeout(() => { clearInterval(iv); }, Math.max(300, ms + 100));
  });
}

function subscribeOverWs() {
  if (!isWsLive()) return;
  try {
    if (subscribedAgents) {
      ws.send(JSON.stringify({ action: 'subscribe', feed: 'agents' }));
    }
    if (subscribedConv) {
      ws.send(JSON.stringify({ action: 'subscribe', feed: `conversation:${subscribedConv}` }));
    }
  } catch (_) {}
}

// --- WebSocket feeds (preferred subscribe model). Snapshots on subscribe + deltas.
function openWebSocket() {
  try { if (ws && (ws.readyState === 0 || ws.readyState === 1)) return; } catch (_) {}
  const proto = (location.protocol === 'https:') ? 'wss:' : 'ws:';
  const url = `${proto}//${location.host}/ws`;
  try { ws = new WebSocket(url); } catch (_) { ws = null; return; }
  ws.onopen = () => {
    wsReady = true;
    // WS is live: enforce single channel — close any SSE and stay on WS.
    closeAllSse();
    subscribeOverWs();
  };
  ws.onmessage = (ev) => {
    let msg; try { msg = JSON.parse(ev.data); } catch (_) { return; }
    const { feed, snapshot, id, conv } = msg || {};
    if (feed === 'agents' && snapshot) applyState(snapshot);
    else if (feed && feed.startsWith('conversation:') && id && conv) applyConversation(id, conv);
  };
  ws.onclose = () => {
    wsReady = false;
    // On reconnect attempt, fall back to SSE only if WS never recovers.
    setTimeout(() => {
      if (!wsReady) {
        // Only open SSE if still no WS; subscribe* paths will prefer WS.
        if (subscribedAgents && !stateSource) openStateStream();
        if (subscribedConv && !convSource) openConvStream(subscribedConv);
        openWebSocket();
      }
    }, 1500);
  };
  ws.onerror = () => {};
}

function subscribeAgents() {
  subscribedAgents = true;
  if (isWsLive()) {
    closeAllSse();
    try { ws.send(JSON.stringify({ action: 'subscribe', feed: 'agents' })); } catch (_) {}
  } else {
    // WS not ready yet — defer; boot waits briefly and will close SSE on WS ready.
    openStateStream();
  }
}

function subscribeConversation(id) {
  if (!id || subscribedConv === id) return;
  if (subscribedConv && isWsLive()) {
    try { ws.send(JSON.stringify({ action: 'unsubscribe', feed: `conversation:${subscribedConv}` })); } catch (_) {}
  }
  subscribedConv = id;
  if (isWsLive()) {
    closeAllSse();
    try { ws.send(JSON.stringify({ action: 'subscribe', feed: `conversation:${id}` })); } catch (_) {}
  } else {
    openConvStream(id);
  }
}

// --- SSE fallbacks (only if WS unavailable) ---
function openStateStream() {
  // Never open SSE if a live WS is present.
  if (isWsLive()) { closeAllSse(); return; }
  try { if (stateSource) stateSource.close(); } catch (_) {}
  stateSource = new EventSource('/api/state/stream');
  stateSource.onmessage = (ev) => { try { applyState(JSON.parse(ev.data)); } catch (_) {} };
  stateSource.onerror = () => {};
}

function openConvStream(id) {
  if (!id) return;
  if (isWsLive()) { closeAllSse(); return; }
  try { if (convSource) convSource.close(); } catch (_) {}
  convSource = new EventSource(`/api/conversations/${encodeURIComponent(id)}/stream`);
  convSource.onmessage = (ev) => { try { const p = JSON.parse(ev.data); if (p && p.id && p.conv) applyConversation(p.id, p.conv); } catch (_) {} };
  convSource.onerror = () => {};
}

// Last-resort REST poll: ONLY when no live push channel exists (WS or SSE).
// When FORCE_POLL (UI_POLL_ENABLED or ?poll=1), polling runs regardless (operator verification).
// Default: poll only as true last resort so a partial push path never bricks chat.
setInterval(() => {
  const noPush = !wsReady && !stateSource && !convSource;
  if (FORCE_POLL || noPush) refreshStatus().catch(() => {});
}, 2000);
setInterval(() => {
  const noPush = !wsReady && !convSource && currentConversation;
  if (FORCE_POLL || noPush) pollConversation().catch(() => {});
}, 2000);
// Escape = hard-stop the in-flight thinking (also: click running status light).
// Modal Escape handlers take precedence when a modal is open.
document.addEventListener('keydown', (e) => {
  if (e.key !== 'Escape') return;
  const modal = document.getElementById('configModal');
  const companyModal = document.getElementById('companyModal');
  const modalOpen = (modal && !modal.hidden) || (companyModal && !companyModal.hidden);
  if (modalOpen) return;
  if (thinkingActive()) {
    e.preventDefault();
    stopThinking();
  }
});

// --- Health banner (survival instinct): red = cannot run / disk critical;
// yellow = heading there or provider fallback active. Persisted by the server
// state itself — the banner stays until the check is green again. Since
// 2026-10-21 the banner also surfaces recent connection / rate-limit /
// provider errors (server-fed ring buffer) and browser-side hub disconnects. ---
function bannerEscape(s) {
  return String(s == null ? '' : s)
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
}

function bannerTimeAgo(ts) {
  // Accepts epoch millis (recent-error cards) and ISO strings (cross-chat
  // alerts store `new Date().toISOString()`). 2026-11-21 "NaNd ago" bug:
  // Number('2026-…T…') is NaN and NaN propagated straight into the label —
  // parse strings properly and fall back to '' (callers omit the segment)
  // instead of ever printing NaN.
  let ms = Number(ts);
  if (!Number.isFinite(ms) || ms <= 0) {
    const parsed = typeof ts === 'string' ? Date.parse(ts) : NaN;
    if (!Number.isFinite(parsed) || parsed <= 0) return '';
    ms = parsed;
  }
  if (ms < 1e11) ms *= 1000; // epoch seconds passed instead of millis
  const diff = Date.now() - ms;
  if (!Number.isFinite(diff) || diff < 0) return 'just now'; // clock skew guard
  const secs = Math.max(1, Math.floor(diff / 1000));
  if (secs < 60) return `${secs}s ago`;
  const mins = Math.floor(secs / 60);
  if (mins < 60) return `${mins}m ago`;
  const hours = Math.floor(mins / 60);
  if (hours < 24) return `${hours}h ago`;
  return `${Math.floor(hours / 24)}d ago`;
}

// Dismissal of recent-error cards in the health banner, persisted in
// localStorage so dismissed cards stay hidden across page reloads (operator
// request 2026-10-23). Entries still age out of the server ring buffer, and
// a new occurrence (new ts) shows a fresh card.
const DISMISSED_BANNER_ERRORS_KEY = 'bizagent.dismissedBannerErrors';
let dismissedBannerErrors = new Set();
try {
  const rawSaved = JSON.parse(localStorage.getItem(DISMISSED_BANNER_ERRORS_KEY) || '[]');
  if (Array.isArray(rawSaved)) dismissedBannerErrors = new Set(rawSaved);
} catch (_err) { /* fresh set */ }

function saveDismissedBannerErrors() {
  try {
    // Prune entries older than 24h so the stored list cannot grow unbounded.
    const dayAgoMs = Date.now() - 24 * 60 * 60 * 1000;
    const pruned = [...dismissedBannerErrors].filter((key) => {
      const ts = Number(String(key).split('|')[1] || 0);
      return !ts || ts >= dayAgoMs;
    });
    dismissedBannerErrors = new Set(pruned);
    localStorage.setItem(DISMISSED_BANNER_ERRORS_KEY, JSON.stringify(pruned));
  } catch (_err) { /* storage unavailable — session-only fallback */ }
}
let lastHealthData = null;

function bannerErrorKey(e) {
  return `${e.slug || ''}|${e.ts || ''}|${e.title || ''}`;
}

// Error cards actually rendered in the banner (newest first, capped).
const BANNER_ERROR_CARD_CAP = 5;

// Banner display state, shared by the banner render and the chat dedupe so both
// use exactly the same rules for "is this error currently shown in the banner".
function bannerDisplayState(h) {
  const level = (h && h.level) || 'unknown';
  const safeMode = !!(h && h.safe_mode);
  const fallback = !!(h && h.provider_fallback_active);
  const bad = ((h && h.checks) || []).filter((c) => c.level && c.level !== 'ok');
  const recentErrors = h && Array.isArray(h.recent_errors) ? h.recent_errors : [];
  const visibleErrors = recentErrors.filter((e) => !dismissedBannerErrors.has(bannerErrorKey(e)));
  const cooldown = h && Number(h.rate_limit_cooldown_secs) > 0
    ? Number(h.rate_limit_cooldown_secs)
    : 0;
  // Held provider queues (2026-11-14): each shows in the banner with a
  // one-click Resume; a hold also auto-resumes after its cooldown.
  const queueHolds = h && Array.isArray(h.provider_queue_holds) ? h.provider_queue_holds : [];
  // Provider backoffs (2026-11-28 freeze review): a provider climbing the
  // failure ladder gates dispatch silently — surface it so "queued, nobody
  // dispatched" is never invisible again.
  const queueBackoffs = h && Array.isArray(h.provider_queue_backoffs)
    ? h.provider_queue_backoffs.filter((b) => b && !b.held && Number(b.backoff_remaining_secs) > 0)
    : [];
  // Incident-driven resilience cards (2026-11-21): stale locks clearable from
  // the console, quarantined mail after an operator stop, repeat-loop holds.
  const staleLocks = h && Array.isArray(h.stale_locks) ? h.stale_locks : [];
  const quarantinedMail = h && Array.isArray(h.quarantined_mail) ? h.quarantined_mail : [];
  const repeatHolds = h && Array.isArray(h.repeat_loop_holds) ? h.repeat_loop_holds : [];
  const red = safeMode || level === 'critical' || level === 'emergency';
  const yellow = !red && (level === 'warn' || fallback || level === 'unknown' ||
    visibleErrors.length > 0 || cooldown > 0 || queueHolds.length > 0 || queueBackoffs.length > 0 ||
    staleLocks.length > 0 || quarantinedMail.length > 0 || repeatHolds.some((r) => r && r.held && !r.acknowledged));
  return { level, safeMode, fallback, bad, visibleErrors, cooldown, queueHolds, queueBackoffs, staleLocks, quarantinedMail, repeatHolds, red, yellow, shown: red || yellow };
}

let connectionLostShown = false;

// Unread-reply attention (2026-11-19): replies that landed in a conversation
// the operator is not viewing surface in the top health banner as a single
// "Agents need your attention" line with one hyperlink per agent (2026-12-24).
// The badge keeps error/pointer lines only.
function bannerAttentionItems() {
  return crossChatAlertsCache.filter(
    (a) => a && a.kind === 'reply' && a.conversationId && a.conversationId !== currentConversation,
  );
}

// One hyperlink per agent conversation (2026-12-24): multiple unread replies
// from the same chat collapse to a single link; chats without a stored name
// fall back to a generic label. Pure — unit-tested in test-cross-chat-alerts.sh.
function attentionAgentItems(attention) {
  const items = [];
  const seen = new Set();
  for (const a of attention || []) {
    if (!a || !a.conversationId || seen.has(a.conversationId)) continue;
    seen.add(a.conversationId);
    items.push({ id: a.conversationId, name: a.conversation_name || 'another conversation' });
  }
  return items;
}

/** Keys the banner is currently displaying (empty when the banner is hidden). */
function bannerDisplayedErrorKeys(h) {
  // Connection-lost banner replaces the error cards — nothing is being shown,
  // so the chat keeps its bubbles.
  if (connectionLostShown) return new Set();
  const state = bannerDisplayState(h);
  if (!state.shown) return new Set();
  return new Set(state.visibleErrors.slice(0, BANNER_ERROR_CARD_CAP).map(bannerErrorKey));
}

// Chat ↔ banner dedupe (hub dispatch 2026-11-08, operator request): an error the
// banner is currently showing must not also render as a chat bubble. Both sides
// use the same key — the server stamps error status messages with `error_key`
// (dispatcher.bannerErrorKey, same formula as bannerErrorKey above). The chat
// stays the fallback whenever the banner is not actually showing the item:
// banner hidden, card filtered/dismissed, no health payload yet, or a message
// with no key (operator-stop lines, hub hard-fails, history from before this
// change). TTS is unaffected — status messages are never spoken.
function chatBubbleIsCoveredByBanner(msg, keys) {
  if (!msg || msg.role !== 'status' || msg.kind !== 'error') return false;
  const key = String(msg.error_key || '');
  return !!key && keys.has(key);
}

let lastRenderedMessages = [];
let lastChatDedupeKeys = new Set();

// Re-render the chat when a message's coverage changes (error appears in the
// banner after the chat already rendered it, or the banner card is dismissed /
// ages out and the bubble must come back as the fallback).
function syncChatBannerDedupe() {
  const keys = bannerDisplayedErrorKeys(lastHealthData);
  const prev = lastChatDedupeKeys;
  const touched = (lastRenderedMessages || []).some(
    (m) => m && m.error_key && (keys.has(m.error_key) !== prev.has(m.error_key)),
  );
  lastChatDedupeKeys = keys;
  if (!touched) return;
  renderMessages(lastRenderedMessages);
}

function renderHealthBanner(h) {
  lastHealthData = h;
  const el = document.getElementById('healthBanner');
  if (!el) return;
  const state = bannerDisplayState(h);
  const level = state.level;
  const safeMode = state.safeMode;
  const fallback = state.fallback;
  const bad = state.bad;
  const visibleErrors = state.visibleErrors;
  const cooldown = state.cooldown;
  const queueHolds = state.queueHolds || [];
  const queueBackoffs = state.queueBackoffs || [];
  const staleLocks = state.staleLocks || [];
  const quarantinedMail = state.quarantinedMail || [];
  const repeatHolds = state.repeatHolds || [];
  const red = state.red;
  const yellow = state.yellow;
  const attention = bannerAttentionItems();
  // Single-line attention status (2026-12-24 operator request): pending agent
  // attention renders as ONE line — "Agents need your attention" followed by
  // one hyperlink per agent conversation. Clicking a link opens that
  // conversation (loadConversation clears its alerts), which removes that
  // agent from the line; the remaining agents stay listed until clicked.
  const attentionAgents = attentionAgentItems(attention);
  const attentionLinksHtml = attentionAgents
    .map((a) => `<button type="button" class="cross-chat-alert-link health-banner-attention-link" data-conv-id="${bannerEscape(a.id)}" title="Open the ${bannerEscape(a.name)} conversation">${bannerEscape(a.name)}</button>`)
    .join(', ');
  if (!safeMode) safeModeNoteShown = false; // hub left safe mode — allow the quiet note again
  connectionLostShown = false;
  if (!red && !yellow && !queueHolds.length && !queueBackoffs.length && !attention.length) {
    el.hidden = true;
    el.innerHTML = '';
    syncChatBannerDedupe();
    return;
  }
  // Two-line status area (2026-12-24 operator amendment): at most TWO lines —
  // line 1 (red) carries errors/warnings inline with their one-click actions,
  // line 2 (yellow) is the attention line. Clicking an attention link opens
  // that conversation (loadConversation clears its alerts), which removes that
  // agent from the line; the remaining agents stay listed until clicked.
  el.hidden = false;
  el.className = 'health-banner';
  const title = safeMode
    ? 'Hub is in safe mode (health emergency) — product agents paused; hub PTL still running; chat remains available'
    : red
      ? `Hub health: ${level} — agent runs may fail`
      : fallback
        ? 'Paid LLM provider refused; hub turns running on local Ollama (provider_fallback_active)'
        : queueHolds.length
          ? `Provider queue held (${queueHolds.length})`
          : queueBackoffs.length
            ? `Provider backing off (${queueBackoffs.length})`
            : visibleErrors.length
            ? `Recent agent errors (${visibleErrors.length})`
            : staleLocks.length
              ? `Stale agent locks (${staleLocks.length})`
              : quarantinedMail.length
                ? `Stopped agents — mail quarantined (${quarantinedMail.length})`
                : cooldown
              ? 'Dispatches paused — rate-limit cooldown'
              : `Hub health: ${level}`;
  const details = bannerEscape(bad.slice(0, 4).map((c) => `${c.name}: ${c.detail}`).join(' · '));
  const cooldownHtml = cooldown > 0
    ? `<span class="health-banner-detail">Dispatches paused for ${cooldown}s (rate-limit cooldown) — auto-resumes.</span>`
    : '';
  const capProvider = (p) => (p ? p.charAt(0).toUpperCase() + p.slice(1) : 'Fleet');
  const holdsHtml = queueHolds.map((q) => {
    const skipped = Number(q.skipped || 0);
    const wait = Number(q.cooldown_remaining_secs || 0);
    return (
      `<span class="health-banner-item">` +
      `<strong>${bannerEscape(capProvider(q.provider))} queue held</strong> ` +
      `<span class="health-banner-detail">${skipped} launch${skipped === 1 ? '' : 'es'} skipped` +
      (wait > 0 ? ` · auto-resumes in ${wait}s` : '') +
      `</span>` +
      `<button type="button" class="health-banner-queue-resume" data-provider="${bannerEscape(q.provider)}" title="Clear the hold and re-dispatch this provider's pending mail">Resume</button>` +
      `</span>`
    );
  }).join('');
  // Provider backoff cards (2026-11-28 freeze review): informational — the
  // backoff auto-expires, so no Resume button (unlike held queues).
  const backoffsHtml = queueBackoffs.slice(0, BANNER_ERROR_CARD_CAP).map((b) => {
    const secs = Number(b.backoff_remaining_secs || 0);
    return (
      `<span class="health-banner-item">` +
      `<strong>${bannerEscape(capProvider(b.provider))} backing off</strong> ` +
      `<span class="health-banner-detail">${b.consecutive || 0} consecutive failure${(b.consecutive || 0) === 1 ? '' : 's'} · dispatches gated ~${secs}s remaining</span>` +
      `</span>`
    );
  }).join('');
  // Attention line (2026-12-24): the yellow line — label + one hyperlink per
  // agent — replacing the old per-reply attention cards.
  const attentionLineHtml = attentionAgents.length
    ? (
      `<div class="health-banner-line health-banner-yellow">` +
      `<strong>Agents need your attention</strong>` +
      attentionLinksHtml +
      `</div>`
    )
    : '';
  const errorsHtml = visibleErrors.slice(0, BANNER_ERROR_CARD_CAP).map((e) => {
    const agent = e.slug ? ` — ${bannerEscape(e.slug)}` : '';
    const fix = e.fix ? ` Fix: ${bannerEscape(e.fix)}` : '';
    // One-click actions per card kind (2026-11-21 incident review). Plain
    // verbs only; every action hits an authenticated API and re-polls health.
    let actions = '';
    if (e.kind === 'repeat_loop' && e.slug) {
      actions =
        `<button type="button" class="health-banner-action" data-action="repeat" data-slug="${bannerEscape(e.slug)}" data-opt="skip" title="Archive the pending mail — the loop stops and the work is discarded">Skip</button>` +
        `<button type="button" class="health-banner-action" data-action="repeat" data-slug="${bannerEscape(e.slug)}" data-opt="retry" title="Clear the hold and run the mail once more">Retry</button>` +
        `<button type="button" class="health-banner-action" data-action="repeat" data-slug="${bannerEscape(e.slug)}" data-opt="leave" title="Keep the mail pending; dispatch stays held">Leave pending</button>`;
    } else if (e.kind === 'watchdog_stop' && e.slug) {
      actions = `<button type="button" class="health-banner-action" data-action="run" data-slug="${bannerEscape(e.slug)}" title="Re-run the agent's pending mail now">Run now</button>`;
    } else if (e.kind === 'hub_turn_failed') {
      actions = `<button type="button" class="health-banner-action" data-action="run" data-slug="hub" title="Re-dispatch the pending hub mail once more">Retry this turn</button>`;
    } else if ((e.kind === 'model_missing' || e.kind === 'model_load') && e.slug) {
      actions = `<button type="button" class="health-banner-action" data-action="model" data-slug="${bannerEscape(e.slug)}" title="Open the model picker for this agent">Switch model</button>`;
    }
    const authNote = e.kind === 'auth'
      ? ' A key form was sent to the hub inbox — submit it there to resume; dispatch will not retry until then.'
      : '';
    // Captured stderr / diagnostic detail (e.g. hub hard-fail last stderr lines).
    const detailText = e.detail ? ` — ${bannerEscape(String(e.detail).slice(0, 240))}` : '';
    return (
      `<span class="health-banner-item">` +
      `<strong>${bannerEscape(e.title || 'Agent error')}</strong>${agent} ` +
      `<span class="health-banner-detail">${bannerEscape(bannerTimeAgo(e.ts))}${detailText}${fix}${authNote}</span>` +
      actions +
      `<button type="button" class="health-banner-error-dismiss" data-key="${bannerEscape(bannerErrorKey(e))}" title="Dismiss this error card">dismiss</button>` +
      `</span>`
    );
  }).join('');
  // Stale locks (2026-11-21): a dead wrapper left a lock an orphaned CLI child
  // still holds — clearable here, no SSH.
  const staleLocksHtml = staleLocks.slice(0, BANNER_ERROR_CARD_CAP).map((s) => {
    const mins = Math.max(1, Math.round(Number(s.age_secs || 0) / 60));
    return (
      `<span class="health-banner-item">` +
      `<strong>Stale lock — ${bannerEscape(s.slug)}</strong> ` +
      `<span class="health-banner-detail">held ${mins}m by a dead process while an agent process is still lingering — dispatch cannot start this agent.</span>` +
      `<button type="button" class="health-banner-action" data-action="clear-lock" data-slug="${bannerEscape(s.slug)}" title="Stop the leftover process and drop the lock">Clear lock</button>` +
      `</span>`
    );
  }).join('');
  // Quarantined mail (2026-11-21): an operator stop moved pending mail aside so
  // it would not re-fire — offer re-dispatch / discard right here.
  const quarantinedHtml = quarantinedMail.slice(0, BANNER_ERROR_CARD_CAP).map((q) => (
    `<span class="health-banner-item">` +
    `<strong>${bannerEscape(q.slug)} was stopped — ${q.count} mail quarantined</strong> ` +
    `<span class="health-banner-detail">${bannerEscape(q.newest_subject || 'pending mail was moved aside when the agent was stopped')} — choose what to do with it.</span>` +
    `<button type="button" class="health-banner-action" data-action="quarantine" data-slug="${bannerEscape(q.slug)}" data-opt="redispatch" title="Put the mail back in the inbox and run it">Re-dispatch</button>` +
    `<button type="button" class="health-banner-action" data-action="quarantine" data-slug="${bannerEscape(q.slug)}" data-opt="discard" title="Archive the quarantined mail without running it">Discard</button>` +
    `</span>`
  )).join('');
  // Two-line status area (2026-12-24 operator amendment): line 1 (red) =
  // errors/warnings inline with their one-click actions; line 2 (yellow) =
  // the attention line. Either line renders alone when the other has nothing.
  const errorsLineHtml = (red || yellow || bad.length)
    ? (
      `<div class="health-banner-line health-banner-red">` +
      `<strong>${title}</strong>` +
      (details ? `<span class="health-banner-detail">${details}</span>` : '') +
      cooldownHtml +
      holdsHtml +
      backoffsHtml +
      errorsHtml +
      staleLocksHtml +
      quarantinedHtml +
      (safeMode ? `<span class="health-banner-detail">Current health: ${bannerEscape(level)}. The hub will exit safe mode automatically once health is back to ok.</span>` : '') +
      (fallback && !safeMode ? '<span class="health-banner-detail">Fix the paid provider (top up / new key) to restore normal turns.</span>' : '') +
      `</div>`
    )
    : '';
  el.innerHTML = errorsLineHtml + attentionLineHtml;
  syncChatBannerDedupe();
}

function renderConnectionLostBanner() {
  const el = document.getElementById('healthBanner');
  if (!el) return;
  el.hidden = false;
  el.className = 'health-banner';
  el.innerHTML =
    `<div class="health-banner-line health-banner-red">` +
    '<strong>Connection to hub lost</strong>' +
    '<span class="health-banner-detail">The console cannot reach the hub server — retrying…</span>' +
    `</div>`;
  connectionLostShown = true;
  syncChatBannerDedupe();
}

let healthConnFailures = 0;
async function pollHealthBanner() {
  try {
    const res = await fetch('/api/health', { cache: 'no-store' });
    if (!res.ok) throw new Error(`health ${res.status}`);
    healthConnFailures = 0;
    renderHealthBanner(await res.json());
  } catch (_err) {
    // Server unreachable / connection error — show it in the banner after two
    // consecutive failures (avoids flicker on a single dropped request).
    healthConnFailures++;
    if (healthConnFailures >= 2) renderConnectionLostBanner();
  }
}
pollHealthBanner();
setInterval(pollHealthBanner, 30000);

// Dismiss a recent-error card in the health banner (persisted; the card
// comes back only if the server reports the same error again with a new ts).
document.addEventListener('click', (ev) => {
  const btn = ev.target.closest && ev.target.closest('.health-banner-error-dismiss');
  if (!btn) return;
  const key = btn.getAttribute('data-key');
  if (!key) return;
  dismissedBannerErrors.add(key);
  saveDismissedBannerErrors();
  if (lastHealthData) renderHealthBanner(lastHealthData);
});

// Resume a held provider queue from the banner (2026-11-14): one click clears
// the hold and re-dispatches the provider's pending mail. The banner refreshes
// from /api/health either way (the hold disappears when cleared or expired).
document.addEventListener('click', async (ev) => {
  const btn = ev.target.closest && ev.target.closest('.health-banner-queue-resume');
  if (!btn) return;
  const provider = btn.getAttribute('data-provider');
  if (!provider || btn.disabled) return;
  btn.disabled = true;
  try {
    await api('/api/dispatch/provider-queue/resume', {
      method: 'POST',
      body: JSON.stringify({ provider }),
    });
  } catch (_err) {
    // 401 handled inside api(); other failures just fall through to the
    // health re-poll, which re-renders the hold if it is still there.
  }
  pollHealthBanner();
});

// One-click actions on the incident-resilience banner cards (2026-11-21):
//   repeat  — resolve a repeat-loop hold (skip / retry / leave pending)
//   run     — re-run an agent's pending mail now (also "Retry this turn")
//   model   — open the model picker for the failing agent
//   clear-lock — kill the leftover CLI process and drop a stale lock
//   quarantine — re-dispatch or discard mail quarantined by an operator stop
document.addEventListener('click', async (ev) => {
  const btn = ev.target.closest && ev.target.closest('.health-banner-action');
  if (!btn || btn.disabled) return;
  const action = btn.getAttribute('data-action');
  const slug = btn.getAttribute('data-slug') || '';
  const opt = btn.getAttribute('data-opt') || '';
  if (!action) return;
  btn.disabled = true;
  try {
    if (action === 'repeat') {
      await api('/api/dispatch/repeat-loop', {
        method: 'POST',
        body: JSON.stringify({ slug, action: opt }),
      });
    } else if (action === 'run') {
      await api(`/api/agent/${encodeURIComponent(slug)}/run`, { method: 'POST' });
    } else if (action === 'clear-lock') {
      await api('/api/dispatch/clear-stale-lock', {
        method: 'POST',
        body: JSON.stringify({ slug }),
      });
    } else if (action === 'quarantine') {
      await api(`/api/agent/${encodeURIComponent(slug)}/quarantine`, {
        method: 'POST',
        body: JSON.stringify({ action: opt }),
      });
    } else if (action === 'model') {
      const agent = (lastAgentsList || []).find((a) => a && a.slug === slug);
      if (agent) {
        showAgentConfigModal(agent);
      } else {
        btn.disabled = false; // nothing to open — leave the button usable
      }
    }
  } catch (_err) {
    btn.disabled = false; // 401 handled inside api(); keep the action available
    return;
  }
  pollHealthBanner();
});

// TLDR bubble: tapping the speaker re-speaks that reply's summary through the
// existing speakTtsText path (generation token + stop-prior-speech reused).
// No WAV cache this pass — repeat taps re-synthesize.
document.addEventListener('click', (ev) => {
  const btn = ev.target.closest && ev.target.closest('.spoken-aside-speak');
  if (!btn) return;
  const key = btn.getAttribute('data-tldr-key');
  const content = key ? tldrContentByKey.get(key) : '';
  if (!content) return;
  // The tap is a real user gesture, so audio unlock is safe: if TTS is off,
  // re-enable it for this reply instead of doing nothing.
  if (!ttsEnabled) {
    ttsGestureUnlocked = true;
    setTtsEnabled(true);
  }
  speakTtsText(content, { summary: true });
});

// --- Cross-conversation waiting indicator -------------------------------------
// When an agent error lands in a conversation the operator is not viewing,
// show a one-line badge here (never the full error dump). Clicking jumps to
// the originating conversation, which clears the indicator server-side.
let crossChatAlertsCache = [];

/** Which alerts the operator should see in the chat they are viewing. */
function crossChatAlertVisibleFor(alert, currentId) {
  if (!alert || !alert.conversationId) return false;
  // kind 'reply' (unread reply in another chat) is surfaced by the top health
  // banner instead of this badge (2026-11-19).
  if (alert.kind === 'reply') return false;
  return alert.kind === 'pointer'
    ? alert.conversationId === currentId
    : alert.conversationId !== currentId;
}

/** Where the badge click jumps: pointer → where the report landed. */
function crossChatAlertTargetId(alert) {
  if (!alert) return '';
  return alert.kind === 'pointer'
    ? (alert.destination_conversation_id || alert.conversationId)
    : alert.conversationId;
}

function renderCrossChatAlerts() {
  const el = document.getElementById('crossChatAlert');
  if (!el) return;
  // Two shapes, both status-role (never spoken by TTS):
  //  - kind 'error': the report/error lives in a chat the operator is NOT
  //    viewing → badge here, click jumps to that chat.
  //  - kind 'pointer': a proactive report landed in the chat bound to the
  //    sender product; the pointer lives in the chat the operator IS viewing
  //    (2026-11-08 operator rule) → click jumps to where it landed.
  const waiting = crossChatAlertsCache.filter((a) => crossChatAlertVisibleFor(a, currentConversation));
  if (!waiting.length) {
    el.hidden = true;
    el.innerHTML = '';
    return;
  }
  const first = waiting[0];
  const extra = waiting.length > 1 ? ` (+${waiting.length - 1} more)` : '';
  const isPointer = first.kind === 'pointer';
  const target = bannerEscape(crossChatAlertTargetId(first));
  const name = bannerEscape(first.conversation_name || 'another conversation');
  const destination = bannerEscape(first.destination_name || first.conversation_name || 'another conversation');
  el.hidden = false;
  el.className = `cross-chat-alert${isPointer ? ' pointer' : ''}`;
  el.innerHTML =
    `<button type="button" class="cross-chat-alert-link" data-conv-id="${target}">` +
    (isPointer
      ? `↪ report landed in “${destination}”${extra} — click to view`
      : `⚠ Agent error waiting in “${name}”${extra} — click to view`) +
    `</button>`;
}

async function pollCrossChatAlerts() {
  try {
    const res = await fetch('/api/cross-chat-alerts', { cache: 'no-store' });
    if (!res.ok) return;
    const data = await res.json();
    crossChatAlertsCache = Array.isArray(data.alerts) ? data.alerts : [];
    renderCrossChatAlerts();
    // Attention cards live in the health banner — re-render it immediately
    // instead of waiting for the next 30s health poll.
    if (lastHealthData) renderHealthBanner(lastHealthData);
  } catch (_err) { /* server down — indicator state unchanged */ }
}

async function clearCrossChatAlertsFor(id) {
  if (!id) return;
  crossChatAlertsCache = crossChatAlertsCache.filter(
    (a) => !a || a.conversationId !== id,
  );
  renderCrossChatAlerts();
  if (lastHealthData) renderHealthBanner(lastHealthData);
  try {
    await fetch('/api/cross-chat-alerts/clear', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ conversationId: id }),
    });
  } catch (_err) { /* best-effort; entry ages out server-side */ }
}

document.addEventListener('click', (ev) => {
  const btn = ev.target.closest && ev.target.closest('.cross-chat-alert-link');
  if (!btn) return;
  const id = btn.getAttribute('data-conv-id');
  if (!id) return;
  const select = document.getElementById('conversationSelect');
  if (select) select.value = id;
  loadConversation(id).catch(() => {});
});

setInterval(pollCrossChatAlerts, 5000);
pollCrossChatAlerts();

boot();
