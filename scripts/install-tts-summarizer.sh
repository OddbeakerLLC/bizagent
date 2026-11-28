#!/usr/bin/env bash
# install-tts-summarizer.sh — install/start the tts-summarizer sidecar for BizAgent.
#
# Condenses hub reply bodies into exactly two speech-ready sentences for the
# console TTS speak path (the control plane proxies POST /api/tts/summarize to
# it). One daemon per host on 127.0.0.1:9203 — loopback-only by design: the
# control plane proxies it, the browser never talks to :9203 directly. Safe to
# re-run. Never clobbers an existing BIZAGENT_TTS_SUMMARIZER_URL in hub
# .bizagent/env, and never overwrites an existing sidecar config file.
#
# Credential mode is always "hub" (operator decision 2026-11-28): the sidecar
# reuses the hub's own API key — no per-summarizer key. The hub environment
# (.bizagent/env) is passed through to the daemon (systemd EnvironmentFile /
# targeted export in the nohup fallback) so the key resolves automatically.
# The remote backend target (base_url/model) is derived from the hub's own
# provider config (registry.json settings.hub_agent + cli.json).
#
# Usage:
#   scripts/install-tts-summarizer.sh [--hub PATH] [--source PATH|URL]
#       [--no-start] [--no-summarizer] [--yes|-y] [--quiet] [--require]
#
# Env:
#   BIZAGENT_TTS_SUMMARIZER_SOURCE  Clone path or git URL (default: discover /
#                                   HTTPS first)
#   BIZAGENT_TTS_SUMMARIZER_URL     Service base URL (default
#                                   http://127.0.0.1:9203; an existing value in
#                                   .bizagent/env is never overwritten)
#   BIZAGENT_TTS_SUMMARIZER_DIR     Install root (default ~/.bizagent/tts-summarizer)
#   BIZAGENT_TTS_SUMMARIZER_CONFIG  Sidecar config file (default
#                                   ~/.bizagent/tts-summarizer.json)
#   BIZAGENT_SKIP_TTS_SUMMARIZER=1  Exit 0 immediately (installer/upgrade honor this)
#   BIZAGENT_NONINTERACTIVE         Non-empty → no prompts
#   BIZAGENT_TTS_SUMMARIZER_REF     Git ref when cloning (default: main)
#   BIZAGENT_TTS_SUMMARIZER_PYTHON  Python interpreter for the venv (default:
#                                   python3; needs >=3.10)
#
# Exit codes:
#   0  ok (installed, already running, or intentionally skipped)
#   3  soft failure — warned and skipped; callers must NOT print an
#      "installed/finished" ok line (best-effort callers: warn and continue)
#   1  hard failure only when --require is set
set -euo pipefail

HUB=""
SOURCE="${BIZAGENT_TTS_SUMMARIZER_SOURCE:-}"
NO_START=0
NO_SUMMARIZER=0
YES=0
QUIET=0
REQUIRE=0
DEFAULT_SUMMARIZER_PORT="9203"
DEFAULT_SUMMARIZER_BIND="127.0.0.1"
DEFAULT_GIT_HTTPS="https://github.com/OddbeakerLLC/tts-summarizer.git"
DEFAULT_GIT_SSH="ssh://git@github.com/OddbeakerLLC/tts-summarizer.git"
DEFAULT_GIT_SCP="git@github.com:OddbeakerLLC/tts-summarizer.git"
SUMMARIZER_REF="${BIZAGENT_TTS_SUMMARIZER_REF:-main}"
SUMMARIZER_PYTHON="${BIZAGENT_TTS_SUMMARIZER_PYTHON:-python3}"

usage() {
  sed -n '2,32p' "$0" | sed 's/^# \?//'
  exit 2
}

log() { [[ "$QUIET" -eq 1 ]] || printf '%s\n' "$*"; }
ok()  { [[ "$QUIET" -eq 1 ]] || printf '  ✓ %s\n' "$*"; }
note(){ [[ "$QUIET" -eq 1 ]] || printf '  %s\n' "$*"; }
warn(){ printf '  ! %s\n' "$*" >&2; }
die() {
  printf 'install-tts-summarizer: %s\n' "$*" >&2
  exit 1
}
soft_fail() {
  warn "$*"
  if [[ "$REQUIRE" -eq 1 ]]; then
    die "$*"
  fi
  warn "Spoken summaries stay optional — the console falls back to its inline summary. Re-run: scripts/install-tts-summarizer.sh"
  # Exit 3 (not 0): callers can tell a soft-failed step from a real success
  # and must not print an "installed/finished" ok line for it.
  exit 3
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --hub) HUB="${2:-}"; shift 2 ;;
    --source) SOURCE="${2:-}"; shift 2 ;;
    --no-start) NO_START=1; shift ;;
    --no-summarizer) NO_SUMMARIZER=1; shift ;;
    --yes|-y) YES=1; shift ;;
    --quiet) QUIET=1; shift ;;
    --require) REQUIRE=1; shift ;;
    -h|--help) usage ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
done

if [[ -n "${BIZAGENT_SKIP_TTS_SUMMARIZER:-}" || "$NO_SUMMARIZER" -eq 1 ]]; then
  ok "skipping tts-summarizer (BIZAGENT_SKIP_TTS_SUMMARIZER or --no-summarizer)"
  exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "$HUB" ]]; then
  HUB="$(cd "$SCRIPT_DIR/.." && pwd)"
else
  HUB="$(cd "$HUB" && pwd)"
fi

SUMMARIZER_BIND="${BIZAGENT_TTS_SUMMARIZER_BIND:-$DEFAULT_SUMMARIZER_BIND}"
SUMMARIZER_URL="$(printf '%s' "${BIZAGENT_TTS_SUMMARIZER_URL:-http://127.0.0.1:$DEFAULT_SUMMARIZER_PORT}" | sed 's:/*$::')"
SUMMARIZER_DIR="${BIZAGENT_TTS_SUMMARIZER_DIR:-$HOME/.bizagent/tts-summarizer}"
SUMMARIZER_CONFIG_FILE="${BIZAGENT_TTS_SUMMARIZER_CONFIG:-$HOME/.bizagent/tts-summarizer.json}"
ENV_FILE="$HUB/.bizagent/env"
PORT="$DEFAULT_SUMMARIZER_PORT"
if [[ "$SUMMARIZER_URL" =~ :([0-9]+)$ ]]; then
  PORT="${BASH_REMATCH[1]}"
fi

have() { command -v "$1" >/dev/null 2>&1; }

summarizer_health_ok_at() {
  local url="$1" body
  body="$(curl -fsS --max-time 2 "$url/health" 2>/dev/null)" || return 1
  printf '%s' "$body" | grep -q '"ok"[[:space:]]*:[[:space:]]*true' 2>/dev/null
}

summarizer_health_ok() { summarizer_health_ok_at "$SUMMARIZER_URL"; }
summarizer_local_ok() { summarizer_health_ok_at "http://127.0.0.1:$PORT"; }

# --- env helpers (plain KEY=val for loadHubEnv + systemd EnvironmentFile) ---

env_get() {
  local key="$1" file="${2:-$ENV_FILE}"
  [[ -f "$file" ]] || return 1
  # shellcheck disable=SC2002
  cat "$file" 2>/dev/null \
    | grep -E "^(export[[:space:]]+)?${key}=" \
    | tail -n1 \
    | sed -E "s/^(export[[:space:]]+)?${key}=//" \
    | sed -E 's/^["'\'']//; s/["'\'']$//'
}

env_set() {
  local key="$1" val="$2" file="${3:-$ENV_FILE}"
  mkdir -p "$(dirname "$file")"
  touch "$file"
  chmod 600 "$file" 2>/dev/null || true
  local tmp
  tmp="$(mktemp)"
  # Drop prior KEY= and export KEY= lines
  grep -v -E "^(export[[:space:]]+)?${key}=" "$file" >"$tmp" 2>/dev/null || true
  printf '%s=%s\n' "$key" "$val" >>"$tmp"
  mv "$tmp" "$file"
  chmod 600 "$file" 2>/dev/null || true
}

# Record the service URL only when the operator has not set one already.
persist_url() {
  local existing=""
  existing="$(env_get BIZAGENT_TTS_SUMMARIZER_URL 2>/dev/null || true)"
  if [[ -n "$existing" ]]; then
    ok "keeping existing BIZAGENT_TTS_SUMMARIZER_URL=$existing"
    return 0
  fi
  env_set BIZAGENT_TTS_SUMMARIZER_URL "$SUMMARIZER_URL"
  ok "wrote BIZAGENT_TTS_SUMMARIZER_URL=$SUMMARIZER_URL → $ENV_FILE"
}

# --- sidecar config (hub-key credential mode, derived from the hub itself) ---

# True when the hub env file carries at least one provider API key the sidecar
# can resolve in hub credential mode. Names only — values are never printed.
hub_key_present() {
  local key_env="$1" v
  if [[ -n "$key_env" ]] && grep -qE "^(export[[:space:]]+)?${key_env}=.+" "$ENV_FILE" 2>/dev/null; then
    return 0
  fi
  for v in XAI_API_KEY OPENAI_API_KEY ANTHROPIC_API_KEY GEMINI_API_KEY GOOGLE_API_KEY VENICE_API_KEY OLLAMA_API_KEY; do
    grep -qE "^(export[[:space:]]+)?${v}=.+" "$ENV_FILE" 2>/dev/null && return 0
  done
  return 1
}

# Write the sidecar config (backend=remote, credential_mode=hub) derived from
# the hub's own provider config. Never overwrites an existing config file —
# the operator may have customized it. Prints OK / MISSING / EXISTS.
derive_sidecar_config() {
  have python3 || return 1
  python3 - "$HUB" "$SUMMARIZER_CONFIG_FILE" "$PORT" <<'PY'
import json, os, sys
hub, out_path, port = sys.argv[1], sys.argv[2], int(sys.argv[3])

def load(p):
    try:
        with open(p, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {}

registry = load(os.path.join(hub, "registry.json"))
cli = load(os.path.join(hub, "cli.json"))
settings = registry.get("settings") or {}
hub_agent = settings.get("hub_agent") or {}
provider = (os.environ.get("BIZAGENT_HUB_PROVIDER")
            or hub_agent.get("provider") or hub_agent.get("cliName") or "").strip()
model = (os.environ.get("BIZAGENT_HUB_MODEL") or hub_agent.get("model") or "").strip()
defn = cli.get(provider) or {}
base_url = str(defn.get("baseURL") or defn.get("baseUrl") or "").strip().rstrip("/")
key_env = str(defn.get("keyEnv") or "").strip()

if os.path.exists(out_path):
    print("EXISTS")
    sys.exit(0)
if not (provider and model and base_url and key_env):
    print("MISSING")
    sys.exit(0)

cfg = {
    "backend": "remote",
    "remote": {
        "base_url": base_url,
        "model": model,
        "credential_mode": "hub",
        "hub_key_env": key_env,
        "provider_hint": provider,
    },
    "host": "127.0.0.1",
    "port": port,
}
os.makedirs(os.path.dirname(out_path) or ".", exist_ok=True)
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
print("OK")
PY
}

ensure_sidecar_config() {
  if [[ -f "$SUMMARIZER_CONFIG_FILE" ]]; then
    ok "sidecar config already present: $SUMMARIZER_CONFIG_FILE (left untouched)"
    return 0
  fi
  local out=""
  out="$(derive_sidecar_config 2>/dev/null || true)"
  case "$out" in
    OK)
      ok "wrote sidecar config (remote backend, hub credential mode) → $SUMMARIZER_CONFIG_FILE"
      return 0 ;;
    EXISTS)
      ok "sidecar config already present: $SUMMARIZER_CONFIG_FILE (left untouched)"
      return 0 ;;
    *)
      warn "could not derive the sidecar config from the hub provider (registry.json settings.hub_agent + cli.json)"
      warn "set remote.base_url/model in $SUMMARIZER_CONFIG_FILE manually and re-run"
      return 1 ;;
  esac
}

# --- discover / install tree ---

is_summarizer_tree() {
  local d="$1"
  [[ -d "$d" ]] || return 1
  [[ -f "$d/pyproject.toml" ]] || return 1
  grep -q 'tts-summarizer' "$d/pyproject.toml" 2>/dev/null
}

discover_source() {
  local c
  if [[ -n "$SOURCE" ]]; then
    printf '%s\n' "$SOURCE"
    return 0
  fi
  for c in \
    "$SUMMARIZER_DIR" \
    "$HUB/../tts-summarizer" \
    "$HUB/../../dev/tts-summarizer" \
    "$HOME/dev/tts-summarizer" \
    "$HOME/tts-summarizer" \
    "/opt/tts-summarizer"
  do
    if is_summarizer_tree "$c"; then
      (cd "$c" && pwd)
      return 0
    fi
  done
  # HTTPS first (repo is public — works on fresh hosts with no SSH key),
  # then SSH variants for private/enterprise deployments. On total failure,
  # warn() with the real git error (stderr passes through the $(…) subshell).
  if have git; then
    local probe_err=""
    for c in "$DEFAULT_GIT_HTTPS" "$DEFAULT_GIT_SSH" "$DEFAULT_GIT_SCP"; do
      if probe_err="$(git ls-remote --heads "$c" 2>&1)"; then
        printf '%s\n' "$c"
        return 0
      fi
    done
    warn "no default tts-summarizer source reachable — last git error: $(printf '%s' "$probe_err" | tr '\n' ' ' | cut -c1-300)"
  fi
  return 1
}

ensure_python() {
  have "$SUMMARIZER_PYTHON" || soft_fail "$SUMMARIZER_PYTHON required to install tts-summarizer (set BIZAGENT_TTS_SUMMARIZER_PYTHON to override)"
  if ! "$SUMMARIZER_PYTHON" -m venv --help >/dev/null 2>&1; then
    soft_fail "$SUMMARIZER_PYTHON venv module missing (install python3-venv) — cannot install tts-summarizer"
  fi
}

clone_or_link_source() {
  local src="$1"
  if is_summarizer_tree "$src"; then
    if [[ "$(cd "$src" && pwd)" == "$SUMMARIZER_DIR" ]]; then
      ok "using existing tts-summarizer tree at $SUMMARIZER_DIR"
      return 0
    fi
    # Prefer working against the discovered tree directly when writable.
    SUMMARIZER_DIR="$(cd "$src" && pwd)"
    ok "using tts-summarizer source tree: $SUMMARIZER_DIR"
    return 0
  fi

  # Git URL → clone into SUMMARIZER_DIR
  mkdir -p "$(dirname "$SUMMARIZER_DIR")"
  if [[ -d "$SUMMARIZER_DIR/.git" ]] && is_summarizer_tree "$SUMMARIZER_DIR"; then
    ok "tts-summarizer already cloned at $SUMMARIZER_DIR"
    # best-effort fetch
    git -C "$SUMMARIZER_DIR" fetch --quiet origin 2>/dev/null || true
    git -C "$SUMMARIZER_DIR" checkout --quiet "$SUMMARIZER_REF" 2>/dev/null \
      || git -C "$SUMMARIZER_DIR" checkout --quiet main 2>/dev/null \
      || git -C "$SUMMARIZER_DIR" checkout --quiet master 2>/dev/null \
      || true
    return 0
  fi
  if [[ -e "$SUMMARIZER_DIR" && ! -d "$SUMMARIZER_DIR/.git" ]]; then
    soft_fail "tts-summarizer install path exists but is not a git checkout: $SUMMARIZER_DIR (set BIZAGENT_TTS_SUMMARIZER_DIR or BIZAGENT_TTS_SUMMARIZER_SOURCE)"
  fi
  note "cloning tts-summarizer → $SUMMARIZER_DIR ..."
  local clone_err=""
  if ! clone_err="$(git clone --quiet --branch "$SUMMARIZER_REF" -- "$src" "$SUMMARIZER_DIR" 2>&1)"; then
    rm -rf "$SUMMARIZER_DIR" 2>/dev/null || true
    if ! clone_err="$(git clone --quiet -- "$src" "$SUMMARIZER_DIR" 2>&1)"; then
      rm -rf "$SUMMARIZER_DIR" 2>/dev/null || true
      clone_err="$(printf '%s' "$clone_err" | tr '\n' ' ' | cut -c1-300)"
      soft_fail "failed to clone tts-summarizer from $src (need access to OddbeakerLLC/tts-summarizer or a local BIZAGENT_TTS_SUMMARIZER_SOURCE)${clone_err:+ — git said: $clone_err}"
    fi
  fi
  ok "cloned tts-summarizer"
}

pip_install_runtime() {
  local venv="$SUMMARIZER_DIR/.venv"
  note "creating venv + installing tts-summarizer (fastapi/uvicorn/httpx)..."
  if [[ ! -x "$venv/bin/python" ]]; then
    "$SUMMARIZER_PYTHON" -m venv "$venv" || soft_fail "$SUMMARIZER_PYTHON -m venv failed in $SUMMARIZER_DIR"
  fi
  # shellcheck disable=SC1091
  # Upgrade pip quietly; tolerate failure
  "$venv/bin/pip" install --upgrade pip setuptools wheel >/dev/null 2>&1 || true

  if ! "$venv/bin/pip" install --quiet -e "$SUMMARIZER_DIR"; then
    soft_fail "pip install tts-summarizer failed (network or build tools missing)"
  fi

  if [[ ! -x "$venv/bin/tts-summarizer" ]]; then
    soft_fail "tts-summarizer entrypoint missing after pip install"
  fi
  ok "tts-summarizer package installed ($venv)"
}

# Export the hub credential for the nohup fallback (systemd uses
# EnvironmentFile instead). Only the variable NAME is read from the config;
# the value moves env-file → process env without ever being printed.
config_hub_key_env() {
  python3 - "$SUMMARIZER_CONFIG_FILE" <<'PY' 2>/dev/null || true
import json, sys
try:
    cfg = json.load(open(sys.argv[1], encoding="utf-8"))
    print((cfg.get("remote") or {}).get("hub_key_env") or "")
except Exception:
    print("")
PY
}

export_hub_key_for_nohup() {
  local key_env="" key_val=""
  key_env="$(config_hub_key_env)"
  [[ -n "$key_env" ]] || return 0
  key_val="$(env_get "$key_env" 2>/dev/null || true)"
  if [[ -n "$key_val" ]]; then
    # shellcheck disable=SC2086
    export "${key_env}=${key_val}"
    ok "hub credential exported for the sidecar ($key_env)"
  fi
}

write_user_unit() {
  local venv="$SUMMARIZER_DIR/.venv"
  local unitdir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  local unit="$unitdir/tts-summarizer.service"
  mkdir -p "$unitdir"

  cat >"$unit" <<EOF
[Unit]
Description=tts-summarizer (two-sentence spoken summaries) — BizAgent shared
After=network.target
# Do not fight another host product already bound to :$PORT

[Service]
Type=simple
WorkingDirectory=$SUMMARIZER_DIR
ExecStart=$venv/bin/tts-summarizer
Restart=on-failure
RestartSec=5
Environment=HOME=$HOME
Environment=PATH=$venv/bin:/usr/local/bin:/usr/bin:/bin
Environment=PYTHONUNBUFFERED=1
Environment=LANG=C.UTF-8
Environment=TTS_SUMMARIZER_CONFIG=$SUMMARIZER_CONFIG_FILE
# Hub-key credential mode: the sidecar reuses the hub's own API key from the
# hub environment (VENICE_API_KEY / OPENAI_API_KEY / ... — no separate key).
EnvironmentFile=$ENV_FILE

[Install]
WantedBy=default.target
EOF
  ok "wrote user unit $unit"

  # Try enable --now when user bus is available
  if have systemctl && [[ -n "${XDG_RUNTIME_DIR:-}" || -S "/run/user/$(id -u)/bus" ]]; then
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
    systemctl --user daemon-reload 2>/dev/null || true
    if systemctl --user enable --now tts-summarizer.service 2>/dev/null; then
      ok "systemctl --user enable --now tts-summarizer.service"
      return 0
    fi
    warn "systemctl --user start failed — will try foreground nohup fallback"
  else
    note "no user systemd bus — using nohup fallback for tts-summarizer"
  fi
  return 1
}

start_daemon_nohup() {
  local venv="$SUMMARIZER_DIR/.venv"
  local logdir="$HOME/.bizagent/logs"
  local pidfile="$HOME/.bizagent/tts-summarizer.pid"
  local logfile="$logdir/tts-summarizer.log"
  mkdir -p "$logdir"
  if [[ -f "$pidfile" ]]; then
    local old
    old="$(cat "$pidfile" 2>/dev/null || true)"
    if [[ -n "$old" ]] && kill -0 "$old" 2>/dev/null; then
      ok "tts-summarizer already running (pid $old)"
      return 0
    fi
  fi
  export_hub_key_for_nohup
  note "starting tts-summarizer on $SUMMARIZER_BIND:$PORT (nohup)..."
  TTS_SUMMARIZER_CONFIG="$SUMMARIZER_CONFIG_FILE" \
    nohup "$venv/bin/tts-summarizer" \
    >>"$logfile" 2>&1 &
  echo $! >"$pidfile"
  ok "started pid $(cat "$pidfile") — log $logfile"
}

wait_health() {
  local i=0
  while (( i < 30 )); do
    if summarizer_health_ok || summarizer_local_ok; then
      ok "tts-summarizer healthy at http://127.0.0.1:$PORT/health"
      return 0
    fi
    sleep 1
    i=$((i + 1))
  done
  warn "tts-summarizer did not become healthy within 30s"
  note "check: curl -sS http://127.0.0.1:$PORT/health and tail -5 $HOME/.bizagent/logs/tts-summarizer.log"
  return 1
}

port_in_use() {
  if have ss; then
    ss -ltn 2>/dev/null | grep -qE ":${PORT}\s" && return 0
  fi
  if (echo >/dev/tcp/127.0.0.1/"$PORT") 2>/dev/null; then
    return 0
  fi
  return 1
}

start_service() {
  [[ "$NO_START" -eq 1 ]] && { note "--no-start: not launching daemon"; return 0; }

  if summarizer_health_ok || summarizer_local_ok; then
    ok "tts-summarizer already running"
    return 0
  fi

  if port_in_use && ! summarizer_health_ok; then
    warn "port $PORT is in use but /health failed — not starting a second daemon"
    note "fix the listener or set BIZAGENT_TTS_SUMMARIZER_URL to the correct base URL"
    return 1
  fi

  if ! write_user_unit; then
    start_daemon_nohup || return 1
  fi
  wait_health || true
}

# --- main flow ---

main() {
  log "install-tts-summarizer: hub=$HUB"
  log "install-tts-summarizer: url=$SUMMARIZER_URL dir=$SUMMARIZER_DIR"

  # Already up (upgrade / re-run path): make sure the URL is recorded and the
  # config exists (fresh operator setups that pre-started the daemon).
  if summarizer_health_ok || summarizer_local_ok; then
    ok "tts-summarizer already running"
    ensure_sidecar_config || true
    persist_url
    exit 0
  fi

  ensure_python

  local src=""
  if ! src="$(discover_source)"; then
    soft_fail "could not find tts-summarizer source (set BIZAGENT_TTS_SUMMARIZER_SOURCE to a local checkout or git URL with access)"
  fi
  note "source: $src"
  clone_or_link_source "$src"
  pip_install_runtime
  ensure_sidecar_config || soft_fail "sidecar config missing — cannot start tts-summarizer in hub credential mode"
  if ! hub_key_present "$(config_hub_key_env)"; then
    warn "no hub API key found in $ENV_FILE — the sidecar (hub credential mode) will fail to start until the hub env carries one"
    note "the console falls back to its inline spoken summary meanwhile"
  fi
  start_service

  persist_url

  if summarizer_health_ok || summarizer_local_ok; then
    ok "tts-summarizer ready"
    note "verify: curl -sS http://127.0.0.1:$PORT/health"
  else
    warn "install finished but service not healthy yet — the console falls back to its inline spoken summary until it is"
    note "manual start: cd $SUMMARIZER_DIR && TTS_SUMMARIZER_CONFIG=$SUMMARIZER_CONFIG_FILE $SUMMARIZER_DIR/.venv/bin/tts-summarizer"
  fi
}

main "$@"