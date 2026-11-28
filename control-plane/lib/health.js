'use strict';

/**
 * Hub health watchdog — survival instinct.
 *
 * Two layers share this module:
 *   1. In-process: control-plane server ticks every ~45s (cheap, but dies with the CP).
 *   2. Out-of-process: scripts/health-probe.sh via systemd user timer / cron
 *      (works when the control plane cannot start; OnFailure= still fires).
 *
 * Both write logs/health.json (overwrite) + a single-line logs/health.status.
 * Levels: ok < warn < critical < emergency.
 *
 * Emergency auto-mitigation (no LLM): rotate/truncate logs, prune archives,
 * pause product-agent launches (safe mode), stop helpers. NEVER touches git,
 * registry.json, or company/. Never auto-deletes product artifacts (VCDs,
 * checkpoints) — warn only.
 */

const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

const logCaps = require('./log-caps');
const safeMode = require('./safe-mode');
const { writeJsonAtomic } = require('./atomic-state');

const MB = 1024 * 1024;
const GB = 1024 * MB;

const LEVELS = ['ok', 'warn', 'critical', 'emergency'];

const THRESHOLDS = {
  // Disk free on the hub volume: trip when EITHER the % or the absolute GB line is crossed.
  disk: { warnPct: 15, warnGb: 10, critPct: 10, critGb: 3, emergPct: 5, emergGb: 1 },
  inodes: { warn: 80, crit: 90, emerg: 95 }, // % used
  logs: { warn: 200 * MB, crit: 1 * GB, emergGrowthPerHour: 50 * MB },
  // Volume growth rate (used bytes / hour, from previous health sample).
  growth: { warnBytesPerHour: 2 * GB, critBytesPerHour: 5 * GB, emergBytesPerHour: 10 * GB },
  // Hours until the volume is full at the current growth rate.
  fill: { warnHours: 48, critHours: 12, emergHours: 3 },
  ram: { warnPct: 15, critPct: 8 }, // % MemAvailable
  fds: { warnPct: 70, critPct: 90 }, // % of fd limit
  load: { warnPerCpu: 2, critPerCpu: 4 },
  heartbeat: { warnMs: 60 * 1000, critMs: 3 * 60 * 1000, emergMs: 10 * 60 * 1000 },
  clockSkewMs: 90 * 1000,
};

function maxLevel(a, b) {
  return LEVELS.indexOf(a) >= LEVELS.indexOf(b) ? a : b;
}

function worst(levels) {
  return levels.reduce((acc, l) => (l ? maxLevel(acc, l) : acc), 'ok');
}

function fmtGb(bytes) {
  return `${(Number(bytes || 0) / GB).toFixed(2)}GB`;
}

/**
 * Pure evaluator: map a samples object to per-check levels + overall level.
 * Kept side-effect-free so tests can inject synthetic samples.
 *
 * Samples (all optional; missing → check skipped):
 *   disk: { freeBytes, totalBytes }
 *   inodes: { free, total }
 *   logsBytes, logsGrowthBytesPerHour
 *   growthBytesPerHour (volume used-bytes growth)
 *   ram: { availableBytes, totalBytes }, oomLastHour
 *   load1, cpus, openFds, fdLimit
 *   heartbeatAgeMs
 *   lockStale (hub.lock pid dead), cpPidDead (control-plane.pid dead)
 *   files: { registry, cli, env, auth } = 'ok' | 'corrupt' | 'unreadable' | 'missing'
 *   providerKeyPresent
 *   fsReadOnly, hubDirsWritable
 *   clockSkewMs
 *   providerFallbackActive
 *   startRetryCount10m (control_plane_start_retry events in the last 10 min)
 *   providerQueueBackoffs: [{ provider, held, backoffRemaining, consecutive }]
 *   hubDispatchGated: { provider, backoffRemaining, held, consecutive } | null
 *   hubDaemonSocket: { pidAlive, socketPresent } | null
 *   healthWriterAgeMs
 */
function evaluateChecks(s) {
  const checks = [];
  const add = (name, level, detail) => checks.push({ name, level, detail });

  // --- Disk free on hub volume ---
  if (s.disk && s.disk.totalBytes > 0) {
    const freePct = (s.disk.freeBytes / s.disk.totalBytes) * 100;
    const freeGb = s.disk.freeBytes / GB;
    const t = THRESHOLDS.disk;
    let level = 'ok';
    if (freePct < t.emergPct || freeGb < t.emergGb) level = 'emergency';
    else if (freePct < t.critPct || freeGb < t.critGb) level = 'critical';
    else if (freePct < t.warnPct || freeGb < t.warnGb) level = 'warn';
    add('disk_free', level, `${freePct.toFixed(1)}% free (${fmtGb(s.disk.freeBytes)})`);
  }

  // --- Inodes ---
  if (s.inodes && s.inodes.total > 0) {
    const usedPct = ((s.inodes.total - s.inodes.free) / s.inodes.total) * 100;
    const t = THRESHOLDS.inodes;
    let level = 'ok';
    if (usedPct > t.emerg) level = 'emergency';
    else if (usedPct > t.crit) level = 'critical';
    else if (usedPct > t.warn) level = 'warn';
    add('inodes', level, `${usedPct.toFixed(1)}% used`);
  }

  // --- Hub logs/ size (+ growth) ---
  if (s.logsBytes != null) {
    const t = THRESHOLDS.logs;
    let level = 'ok';
    if (s.logsGrowthBytesPerHour != null && s.logsGrowthBytesPerHour > t.emergGrowthPerHour) {
      level = 'emergency';
    } else if (s.logsBytes > t.crit) level = 'critical';
    else if (s.logsBytes > t.warn) level = 'warn';
    const growth = s.logsGrowthBytesPerHour != null
      ? ` (+${Math.round(s.logsGrowthBytesPerHour / MB)}MB/h)` : '';
    add('logs_size', level, `${fmtGb(s.logsBytes)}${growth}`);
  }

  // --- Volume growth rate / time-to-full ---
  if (s.growthBytesPerHour != null && s.disk && s.disk.freeBytes != null) {
    const t = THRESHOLDS.growth;
    const tf = THRESHOLDS.fill;
    let level = 'ok';
    let detail = `${Math.round(s.growthBytesPerHour / MB)}MB/h`;
    if (s.growthBytesPerHour > 0) {
      const hoursToFull = s.disk.freeBytes / s.growthBytesPerHour;
      detail += `, full in ~${hoursToFull.toFixed(1)}h`;
      if (hoursToFull < tf.emergHours || s.growthBytesPerHour > t.emergBytesPerHour) level = 'emergency';
      else if (hoursToFull < tf.critHours || s.growthBytesPerHour > t.critBytesPerHour) level = 'critical';
      else if (hoursToFull < tf.warnHours || s.growthBytesPerHour > t.warnBytesPerHour) level = 'warn';
    }
    add('volume_growth', level, detail);
  }

  // --- RAM available ---
  if (s.ram && s.ram.totalBytes > 0) {
    const availPct = (s.ram.availableBytes / s.ram.totalBytes) * 100;
    const t = THRESHOLDS.ram;
    let level = 'ok';
    if (s.oomLastHour) level = 'emergency';
    else if (availPct < t.critPct) level = 'critical';
    else if (availPct < t.warnPct) level = 'warn';
    add('ram_available', level, `${availPct.toFixed(1)}% available${s.oomLastHour ? ' (OOM in last hour)' : ''}`);
  }

  // --- Load / FD count ---
  if (s.load1 != null && s.cpus > 0) {
    const perCpu = s.load1 / s.cpus;
    const t = THRESHOLDS.load;
    let level = 'ok';
    if (perCpu > t.critPerCpu) level = 'critical';
    else if (perCpu > t.warnPerCpu) level = 'warn';
    add('load', level, `load1=${s.load1.toFixed(2)} over ${s.cpus} cpus`);
  }
  if (s.openFds != null && s.fdLimit > 0) {
    const usedPct = (s.openFds / s.fdLimit) * 100;
    const t = THRESHOLDS.fds;
    let level = 'ok';
    if (s.openFds >= s.fdLimit) level = 'emergency'; // fork/EMFILE territory
    else if (usedPct > t.critPct) level = 'critical';
    else if (usedPct > t.warnPct) level = 'warn';
    add('fd_count', level, `${s.openFds}/${s.fdLimit} (${usedPct.toFixed(0)}%)`);
  }

  // --- Control-plane heartbeat ---
  if (s.heartbeatAgeMs != null) {
    const t = THRESHOLDS.heartbeat;
    let level = 'ok';
    if (s.heartbeatAgeMs > t.emergMs) level = 'emergency';
    else if (s.heartbeatAgeMs > t.critMs) level = 'critical';
    else if (s.heartbeatAgeMs > t.warnMs) level = 'warn';
    add('heartbeat', level, `control plane last seen ${Math.round(s.heartbeatAgeMs / 1000)}s ago`);
  }

  // --- Hub daemon / lock / pid ---
  if (s.lockStale || s.cpPidDead) {
    let level = 'warn';
    if (s.cpPidDead) level = 'critical';
    if (s.cpPidDead && s.heartbeatAgeMs != null && s.heartbeatAgeMs > THRESHOLDS.heartbeat.critMs) {
      level = 'emergency'; // cannot start
    }
    add('hub_daemon', level, [s.lockStale ? 'stale hub.lock' : '', s.cpPidDead ? 'control-plane pid dead' : '']
      .filter(Boolean).join('; '));
  }

  // --- Registry / env / auth readable + not corrupt ---
  if (s.files) {
    const bad = Object.entries(s.files).filter(([, v]) => v && v !== 'ok' && v !== 'missing');
    if (bad.length > 0) {
      add('config_files', 'critical', bad.map(([k, v]) => `${k}: ${v}`).join(', '));
    }
  }

  // --- Provider key present ---
  if (s.providerKeyPresent === false) {
    add('provider_key', 'critical', 'no API key for the configured provider');
  }

  // --- Filesystem writable ---
  if (s.fsReadOnly) add('fs_writable', 'emergency', 'filesystem remounted read-only');
  else if (s.hubDirsWritable === false) add('fs_writable', 'emergency', 'hub dirs not writable');

  // --- Clock skew (wall vs monotonic drift between probes) ---
  if (s.clockSkewMs != null && Math.abs(s.clockSkewMs) > THRESHOLDS.clockSkewMs) {
    add('clock_skew', 'warn', `wall clock jumped ~${Math.round(s.clockSkewMs / 1000)}s between probes`);
  }

  // --- Provider fallback flag (informational; banner surfaces it) ---
  if (s.providerFallbackActive) {
    add('provider_fallback', 'warn', 'paid provider refused; hub turns running on local Ollama');
  }

  // --- Freeze detection (2026-11-28 hub freeze review) ---
  // EADDRINUSE retry storm: two supervisors (or a restart loop) fighting over
  // the control-plane port. The 2026-11-28 incident logged 12.5k+ retries
  // while the storm members each ran startup recovery against the live CP.
  if (s.startRetryCount10m != null && s.startRetryCount10m > 20) {
    add('start_retry_storm', 'critical',
      `${s.startRetryCount10m} control-plane start retries in 10m — two supervisors are fighting over the port`);
  }
  // Hub dispatch gated by provider backoff: the 2026-11-28 freeze — the hub's
  // provider climbed the failure ladder to a 900s backoff and every hub launch
  // was silently skipped while operator mail queued. Warn (transient by
  // design) but always visible, unlike the pre-fix silent skip.
  if (s.hubDispatchGated) {
    const g = s.hubDispatchGated;
    add('hub_dispatch_gated', 'warn',
      `hub turns gated by ${g.provider} provider ${g.held ? 'HELD queue' : `backoff (${Math.round(g.backoffRemaining)}s remaining)`}`);
  }
  // Other providers deep in backoff (informational threshold: 10 min).
  const deepBackoff = (s.providerQueueBackoffs || [])
    .filter((b) => !s.hubDispatchGated || b.provider !== s.hubDispatchGated.provider)
    .filter((b) => b.backoffRemaining > 10 * 60 || b.held);
  if (deepBackoff.length > 0) {
    add('provider_backoff', 'warn',
      deepBackoff.map((b) => `${b.provider}${b.held ? ' (HELD)' : ` (${Math.round(b.backoffRemaining)}s)`}`).join(', '));
  }
  // Hub daemon pid alive but socket missing — warm turns silently fall back
  // to cold spawns until the daemon is restarted.
  if (s.hubDaemonSocket && s.hubDaemonSocket.pidAlive && !s.hubDaemonSocket.socketPresent) {
    add('hub_daemon_socket', 'warn', 'hub daemon pid alive but socket missing — warm turns fall back to cold spawn');
  }
  // No health writer for 10+ minutes: both the in-process tick AND the
  // out-of-process probe have gone quiet (the 2026-11-28 "health-warn lines
  // stop abruptly" symptom must escalate, not fade).
  if (s.healthWriterAgeMs != null && s.healthWriterAgeMs > 10 * 60 * 1000) {
    add('health_writer_stale', 'critical',
      `no health writer for ${Math.round(s.healthWriterAgeMs / 60000)}m — in-process tick and probe both quiet`);
  }

  const level = worst(checks.map((c) => c.level));
  return { level, checks, ts: new Date().toISOString() };
}

// ---------------------------------------------------------------------------
// Samplers (real system data)
// ---------------------------------------------------------------------------

function readJson5(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch (_err) {
    return undefined;
  }
}

function heartbeatAgeMs(hub) {
  const file = path.join(hub, '.bizagent', 'control-plane.heartbeat');
  try {
    const raw = fs.readFileSync(file, 'utf8').trim();
    const ms = Number(raw);
    if (Number.isFinite(ms) && ms > 0) return Math.max(0, Date.now() - ms);
    return Math.max(0, Date.now() - fs.statSync(file).mtimeMs);
  } catch (_err) {
    return null; // no heartbeat yet — do not alarm a fresh install
  }
}

function pidAlive(pid) {
  const n = Number(pid);
  if (!n || !Number.isFinite(n)) return false;
  try {
    process.kill(n, 0);
    return true;
  } catch (err) {
    return err.code === 'EPERM';
  }
}

function lockStale(hub) {
  const pidFile = path.join(hub, '.bizagent', 'hub.lock', 'pid');
  try {
    const pid = fs.readFileSync(pidFile, 'utf8').trim();
    return !pidAlive(pid);
  } catch (_err) {
    return false;
  }
}

function cpPidDead(hub) {
  try {
    const pid = fs.readFileSync(path.join(hub, '.bizagent', 'control-plane.pid'), 'utf8').trim();
    return !!pid && !pidAlive(pid);
  } catch (_err) {
    return false;
  }
}

function memAvailable() {
  // Prefer MemAvailable (includes reclaimable cache) on Linux.
  try {
    const text = fs.readFileSync('/proc/meminfo', 'utf8');
    const m = text.match(/^MemAvailable:\s+(\d+)\s kB/m);
    if (m) return { availableBytes: Number(m[1]) * 1024, totalBytes: os.totalmem() };
  } catch (_err) { /* non-Linux */ }
  return { availableBytes: os.freemem(), totalBytes: os.totalmem() };
}

function systemFdCount() {
  try {
    const nr = fs.readFileSync('/proc/sys/fs/file-nr', 'utf8').trim().split(/\s+/);
    const open = Number(nr[0]);
    const limit = Number(nr[2]);
    if (Number.isFinite(open) && Number.isFinite(limit) && limit > 0) return { openFds: open, fdLimit: limit };
  } catch (_err) { /* non-Linux */ }
  return null;
}

function fdLimitFromShell() {
  try {
    const out = execFileSync('bash', ['-c', 'ulimit -n'], { encoding: 'utf8' });
    const n = Number(String(out).trim());
    return Number.isFinite(n) ? n : 0;
  } catch (_err) {
    return 0;
  }
}

/** Resolve the hub's configured provider (registry settings.hub_agent) → { name, def } via cli.json. */
function resolveHubProviderDef(hub) {
  const registry = readJson5(path.join(hub, 'registry.json'));
  if (!registry) return null;
  const settings = registry.settings || {};
  const hubAgent = settings.hub_agent || {};
  let name = String(hubAgent.provider || hubAgent.cliName || settings.provider || '').trim();
  if (!name) return null;
  try {
    const { resolveProviderName, providerEntries, loadCliJson } = require('./cli-config');
    const cliJson = loadCliJson(hub);
    name = resolveProviderName(name, cliJson);
    return { name, def: providerEntries(cliJson)[name] || null };
  } catch (_err) {
    return null;
  }
}

/** Map provider name (registry settings.hub_agent.provider) → its key env var. */
function providerKeyEnv(hub) {
  const resolved = resolveHubProviderDef(hub);
  return (resolved && resolved.def && resolved.def.keyEnv) || '';
}

/** Keyless providers (e.g. local Ollama) need no API key — health must not demand one. */
function providerKeyOptional(hub) {
  const resolved = resolveHubProviderDef(hub);
  if (!resolved || !resolved.def) return false;
  return resolved.def.optionalKey === true || resolved.name === 'ollama';
}

function providerKeyPresent(hub) {
  const keyEnv = providerKeyEnv(hub);
  if (!keyEnv) return null; // unknown provider → skip check
  if (providerKeyOptional(hub)) return null; // keyless provider (local Ollama) → skip check
  if (process.env[keyEnv] && String(process.env[keyEnv]).trim()) return true;
  try {
    const envText = fs.readFileSync(path.join(hub, '.bizagent', 'env'), 'utf8');
    const m = envText.match(new RegExp(`^${keyEnv}=(.+)$`, 'm'));
    return !!(m && m[1] && m[1].trim().replace(/^["']|["']$/g, ''));
  } catch (_err) {
    return false;
  }
}

function checkConfigFiles(hub) {
  const files = {};
  const jsonCheck = (rel, required) => {
    const p = path.join(hub, rel);
    if (!fs.existsSync(p)) return required ? 'missing' : 'missing';
    try {
      JSON.parse(fs.readFileSync(p, 'utf8'));
      return 'ok';
    } catch (_err) {
      return 'corrupt';
    }
  };
  files.registry = jsonCheck('registry.json', true);
  try {
    files.cli = fs.existsSync(path.join(hub, 'cli.json')) ? jsonCheck('cli.json', false) : 'missing';
  } catch (_err) {
    files.cli = 'unreadable';
  }
  const envFile = path.join(hub, '.bizagent', 'env');
  if (!fs.existsSync(envFile)) files.env = 'missing';
  else {
    try {
      fs.accessSync(envFile, fs.constants.R_OK);
      files.env = 'ok';
    } catch (_err) {
      files.env = 'unreadable';
    }
  }
  const authFile = path.join(hub, '.bizagent', 'auth.json');
  if (!fs.existsSync(authFile)) files.auth = 'missing';
  else {
    try {
      JSON.parse(fs.readFileSync(authFile, 'utf8'));
      files.auth = 'ok';
    } catch (_err) {
      files.auth = 'corrupt';
    }
  }
  return files;
}

function writableProbe(hub) {
  const probe = path.join(hub, '.bizagent', `.health-write-${process.pid}`);
  try {
    fs.mkdirSync(path.dirname(probe), { recursive: true });
    fs.writeFileSync(probe, 'ok');
    fs.unlinkSync(probe);
    return { fsReadOnly: false, hubDirsWritable: true };
  } catch (err) {
    const readOnly = err && (err.code === 'EROFS' || /read-only/i.test(String(err.message)));
    return { fsReadOnly: readOnly, hubDirsWritable: !readOnly ? false : true };
  }
}

function clockSkewMs(hub) {
  // Compare wall-clock delta vs monotonic delta since the previous probe.
  const stateFile = path.join(hub, '.bizagent', 'health-state.json');
  const prev = readJson5(stateFile);
  const mono = Number(process.hrtime.bigint() / 1000000n);
  const wall = Date.now();
  let skew = null;
  if (prev && Number.isFinite(prev.wallMs) && Number.isFinite(prev.monoMs)) {
    const wallDelta = wall - prev.wallMs;
    const monoDelta = mono - prev.monoMs;
    if (monoDelta >= 0) skew = wallDelta - monoDelta;
  }
  try {
    writeJsonAtomic(stateFile, { wallMs: wall, monoMs: mono });
  } catch (_err) { /* ignore */ }
  return skew;
}

function providerFallbackActive(hub) {
  try {
    const raw = JSON.parse(fs.readFileSync(path.join(hub, '.bizagent', 'ollama-fallback.json'), 'utf8'));
    return !!(raw && raw.active);
  } catch (_err) {
    return false;
  }
}

// --- Freeze-detection samplers (2026-11-28 hub freeze review) ---------------

/**
 * Count `control_plane_start_retry` events in the recent structured.log tail.
 * A storm of these means two supervisors (or a restart loop) are fighting over
 * the control-plane port. Bounded scan: last `maxBytes` of the log only.
 */
function startRetryCount(hub, { windowMs = 10 * 60 * 1000, maxBytes = 512 * 1024 } = {}) {
  try {
    const file = path.join(hub, 'logs', 'structured.log');
    const st = fs.statSync(file);
    const start = Math.max(0, st.size - maxBytes);
    const buf = Buffer.alloc(st.size - start);
    const fd = fs.openSync(file, 'r');
    try {
      fs.readSync(fd, buf, 0, buf.length, start);
    } finally {
      fs.closeSync(fd);
    }
    const cutoff = Date.now() - windowMs;
    let n = 0;
    for (const line of buf.toString('utf8').split('\n')) {
      if (!line.includes('control_plane_start_retry')) continue;
      const m = line.match(/"ts":"([^"]+)"/);
      const ts = m ? Date.parse(m[1]) : NaN;
      if (Number.isFinite(ts) && ts >= cutoff) n += 1;
    }
    return n;
  } catch (_err) {
    return null;
  }
}

/**
 * Per-provider dispatch-gate state read straight from
 * .bizagent/provider-queue/*.json (mirrors dispatcher's providerQueueGate
 * without requiring the heavy dispatcher module from the health path).
 */
function providerQueueBackoffs(hub, { now } = {}) {
  const dir = path.join(hub, '.bizagent', 'provider-queue');
  let entries;
  try {
    entries = fs.readdirSync(dir);
  } catch (_err) {
    return [];
  }
  const at = Math.floor((now || Date.now()) / 1000);
  const out = [];
  for (const entry of entries) {
    const match = /^([a-z0-9_-]+)\.json$/.exec(entry);
    if (!match) continue;
    let s;
    try { s = JSON.parse(fs.readFileSync(path.join(dir, entry), 'utf8')); } catch (_err) { continue; }
    if (!s || typeof s !== 'object') continue;
    const backoffRemaining = Math.max(0, Number(s.backoffUntil || 0) - at);
    const held = !!s.held;
    if (!held && backoffRemaining <= 0) continue;
    out.push({
      provider: match[1],
      held,
      backoffRemaining,
      consecutive: Number(s.consecutive || 0),
    });
  }
  return out;
}

/** Hub-daemon socket state: { pidAlive, socketPresent } or null when no pidfile. */
function hubDaemonSocket(hub) {
  let pid = '';
  try {
    pid = fs.readFileSync(path.join(hub, '.bizagent', 'hub-daemon.pid'), 'utf8').trim();
  } catch (_err) {
    return null;
  }
  const n = Number(pid);
  let pidAlive = false;
  if (n && Number.isFinite(n)) {
    try { process.kill(n, 0); pidAlive = true; } catch (err) { pidAlive = err.code === 'EPERM'; }
  }
  let socketPresent = false;
  try { socketPresent = fs.existsSync(path.join(hub, '.bizagent', 'hub.sock')); } catch (_err) { /* ignore */ }
  return { pidAlive, socketPresent };
}

/** Age (ms) of the last health write — detects a health system gone quiet. */
function healthWriterAgeMs(hub) {
  try {
    return Math.max(0, Date.now() - fs.statSync(path.join(hub, 'logs', 'health.json')).mtimeMs);
  } catch (_err) {
    return null; // never written yet — do not alarm a fresh install
  }
}

/** Gather real samples for the hub. Cheap: statfs + a bounded logs walk. */
function sample(hub, { now } = {}) {
  const at = now || new Date().toISOString();
  const space = logCaps.volumeSpace(hub);
  const logsBytes = logCaps.logsDirBytes(hub);

  // Growth rate: compare volume used bytes against the previous health.json.
  let growthBytesPerHour = null;
  let logsGrowthBytesPerHour = null;
  const prevRaw = readJson5(path.join(hub, 'logs', 'health.json'));
  const prev = (prevRaw && prevRaw.samples) || prevRaw; // reports nest samples
  const prevTs = prevRaw && prevRaw.ts;
  if (prev && prevTs && space) {
    const dtH = (Date.now() - Date.parse(prevTs)) / 3600000;
    if (dtH > 0.02 && dtH < 6 && prev.disk && prev.disk.totalBytes > 0) {
      const usedNow = space.totalBytes - space.freeBytes;
      const usedPrev = prev.disk.totalBytes - prev.disk.freeBytes;
      growthBytesPerHour = (usedNow - usedPrev) / dtH;
    }
    if (dtH > 0.02 && dtH < 6 && prev.logsBytes != null) {
      logsGrowthBytesPerHour = (logsBytes - prev.logsBytes) / dtH;
    }
  }

  const fds = systemFdCount() || (() => {
    const limit = fdLimitFromShell();
    return limit > 0 ? { openFds: null, fdLimit: limit } : null;
  })();

  const write = writableProbe(hub);

  return {
    at,
    disk: space,
    inodes: (() => {
      try {
        const s = fs.statfsSync(hub);
        return { free: Number(s.ffree), total: Number(s.files) };
      } catch (_err) {
        return null;
      }
    })(),
    logsBytes,
    logsGrowthBytesPerHour,
    growthBytesPerHour,
    ram: { availableBytes: memAvailable().availableBytes, totalBytes: os.totalmem() },
    oomLastHour: false, // detection is opt-in via BIZAGENT_HEALTH_OOM_CMD (see probe)
    load1: os.loadavg()[0],
    cpus: os.cpus().length,
    openFds: fds ? fds.openFds : null,
    fdLimit: fds ? fds.fdLimit : 0,
    heartbeatAgeMs: heartbeatAgeMs(hub),
    lockStale: lockStale(hub),
    cpPidDead: cpPidDead(hub),
    files: checkConfigFiles(hub),
    providerKeyPresent: providerKeyPresent(hub),
    fsReadOnly: write.fsReadOnly,
    hubDirsWritable: write.hubDirsWritable,
    clockSkewMs: clockSkewMs(hub),
    providerFallbackActive: providerFallbackActive(hub),
    // Freeze-detection samples (2026-11-28 hub freeze review).
    startRetryCount10m: startRetryCount(hub),
    providerQueueBackoffs: providerQueueBackoffs(hub),
    hubDispatchGated: (() => {
      const resolved = resolveHubProviderDef(hub);
      const hubProvider = resolved && resolved.name;
      if (!hubProvider) return null;
      const gate = providerQueueBackoffs(hub).find((b) => b.provider === hubProvider);
      return gate
        ? { provider: gate.provider, backoffRemaining: gate.backoffRemaining, held: gate.held, consecutive: gate.consecutive }
        : null;
    })(),
    hubDaemonSocket: hubDaemonSocket(hub),
    healthWriterAgeMs: healthWriterAgeMs(hub),
  };
}

// ---------------------------------------------------------------------------
// Writers + alerts
// ---------------------------------------------------------------------------

function writeHealthFiles(hub, report) {
  const logsDir = path.join(hub, 'logs');
  fs.mkdirSync(logsDir, { recursive: true });
  const body = `${JSON.stringify(report, null, 2)}\n`;
  // Overwrite (never append) — health.json must not grow.
  fs.writeFileSync(path.join(logsDir, 'health.json'), body, 'utf8');
  const top = (report.checks || [])
    .filter((c) => c.level !== 'ok')
    .map((c) => `${c.name}=${c.detail}`)
    .join(' ');
  fs.writeFileSync(
    path.join(logsDir, 'health.status'),
    `${report.level}${top ? ` ${top}` : ''}\n`,
    'utf8',
  );
}

/**
 * Local last-resort alert: HEALTH-ALERT.md in the hub root (Library can show it).
 * Persisted until the check is green again.
 */
function updateHealthAlertFile(hub, report) {
  const file = path.join(hub, 'HEALTH-ALERT.md');
  if (report.level === 'ok' || report.level === 'warn') {
    try { fs.unlinkSync(file); } catch (_err) { /* absent */ }
    return false;
  }
  const bad = (report.checks || []).filter((c) => c.level !== 'ok');
  const lines = [
    `# HEALTH-ALERT — ${report.level.toUpperCase()}`,
    '',
    `\`${report.ts}\` — the BizAgent health watchdog tripped on this hub.`,
    '',
    ...bad.map((c) => `- **${c.name}** (${c.level}): ${c.detail}`),
    '',
    'The control plane may be unable to start or run turns. Check `logs/health.json`,',
    'free disk space, and `journalctl --user -u bizagent-health.service`.',
    '',
    'This file is removed automatically when the next health check is green.',
    '',
  ];
  try {
    fs.writeFileSync(file, lines.join('\n'), 'utf8');
    return true;
  } catch (_err) {
    return false; // disk may already be unwritable — the probe exit code still fires OnFailure
  }
}

// Health levels are banner-only (operator rule 2026-11-08): warn/emergency are
// shown in the console health banner and in `logs/health.json`, never as a chat
// bubble. Chat stays reserved for things that pertain to the chat session itself
// (model/API failures, file-not-found, dispatch problems) — see
// `dispatcher.recordAgentError`, which still posts error bubbles.

// ---------------------------------------------------------------------------
// Emergency auto-mitigation (no LLM involved)
// ---------------------------------------------------------------------------

function stopHelpers(hub) {
  try {
    execFileSync('bash', ['-c', 'pkill -f -- "--helper" || true'], { timeout: 5000 });
    return true;
  } catch (_err) {
    return false;
  }
}

function pruneArchives(hub) {
  const script = path.join(hub, 'scripts', 'prune-archives.sh');
  try {
    execFileSync('bash', [script, '--days', '3', String(hub)], { timeout: 60000 });
    return true;
  } catch (_err) {
    return false;
  }
}

/**
 * Emergency mitigation. Returns a summary of what was done.
 * Never deletes git, registry.json, or company/. Never deletes product
 * artifacts (VCDs, checkpoints) — those only ever produce warnings.
 */
function mitigate(hub, report) {
  const done = [];
  if (report.level !== 'emergency') return done;
  if (!safeMode.isSafeMode(hub)) {
    if (safeMode.enterSafeMode(hub, `health emergency: ${report.ts}`)) done.push('safe_mode_entered');
  }
  const capped = logCaps.capLogs(hub, { keepBytes: 512 * 1024 });
  if (capped.files > 0) done.push(`logs_capped(${capped.files} files, -${Math.round(capped.bytesRemoved / MB)}MB)`);
  if (pruneArchives(hub)) done.push('archives_pruned');
  if (stopHelpers(hub)) done.push('helpers_stopped');
  try {
    const { logEvent } = require('./log');
    logEvent(hub, { event: 'health_emergency_mitigation', actions: done, level: report.level });
  } catch (_err) { /* ignore */ }
  return done;
}

/**
 * Auto-exit safe mode once health has recovered.
 *
 * Only flags whose reason starts with "health emergency" are eligible
 * (operator-set flags stay manual). Requires `ok` on N consecutive probe runs
 * (default 2, BIZAGENT_SAFE_MODE_EXIT_RUNS override); the streak persists in
 * .bizagent/safe-mode-exit-state.json so the in-process timer and the
 * out-of-process probe count together. Non-ok runs reset the streak, and the
 * exit itself is idempotent (exitSafeMode on an already-cleared flag is a
 * no-op success), so concurrent probes cannot flap or corrupt state.
 * Returns true when this run cleared the flag.
 */
function maybeAutoExitSafeMode(hub, report) {
  const flag = safeMode.readFlag(hub);
  const stateFile = path.join(hub, '.bizagent', 'safe-mode-exit-state.json');
  const readStreak = () => {
    try {
      const s = JSON.parse(fs.readFileSync(stateFile, 'utf8'));
      return Number(s && s.okStreak) || 0;
    } catch (_err) {
      return 0;
    }
  };
  const decision = safeMode.autoExitDecision({
    level: report && report.level,
    flag,
    okStreak: readStreak(),
  });
  // Persist the streak atomically (tmp + rename) so concurrent probes see a
  // whole number; a lost update at worst delays the exit by one run.
  try {
    writeJsonAtomic(stateFile, { okStreak: decision.okStreak, ts: new Date().toISOString() });
  } catch (_err) { /* unwritable disk — exit simply waits for a later run */ }
  if (!decision.exit) return false;
  if (!safeMode.exitSafeMode(hub)) return false;
  try {
    const { logEvent } = require('./log');
    logEvent(hub, {
      event: 'safe_mode_auto_exit',
      status: 'ok',
      level: report && report.level,
      ok_streak: decision.okStreak,
      required_runs: safeMode.autoExitRuns(),
    });
  } catch (_err) { /* ignore */ }
  try {
    console.log(`${new Date().toISOString()} health: safe mode auto-exit after ${decision.okStreak} ok run(s) (health recovered)`);
  } catch (_err) { /* ignore */ }
  return true;
}

/**
 * One watchdog pass: sample → evaluate → write files → alert → mitigate.
 * Used by both the in-process timer and the out-of-process probe.
 */
function runHealthCheck(hub, { mitigate: doMitigate = true } = {}) {
  const samples = sample(hub);
  const report = evaluateChecks(samples);
  report.samples = samples;
  try {
    writeHealthFiles(hub, report);
  } catch (_err) { /* disk may be full; probe exit code still signals */ }
  try {
    updateHealthAlertFile(hub, report);
  } catch (_err) { /* ignore */ }
  let actions = [];
  if (doMitigate) {
    try {
      actions = mitigate(hub, report);
    } catch (_err) { /* ignore */ }
    try {
      if (maybeAutoExitSafeMode(hub, report)) actions.push('safe_mode_exited');
    } catch (_err) { /* ignore */ }
  }
  report.mitigation = actions;
  return report;
}

module.exports = {
  LEVELS,
  THRESHOLDS,
  evaluateChecks,
  heartbeatAgeMs,
  healthWriterAgeMs,
  hubDaemonSocket,
  providerQueueBackoffs,
  providerKeyPresent,
  startRetryCount,
  maybeAutoExitSafeMode,
  mitigate,
  runHealthCheck,
  sample,
  updateHealthAlertFile,
  writeHealthFiles,
};
