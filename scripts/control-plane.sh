#!/usr/bin/env bash
# control-plane.sh — start/stop/status/restart the BizAgent control plane.
#
# Discovers the live process by PID file, /proc cmdline scan, and (when
# present) the systemd user unit for this hub. status/stop/restart work
# whether the server was started by this script, systemd, or a bare node
# invoke — no manual PID hunting after restart.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HUB="${BIZAGENT_HUB:-$ROOT}"

# Load environment from .bizagent/env (preferred) or shell profile.
# This ensures XAI_API_KEY and BIZAGENT_* variables are available.
load_env() {
  if [ -f "$HUB/.bizagent/env" ]; then
    # Export assignments so KEY=val lines (e.g. BIZAGENT_TTS_VOICE) reach the node child.
    # Matches dispatcher / agent launch (set -a; . env).
    set -a
    # shellcheck disable=SC1091
    . "$HUB/.bizagent/env" 2>/dev/null || true
    set +a
    echo "Loaded environment from $HUB/.bizagent/env"
  elif [ -f "$HOME/.bashrc" ]; then
    # shellcheck disable=SC1091
    . "$HOME/.bashrc" 2>/dev/null || true
  elif [ -f "$HOME/.profile" ]; then
    # shellcheck disable=SC1091
    . "$HOME/.profile" 2>/dev/null || true
  fi
}

usage() {
  echo "usage: scripts/control-plane.sh {start|stop|status|restart} [hub-path]" >&2
  exit 2
}

normalize_path() {
  local p="$1"
  if [ -d "$p" ]; then
    (cd "$p" && pwd -P)
    return
  fi
  printf '%s\n' "$p"
}

hub_arg="${2:-}"
[ -z "$hub_arg" ] || HUB="$(cd "$hub_arg" && pwd)"
HUB="$(normalize_path "$HUB")"

PID_FILE="$HUB/.bizagent/control-plane.pid"
LOG_FILE="$HUB/logs/control-plane-server.log"
UNITDIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

# llmapi (LLM provider REST API) is managed alongside the control plane:
# start starts it, stop stops it, restart restarts both. Best-effort: a
# llmapi start failure never prevents the control plane from running — but
# it is printed loudly, because with BIZAGENT_LLMAPI_URL configured every
# agent LLM call 502s until llmapi is up.
start_llmapi_best_effort() {
  if [ -x "$ROOT/scripts/llmapi.sh" ] && [ -f "$ROOT/llmapi.js" ]; then
    local out
    if out="$("$ROOT/scripts/llmapi.sh" start "$HUB" 2>&1)"; then
      [ -n "$out" ] && echo "$out"
    else
      echo "llmapi start FAILED — agent LLM calls will fail (502 llmapi unreachable) until it is up:" >&2
      [ -n "$out" ] && echo "$out" >&2
      echo "  log: $HUB/logs/llmapi.log · retry: scripts/llmapi.sh start \"$HUB\"" >&2
    fi
  fi
}

stop_llmapi_best_effort() {
  if [ -x "$ROOT/scripts/llmapi.sh" ]; then
    "$ROOT/scripts/llmapi.sh" stop "$HUB" 2>/dev/null || true
  fi
}

# --- discovery -------------------------------------------------------------

find_pids() {
  local dir pid hub_val hub_norm i has_serve
  local proc_cwd proc_hub proc_hub_norm
  local -a args
  for dir in /proc/[0-9]*; do
    pid="${dir#/proc/}"
    [ -r "$dir/cmdline" ] || continue
    args=()
    while IFS= read -r -d '' arg; do
      args+=("$arg")
    done < "$dir/cmdline" 2>/dev/null || true
    [ "${#args[@]}" -gt 0 ] || continue

    local is_cp=0
    for arg in "${args[@]}"; do
      case "$arg" in
        *bizagent-control-plane.js) is_cp=1; break ;;
      esac
    done
    [ "$is_cp" -eq 1 ] || continue

    has_serve=0
    hub_val=""
    for ((i = 0; i < ${#args[@]}; i++)); do
      if [ "${args[i]}" = "serve" ]; then
        has_serve=1
      fi
      if [ "${args[i]}" = "--hub" ] && [ $((i + 1)) -lt ${#args[@]} ]; then
        hub_val="${args[i + 1]}"
      fi
    done
    [ "$has_serve" -eq 1 ] || continue

    hub_norm=""
    if [ -n "$hub_val" ]; then
      hub_norm="$(normalize_path "$hub_val" 2>/dev/null || printf '%s\n' "$hub_val")"
      if [ "$hub_norm" = "$HUB" ] || [ "$hub_val" = "$HUB" ]; then
        printf '%s\n' "$pid"
        continue
      fi
    else
      # Started without --hub (BIZAGENT_HUB env or default root): match by
      # process cwd or environment so stop/status/restart cannot miss it and
      # leave an old-code control plane running through an upgrade.
      proc_cwd="$(readlink "/proc/$pid/cwd" 2>/dev/null || true)"
      proc_hub="$(tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null \
        | sed -n 's/^BIZAGENT_HUB=//p' | head -n 1)"
      proc_hub_norm=""
      [ -z "$proc_hub" ] || proc_hub_norm="$(normalize_path "$proc_hub" 2>/dev/null || printf '%s\n' "$proc_hub")"
      if [ "$proc_cwd" = "$HUB" ] || [ "$proc_hub" = "$HUB" ] || [ "$proc_hub_norm" = "$HUB" ]; then
        printf '%s\n' "$pid"
      fi
    fi
  done
}

find_systemd_unit() {
  local f
  [ -d "$UNITDIR" ] || return 1
  shopt -s nullglob
  for f in "$UNITDIR"/bizagent-control-plane-*.service; do
    if grep -Fq -- "$HUB" "$f" 2>/dev/null; then
      basename "$f"
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

systemd_active() {
  local unit="${1:-}"
  [ -n "$unit" ] || return 1
  systemctl --user is-active --quiet "$unit" 2>/dev/null
}

write_pid_file() {
  local pid="${1:-}"
  [ -n "$pid" ] || return 0
  mkdir -p "$(dirname "$PID_FILE")"
  printf '%s\n' "$pid" > "$PID_FILE"
}

primary_pid() {
  local pids file_pid
  pids="$(find_pids | sort -n -u || true)"
  if [ -f "$PID_FILE" ]; then
    file_pid="$(tr -d ' \n\r\t' < "$PID_FILE" 2>/dev/null || true)"
    if [ -n "$file_pid" ] && printf '%s\n' "$pids" | grep -qx "$file_pid"; then
      printf '%s\n' "$file_pid"
      return 0
    fi
  fi
  if [ -n "$pids" ]; then
    printf '%s\n' "$pids" | head -n 1
    return 0
  fi
  return 1
}

is_running() {
  primary_pid >/dev/null 2>&1
}

describe_running() {
  local pid unit via
  pid="$(primary_pid 2>/dev/null || true)"
  unit="$(find_systemd_unit 2>/dev/null || true)"
  via="process"
  if [ -n "$unit" ] && systemd_active "$unit"; then
    via="systemd:$unit"
  fi
  if [ -n "$pid" ]; then
    write_pid_file "$pid"
    echo "bizagent-control-plane running: pid $pid ($via)"
    return 0
  fi
  echo "bizagent-control-plane is not running"
  return 1
}

# --- actions ---------------------------------------------------------------

start_server() {
  local pid unit
  # llmapi first (idempotent) so live dispatch has the API as soon as the
  # control plane is up — including when the control plane is already running.
  start_llmapi_best_effort
  if pid="$(primary_pid 2>/dev/null)"; then
    write_pid_file "$pid"
    echo "bizagent-control-plane already running: pid $pid"
    return 0
  fi

  load_env

  REQUIRE_NODE="$ROOT/scripts/lib/require-node.sh"
  if [[ -f "$REQUIRE_NODE" ]]; then
    # shellcheck disable=SC1090
    source "$REQUIRE_NODE"
    bizagent_require_node || {
      echo "bizagent-control-plane: Node.js v${BIZAGENT_MIN_NODE_MAJOR:-22}+ required" >&2
      exit 1
    }
  else
    command -v node >/dev/null 2>&1 || {
      echo "node is required to start the BizAgent control plane" >&2
      exit 1
    }
  fi
  mkdir -p "$(dirname "$PID_FILE")" "$(dirname "$LOG_FILE")"

  start_hub_daemon_best_effort() {
    if [ -x "$ROOT/scripts/hub-daemon.sh" ]; then
      # Scope the daemon to THIS hub: hub-daemon.sh falls back to BIZAGENT_HUB
      # (which may point at another hub on this machine) or its own repo root.
      BIZAGENT_HUB="$HUB" "$ROOT/scripts/hub-daemon.sh" start 2>/dev/null \
        || echo "hub-daemon start skipped (cold launch still works)"
    fi
  }
  # Port the child will bind: BIZAGENT_PORT (env / .bizagent/env) wins, then
  # registry.json settings.control_plane.port, then the 8787 default — same
  # resolution order as control-plane/lib/config.js.
  cp_port() {
    if [ -n "${BIZAGENT_PORT:-}" ]; then
      printf '%s\n' "$BIZAGENT_PORT"
      return
    fi
    if [ -f "$HUB/registry.json" ] && command -v node >/dev/null 2>&1; then
      node -e "try{const r=JSON.parse(require('fs').readFileSync(process.argv[1],'utf8'));const p=r&&r.settings&&r.settings.control_plane&&r.settings.control_plane.port;if(p)console.log(p)}catch(_e){}" "$HUB/registry.json" 2>/dev/null || true
    fi
  }

  # Snapshot the log length so the failure report below only shows lines the
  # dying child actually wrote — a stale tail from an earlier run read as
  # "nothing new appended" and sent operators hunting in the wrong place.
  local log_start=0
  if [ -f "$LOG_FILE" ]; then
    log_start="$(wc -l < "$LOG_FILE" 2>/dev/null || echo 0)"
    log_start="$(printf '%s' "$log_start" | tr -d '[:space:]')"
    case "$log_start" in ''|*[!0-9]*) log_start=0 ;; esac
  fi

  # Readiness wait — replaces the old 0.2s kill -0 probe, which reported
  # "started" for children that died a beat later and "failed to start; see
  # log" for children that died before the log got anything. Poll up to ~6s:
  # done = child alive AND its port accepting TCP; child death = print the
  # log lines it wrote so the real error is visible immediately.
  report_start_failure() {
    rm -f "$PID_FILE"
    echo "bizagent-control-plane failed to start (pid $1 exited during startup); new log lines in $LOG_FILE:" >&2
    if [ -f "$LOG_FILE" ] && [ "$(wc -l < "$LOG_FILE" 2>/dev/null || echo 0)" -gt "$log_start" ]; then
      tail -n "+$((log_start + 1))" "$LOG_FILE" | sed 's/^/  | /' >&2
    else
      echo "  | (nothing was appended — run this in the foreground to see the error:" >&2
      echo "  |   node $ROOT/scripts/bizagent-control-plane.js serve --hub $HUB )" >&2
    fi
    if [ -n "${started_via_systemd:-}" ]; then
      echo "  note: systemd unit $started_via_systemd may restart the service — check: systemctl --user status $started_via_systemd" >&2
    fi
  }

  local i port ready=0 port_was_up=0 new_pid started_via_systemd=""
  port="$(cp_port | tail -n 1)"
  port="${port:-8787}"
  # If the port already accepts connections we cannot use it as a readiness
  # signal (a foreign listener would answer for our dying child) — fall back
  # to pure child-liveness polling for the window.
  if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
    port_was_up=1
  fi

  unit="$(find_systemd_unit 2>/dev/null || true)"
  if [ -n "$unit" ] && command -v systemctl >/dev/null 2>&1; then
    if systemctl --user start "$unit" 2>/dev/null; then
      for i in 1 2 3 4 5 6 7 8 9 10; do
        if pid="$(primary_pid 2>/dev/null)"; then
          write_pid_file "$pid"
          started_via_systemd="$unit"
          break
        fi
        sleep 0.2
      done
      if [ -z "$started_via_systemd" ]; then
        echo "bizagent-control-plane: systemctl start $unit returned but process not found yet" >&2
        echo "  check: systemctl --user status $unit" >&2
        return 1
      fi
      # systemd returning only proves the unit forked a process — the child
      # can still die right after (EADDRINUSE against a foreign squatter, a
      # config error). Fall through to the shared readiness verification so
      # start never exits 0 for a control plane that is already dead.
    fi
  fi

  if [ -z "$started_via_systemd" ]; then
    nohup node "$ROOT/scripts/bizagent-control-plane.js" serve --hub "$HUB" >>"$LOG_FILE" 2>&1 &
    pid=$!
    write_pid_file "$pid"
  fi

  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
    if ! kill -0 "$pid" 2>/dev/null; then
      # Under systemd a dead child may already have been restarted — adopt
      # the live replacement and keep verifying instead of failing on the
      # corpse of the pid we happened to observe first.
      if [ -n "$started_via_systemd" ] && new_pid="$(primary_pid 2>/dev/null)" && kill -0 "$new_pid" 2>/dev/null; then
        pid="$new_pid"
        write_pid_file "$pid"
        continue
      fi
      report_start_failure "$pid"
      return 1
    fi
    if [ "$port_was_up" -eq 0 ] && (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      # Port just came up while our child is alive — likely our listener.
      # Give a late crash (e.g. EADDRINUSE racing another starter) one beat
      # to surface before declaring success.
      sleep 0.5
      if ! kill -0 "$pid" 2>/dev/null; then
        report_start_failure "$pid"
        return 1
      fi
      ready=1
      break
    fi
    sleep 0.2
  done
  local start_rc=0
  if [ "$ready" -eq 1 ]; then
    if [ -n "$started_via_systemd" ]; then
      echo "bizagent-control-plane started via systemd ($started_via_systemd): pid $pid, port $port, log $LOG_FILE"
    else
      echo "bizagent-control-plane started: pid $pid, port $port, log $LOG_FILE"
    fi
  elif [ "$port_was_up" -eq 1 ]; then
    # The port answered before start, so it could never serve as a readiness
    # signal — give the child one final beat before claiming success: a child
    # that died anyway (foreign squatter, late config error) must produce the
    # failure report + log tail, never a success line.
    sleep 1
    if ! kill -0 "$pid" 2>/dev/null; then
      report_start_failure "$pid"
      return 1
    fi
    echo "bizagent-control-plane started: pid $pid (port $port was already in use before start — if this pid exits later, check $LOG_FILE)"
  else
    echo "bizagent-control-plane FAILED to start: pid $pid alive but port $port not accepting after ~6s — check $LOG_FILE" >&2
    if [ -n "$started_via_systemd" ]; then
      echo "  unit: systemctl --user status $started_via_systemd" >&2
    fi
    start_rc=1
  fi
  start_hub_daemon_best_effort
  return "$start_rc"
}

stop_server() {
  local pid unit pids
  unit="$(find_systemd_unit 2>/dev/null || true)"

  if [ -n "$unit" ] && systemd_active "$unit"; then
    systemctl --user stop "$unit" 2>/dev/null || true
    pids="$(find_pids | sort -n -u || true)"
    if [ -n "$pids" ]; then
      kill $pids 2>/dev/null || true
      sleep 0.3
      pids="$(find_pids | sort -n -u || true)"
      if [ -n "$pids" ]; then
        kill -9 $pids 2>/dev/null || true
      fi
    fi
    rm -f "$PID_FILE"
    if [ -x "$ROOT/scripts/hub-daemon.sh" ]; then
      BIZAGENT_HUB="$HUB" "$ROOT/scripts/hub-daemon.sh" stop 2>/dev/null || true
    fi
    stop_llmapi_best_effort
    echo "bizagent-control-plane stopped via systemd ($unit)"
    return 0
  fi

  pids="$(find_pids | sort -n -u || true)"
  if [ -z "$pids" ]; then
    rm -f "$PID_FILE"
    echo "bizagent-control-plane is not running"
    return 0
  fi

  local stopped="$pids"
  kill $pids 2>/dev/null || true
  sleep 0.3
  pids="$(find_pids | sort -n -u || true)"
  if [ -n "$pids" ]; then
    kill -9 $pids 2>/dev/null || true
  fi
  rm -f "$PID_FILE"
  echo "bizagent-control-plane stopped: pid(s) $(printf '%s' "$stopped" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"

  if [ -x "$ROOT/scripts/hub-daemon.sh" ]; then
    BIZAGENT_HUB="$HUB" "$ROOT/scripts/hub-daemon.sh" stop 2>/dev/null || true
  fi
  stop_llmapi_best_effort
  return 0
}

case "${1:-}" in
  start) start_server ;;
  stop) stop_server ;;
  status)
    if describe_running; then
      # Informational: llmapi runs alongside the control plane.
      if [ -x "$ROOT/scripts/llmapi.sh" ]; then
        "$ROOT/scripts/llmapi.sh" status "$HUB" 2>/dev/null || true
      fi
      exit 0
    fi
    rm -f "$PID_FILE"
    # Non-zero when not running so scripts (upgrade/factory-reset verification)
    # can tell "down" from "running" without parsing output.
    exit 1
    ;;
  restart)
    stop_server
    start_server
    ;;
  *) usage ;;
esac
