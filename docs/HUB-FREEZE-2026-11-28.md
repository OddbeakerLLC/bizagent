# Hub freeze 2026-11-28 — root cause, detection, auto-recovery

Incident: on 2026-11-28 the hub appeared frozen — operator messages queued with
no dispatch for ~15 minutes, and only a hard kill + restart fixed it. This doc
records the best-evidence diagnosis from `logs/structured.log` and describes
the detection + scoped auto-recovery shipped in response.

## Timeline (UTC, from structured.log)

- 17:37 — an `EADDRINUSE` retry storm is already running: a second control
  plane process fails to bind `0.0.0.0:8787` every ~3 s, logs
  `control_plane_start_retry`, and exits. (The storm is chronic — the rotated
  log shows the same pattern on 2026-11-26.)
- 19:20–19:22 — hub turns run via `hub_warm_fallback reason=no_socket`: the
  warm hub-daemon's socket was gone; cold spawns took over (worked, but slower).
- 19:34–19:55 — provider failures escalate: `beakernet` (local :8901) ×2 and
  `venice` ×4 network errors, backoff ladder 60→120→300→900 s.
- 19:55:27 — venice failure #4 arms a **900 s provider backoff**.
- 19:55–20:04 — the control plane keeps ticking and serving HTTP, but every
  hub launch is **silently skipped** by the provider-queue gate
  (`skippedQueue`, no log line, no banner — holds surface, backoffs did not).
  Operator mail written to the hub inbox at 19:56:54 and 19:58:36 is never
  dispatched. This is the "freeze" the operator experienced.
- 19:25 / 20:01 — operator restarts do not help: the provider-queue state file
  persists on disk, so the backoff survives restarts; the EADDRINUSE storm
  continues throughout.
- 20:10 — operator kills the hub and restarts; the backoff window expires and
  a successful turn logs `provider_recovered venice` at 20:13:01.

## Root cause

1. **The visible freeze was a silent dispatch gate, not a wedged event loop.**
   The hub's provider (venice) accumulated 4 consecutive network failures and
   the per-provider backoff ladder reached 900 s. `dispatchPendingAgents`
   checks `providerQueueGate(hubProvider)` for the hub exactly like any agent
   and skipped every launch — with no log event, no health signal, and no
   banner (the banner only showed *held* queues, and the hold never tripped
   because `max_provider_failures` was not reached). The control plane itself
   stayed healthy: ticks continued at the normal cadence and HTTP kept
   serving, which is also why the heartbeat-based health checks stayed green.
2. **A chronic EADDRINUSE crash-loop ran alongside the live control plane.**
   Two supervisors exist on this hub (the systemd user unit with
   `Restart=on-failure`/`RestartSec=3` and the nohup/cron keep-alive path).
   When a nohup control plane holds the port, the systemd unit's process exits
   1 on EADDRINUSE and systemd restarts it every ~3 s — forever. Each storm
   member ran the **pre-listen** boot sequence: startup recovery (clearing the
   live CP's locks and re-queueing its dispatches), a full dispatch tick
   (duplicate agent launches), the pidfile write, and the heartbeat write —
   corrupting live state and **spoofing the health signals** (fresh heartbeat
   + live-looking pidfile) that the out-of-process probe relies on.
3. **Provider HTTP calls had no explicit hard timeout in the agent runtime's
   direct-provider path** (the OpenAI SDK default of 10 min applied
   implicitly; llmapi mode already set one).

## What shipped

### Scoped EADDRINUSE auto-recovery (`control-plane/server.js`)

- **Bind first, mutate later.** `start()` now runs startup recovery, writes
  the pidfile, and starts the tick/health loops only from the listen success
  callback. A process that loses the bind race can no longer touch state or
  spoof heartbeat/pidfile signals.
- **Port-holder identification.** On EADDRINUSE the holder is found via
  `/proc/net/tcp(6)` inode → `/proc/<pid>/fd` and classified: is it a
  `bizagent-control-plane.js serve` process, and does its `--hub`/env/cwd
  match this hub? Two evidence signals are collected: the hub heartbeat file's
  age and the holder *process* age (`/proc/<pid>/stat` starttime).
- **Yield (safe default).** Same-hub holder with a fresh heartbeat → log
  `control_plane_start_yielded` and **exit 0**, so `Restart=on-failure`
  supervisors stop crash-looping. This ends the storm by itself.
- **Takeover (verified-stale only).** Same-hub holder whose heartbeat is
  older than `BIZAGENT_CP_TAKEOVER_STALE_SECS` (default 180 s, clamp 60–3600)
  AND whose *process* is at least that old → log `control_plane_port_takeover`,
  SIGTERM (SIGKILL after 1.5 s), retry the bind once. The process-age guard
  exists because a freshly started holder inherits the dead predecessor's
  stale heartbeat file for its first moments — killing on that inherited
  evidence could take out a healthy control plane mid-boot, so a young holder
  always yields. A missing heartbeat file counts as *no evidence* → yield,
  never kill. Foreign processes and other hubs' control planes are never
  touched.

### Detection (`control-plane/lib/health.js`)

New checks in both the in-process tick and the out-of-process probe:

- `start_retry_storm` (critical) — > 20 `control_plane_start_retry` events in
  10 min (bounded tail scan of structured.log).
- `hub_dispatch_gated` (warn) — the hub's provider is held or in failure
  backoff; detail carries the provider and remaining seconds. This is the
  alert that was missing during the incident.
- `provider_backoff` (warn) — any other provider held or backed off > 10 min.
- `hub_daemon_socket` (warn) — daemon pid alive but socket missing (warm
  turns silently falling back to cold spawns).
- `health_writer_stale` (critical) — no health writer (in-process tick AND
  out-of-process probe) for > 10 min; "warn lines stop abruptly" now
  escalates instead of fading.

### Visibility

- Dispatcher logs a throttled `dispatch_skipped_provider_backoff` event
  (once per provider per minute) when a launch is skipped for backoff.
- `/api/health` gained `provider_queue_backoffs`; the console banner shows a
  "Provider backing off — N consecutive failures · dispatches gated ~Xs
  remaining" card (cache-bust `20261128-provider-backoff-banner`).

### Hub-daemon auto-restart (`control-plane/lib/dispatcher.js`)

`ensureHubDaemon(config)` runs in the periodic recovery sweep (every ~10
ticks): when the warm daemon is preferred and no live daemon is listening on
the socket, it starts one via `scripts/hub-daemon.sh start` (detached,
best-effort) with a 5-minute cooldown, logging `hub_daemon_auto_restart`. A
daemon whose pid is alive but whose socket is missing is reported
(`hub_daemon_socket_missing`), never killed.

### Provider HTTP timeout (`agent-runtime/src/client.js`)

The direct-provider OpenAI client now sets an explicit per-request timeout
(`BIZAGENT_AGENT_HTTP_TIMEOUT_MS`, default 600000 ms) instead of relying on
the SDK default.

## Operator notes

- The EADDRINUSE storm on a dual-supervisor hub is now self-ending: the
  losing starter exits 0 and systemd stops restarting it. No config change is
  required, but running *either* the systemd unit *or* the nohup/cron path —
  not both — remains the clean setup.
- Provider backoffs are visible in the banner and `logs/health.json`; a hub
  gated by provider backoff auto-clears when the backoff expires or a turn on
  that provider succeeds.
- All remediation actions (`control_plane_port_takeover`,
  `control_plane_start_yielded`, `hub_daemon_auto_restart`) are logged to
  `logs/structured.log`.
