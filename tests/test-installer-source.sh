#!/usr/bin/env bash
# test-installer-source.sh
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fail() { echo "  FAIL: $1"; exit 1; }

grep -q 'BIZAGENT_SOURCE=' "$ROOT/install.sh" \
  || fail "installer does not expose BIZAGENT_SOURCE"
grep -q 'https://github.com/OddbeakerLLC/bizagent.git' "$ROOT/install.sh" \
  || fail "installer default source is not the public GitHub repo"
grep -q 'validate_source' "$ROOT/install.sh" \
  || fail "installer does not validate BIZAGENT_SOURCE shape"
grep -q 'git clone --quiet -- "$BIZAGENT_SOURCE" "$INSTALL_DIR"' "$ROOT/install.sh" \
  || fail "installer clone step does not protect option-like sources with --"
grep -q 'BIZAGENT_SOURCE_EXPLICIT' "$ROOT/install.sh" \
  || fail "installer does not track explicit source overrides"
grep -q 'BIZAGENT_SOURCE is set' "$ROOT/install.sh" \
  || fail "installer does not prevent stale clone reuse when source is overridden"
if grep -q 'from \$BIZAGENT_SOURCE' "$ROOT/install.sh"; then
  fail "installer prints the raw source URL"
fi
grep -q "BIZAGENT_SOURCE" "$ROOT/README.md" \
  || fail "README does not document the source override"
grep -q "BIZAGENT_DIR" "$ROOT/README.md" \
  || fail "README does not document the BIZAGENT_DIR install-dir override"
grep -q "staging" "$ROOT/README.md" \
  || fail "README does not include a staging-source section"

# Bug fixes: DEFAULT_DIR, clone cleanup, and clone detection marker
grep -q 'DEFAULT_DIR="\$HOME/bizagent"' "$ROOT/install.sh" \
  || fail "installer DEFAULT_DIR does not use \$HOME (must not use \$PWD)"
grep -q 'rm -rf "\$INSTALL_DIR"' "$ROOT/install.sh" \
  || fail "installer clone_repo does not clean up partial directory on failure"
grep -q 'AGENT\.md' "$ROOT/install.sh" \
  || fail "installer clone detection does not use AGENT.md as stable marker"
grep -q 'grep -qi "bizagent"' "$ROOT/install.sh" \
  || fail "installer clone detection does not verify AGENT.md is a bizagent clone (not just any AGENT.md)"
grep -q 'pkill -f "bizagent-control-plane"' "$ROOT/install.sh" \
  || fail "installer choose_dir does not kill stale control plane before clearing install dir"
grep -q 'pgrep -f "bizagent-control-plane"' "$ROOT/install.sh" \
  || fail "installer choose_dir does not check for running control plane"
grep -q "pkill -f bizagent-control-plane" "$ROOT/install.sh" \
  || fail "installer fallback die message does not hint at control-plane kill"
grep -q "rm -rf '\\\$INSTALL_DIR'" "$ROOT/install.sh" \
  || fail "installer die message does not single-quote path in suggested rm command (space-in-path safety)"

# Operator registry.json must not be the public tracked source of truth.
grep -qE '^registry\.json$' "$ROOT/.gitignore" \
  || fail ".gitignore must ignore operator registry.json"
! git -C "$ROOT" ls-files --error-unmatch registry.json >/dev/null 2>&1 \
  || fail "registry.json is still tracked — remove it from the public repo index"
grep -q 'write_registry_seed' "$ROOT/install.sh" \
  || fail "install.sh missing write_registry_seed (empty products seed)"

grep -q 'detach_framework_remote\|detach-framework-remote' "$ROOT/install.sh" \
  || fail "install.sh missing detach public framework remote step"
grep -q 'write_cli_json' "$ROOT/install.sh" \
  || fail "install.sh missing write_cli_json (seed cli.json + ensure selected CLI)"
grep -q 'hub_agent.provider\|hub_agent\["provider"\]\|provider' "$ROOT/install.sh" \
  || fail "install.sh does not set registry hub_agent.provider"
grep -q 'select_default_provider\|bizagent-agent' "$ROOT/install.sh" \
  || fail "install.sh does not use bizagent-agent / select_default_provider"
grep -q 'cli.json has provider\|_runtime' "$ROOT/install.sh" \
  || fail "install.sh does not seed provider catalog"
# New installs must not treat .cli as the live flag source.
! grep -q 'CLI config written (.cli)' "$ROOT/install.sh" \
  || fail "install.sh still writes .cli as primary CLI config"

# API key prompt → .bizagent/env (hub turns need provider keys; bare CLI select is not enough)
grep -q 'prompt_api_key' "$ROOT/install.sh" \
  || fail "install.sh missing prompt_api_key"
grep -q 'write_env_file' "$ROOT/install.sh" \
  || fail "install.sh missing write_env_file"
grep -q 'api_key_var_for_cli' "$ROOT/install.sh" \
  || fail "install.sh missing api_key_var_for_cli"
grep -q 'XAI_API_KEY' "$ROOT/install.sh" \
  || fail "install.sh does not map grok → XAI_API_KEY"
grep -q 'ANTHROPIC_API_KEY' "$ROOT/install.sh" \
  || fail "install.sh does not map claude → ANTHROPIC_API_KEY"
grep -q 'BIZAGENT_API_KEY' "$ROOT/install.sh" \
  || fail "install.sh missing non-interactive BIZAGENT_API_KEY support"
# API key is required (non-empty) at the CLI-choice step, with a clear warning.
grep -q 'incorrectly entered API key will prevent completing the installation' "$ROOT/install.sh" \
  || fail "install.sh does not warn about an incorrect API key"
grep -q '\[\[ -z "\$key" \]\]' "$ROOT/install.sh" \
  || fail "install.sh does not require a non-empty API key"
grep -q 'incorrectly entered API key will prevent completing the installation' "$ROOT/install/install.sh" \
  || fail "install/install.sh does not warn about an incorrect API key"
grep -q '\[\[ -z "\$typed_key" \]\]' "$ROOT/install/install.sh" \
  || fail "install/install.sh does not require a non-empty API key"
# API key is validated with a tiny 'hello' prompt before proceeding (re-prompt on failure).
grep -q 'validate_api_key' "$ROOT/install.sh" \
  || fail "install.sh missing API key validation helper"
grep -q 'chat/completions' "$ROOT/install.sh" \
  || fail "install.sh validation does not send a hello prompt to the LLM"
grep -q 'rejected by' "$ROOT/install.sh" \
  || fail "install.sh does not act on a failed API key validation"
grep -q 'validate_api_key' "$ROOT/install/install.sh" \
  || fail "install/install.sh missing API key validation helper"
grep -q 'chat/completions' "$ROOT/install/install.sh" \
  || fail "install/install.sh validation does not send a hello prompt to the LLM"
grep -q 'rejected by' "$ROOT/install/install.sh" \
  || fail "install/install.sh does not act on a failed API key validation"
grep -qE 'api_key_var_for_provider|api_key_var_for_cli' "$ROOT/install/install.sh" \
  || fail "install/install.sh missing API key → .bizagent/env step"
grep -q 'seed-first-run\|check-hub-ready' "$ROOT/install/install.sh" \
  || fail "install/install.sh missing first-run readiness / seed"
grep -q 'seed-first-run' "$ROOT/install.sh" \
  || fail "root install.sh missing seed-first-run handoff"
[ -x "$ROOT/scripts/seed-first-run.sh" ] \
  || fail "scripts/seed-first-run.sh missing or not executable"
grep -q '\.bizagent/env' "$ROOT/install/install.sh" \
  || fail "install/install.sh does not write .bizagent/env"
grep -qE 'bizagent-agent|LLM provider|check-hub-ready' "$ROOT/README.md" \
  || fail "README does not document installer API key prompt"


# LLM provider choice during install (root install.sh + install/install.sh)
grep -q 'Choose an LLM provider' "$ROOT/install.sh" \
  || fail "install.sh does not prompt the user to choose an LLM provider"
grep -q 'Choose an LLM provider' "$ROOT/install/install.sh" \
  || fail "install/install.sh does not prompt the user to choose an LLM provider"
grep -q 'BIZAGENT_PROVIDER' "$ROOT/install/install.sh" \
  || fail "install/install.sh does not respect BIZAGENT_PROVIDER override"


echo "  ok: installer source override"

# oddbeaker-tts dependency + voice prompt (console TTS)
grep -q 'ensure_oddbeaker_tts' "$ROOT/install.sh" \
  || fail "install.sh missing ensure_oddbeaker_tts"
grep -q 'install-oddbeaker-tts' "$ROOT/install.sh" \
  || fail "install.sh does not call install-oddbeaker-tts"
[ -x "$ROOT/scripts/install-oddbeaker-tts.sh" ] \
  || fail "scripts/install-oddbeaker-tts.sh missing or not executable"
bash -n "$ROOT/scripts/install-oddbeaker-tts.sh" \
  || fail "install-oddbeaker-tts.sh bash -n failed"
grep -q 'BIZAGENT_TTS_VOICE' "$ROOT/scripts/install-oddbeaker-tts.sh" \
  || fail "install-oddbeaker-tts.sh does not persist BIZAGENT_TTS_VOICE"
grep -q 'BIZAGENT_SKIP_TTS' "$ROOT/install.sh" \
  || fail "install.sh missing BIZAGENT_SKIP_TTS"
grep -q 'BIZAGENT_TTS_VOICE' "$ROOT/.bizagent/env.example" \
  || fail "env.example missing BIZAGENT_TTS_VOICE"
grep -q 'install-oddbeaker-tts' "$ROOT/README.md" \
  || fail "README missing install-oddbeaker-tts docs"

# TTS URL must default to the host's LAN IP, not localhost (operator report
# 2026-11-13: localhost URLs are useless to phones/other hosts).
grep -q 'detect_lan_ip' "$ROOT/scripts/install-oddbeaker-tts.sh" \
  || fail "install-oddbeaker-tts.sh has no LAN IP detection"
grep -q 'BIZAGENT_TTS_BIND' "$ROOT/scripts/install-oddbeaker-tts.sh" \
  || fail "install-oddbeaker-tts.sh has no bind override (BIZAGENT_TTS_BIND)"
grep -q 'BIZAGENT_TTS_HOST' "$ROOT/scripts/install-oddbeaker-tts.sh" \
  || fail "install-oddbeaker-tts.sh has no advertised-host override (BIZAGENT_TTS_HOST)"
# WSL default: loopback URL (the WSL NAT IP is ephemeral across Windows
# reboots — a recorded 172.x URL goes stale and the console silently falls
# back to browser TTS; the CP is same-host so loopback is always right there).
grep -q 'is_wsl_host' "$ROOT/scripts/install-oddbeaker-tts.sh" \
  || fail "install-oddbeaker-tts.sh has no WSL detection (is_wsl_host)"
grep -q 'default_tts_host' "$ROOT/scripts/install-oddbeaker-tts.sh" \
  || fail "install-oddbeaker-tts.sh has no WSL-aware default host (default_tts_host)"
grep -Eq 'DEFAULT_TTS_URL="http://(127\.0\.0\.1|localhost)' "$ROOT/scripts/install-oddbeaker-tts.sh" \
  && fail "install-oddbeaker-tts.sh still defaults the TTS URL to localhost"
grep -q 'BIZAGENT_TTS_URL' "$ROOT/.bizagent/env.example" \
  || fail "env.example missing BIZAGENT_TTS_URL"

# Live config-write check (only when a TTS daemon is already on :9201 — the
# "already running" path writes env and exits without touching the daemon).
if curl -fsS --max-time 2 http://127.0.0.1:9201/health 2>/dev/null | grep -q '"status"[[:space:]]*:[[:space:]]*"ok"'; then
  TTS_TMP_HUB="$(mktemp -d)"
  # Unset ambient overrides (a running hub exports BIZAGENT_TTS_URL to agents);
  # we are testing the installer's DEFAULT, which must be the LAN IP.
  if env -u BIZAGENT_TTS_URL -u BIZAGENT_TTS_HOST -u BIZAGENT_TTS_BIND \
      BIZAGENT_NONINTERACTIVE=1 bash "$ROOT/scripts/install-oddbeaker-tts.sh" \
      --hub "$TTS_TMP_HUB" --yes >/dev/null 2>&1; then
    grep -E '^BIZAGENT_TTS_URL=http://' "$TTS_TMP_HUB/.bizagent/env" >/dev/null \
      || fail "installer did not write BIZAGENT_TTS_URL to hub env"
    # On WSL a loopback URL is the CORRECT default (ephemeral NAT IP) — only
    # flag localhost on native hosts.
    if ! grep -qiE "(microsoft|wsl)" /proc/version 2>/dev/null; then
      grep -E '^BIZAGENT_TTS_URL=http://(127\.0\.0\.1|localhost)(:|/|$)' "$TTS_TMP_HUB/.bizagent/env" >/dev/null \
        && fail "installer wrote a localhost BIZAGENT_TTS_URL"
    fi
  else
    fail "install-oddbeaker-tts.sh failed on the already-running path (temp hub)"
  fi
  rm -rf "$TTS_TMP_HUB"
fi

# oddbeaker-stt dependency (mic dictation — mirrors the TTS block above)
grep -q 'ensure_oddbeaker_stt' "$ROOT/install.sh" \
  || fail "install.sh missing ensure_oddbeaker_stt"
grep -q 'install-oddbeaker-stt' "$ROOT/install.sh" \
  || fail "install.sh does not call install-oddbeaker-stt"
[ -x "$ROOT/scripts/install-oddbeaker-stt.sh" ] \
  || fail "scripts/install-oddbeaker-stt.sh missing or not executable"
bash -n "$ROOT/scripts/install-oddbeaker-stt.sh" \
  || fail "install-oddbeaker-stt.sh bash -n failed"
grep -q 'BIZAGENT_SKIP_STT' "$ROOT/install.sh" \
  || fail "install.sh missing BIZAGENT_SKIP_STT"
grep -q 'BIZAGENT_STT_URL' "$ROOT/.bizagent/env.example" \
  || fail "env.example missing BIZAGENT_STT_URL"
grep -q 'install-oddbeaker-stt' "$ROOT/README.md" \
  || fail "README missing install-oddbeaker-stt docs"
# STT is loopback-only by design (the CP proxies it; browser never hits :9202)
grep -Eq 'DEFAULT_STT_BIND="127\.0\.0\.1"' "$ROOT/scripts/install-oddbeaker-stt.sh" \
  || fail "install-oddbeaker-stt.sh does not default the bind to 127.0.0.1"
grep -q 'BIZAGENT_STT_BIND' "$ROOT/scripts/install-oddbeaker-stt.sh" \
  || fail "install-oddbeaker-stt.sh has no bind override (BIZAGENT_STT_BIND)"
# Never clobber an operator-set BIZAGENT_STT_URL in hub env
grep -q 'keeping existing BIZAGENT_STT_URL' "$ROOT/scripts/install-oddbeaker-stt.sh" \
  || fail "install-oddbeaker-stt.sh does not preserve an existing BIZAGENT_STT_URL"
grep -q 'BIZAGENT_SKIP_STT' "$ROOT/scripts/install-oddbeaker-stt.sh" \
  || fail "install-oddbeaker-stt.sh does not honor BIZAGENT_SKIP_STT"

# Live config-write check (only when an STT daemon is already on :9202 — the
# "already running" path writes env and exits without touching the daemon).
if curl -fsS --max-time 2 http://127.0.0.1:9202/health 2>/dev/null | grep -q '"status"[[:space:]]*:[[:space:]]*"ok"'; then
  STT_TMP_HUB="$(mktemp -d)"
  # Unset ambient overrides (a running hub exports BIZAGENT_STT_URL to agents);
  # we are testing the installer's DEFAULT, which must be loopback.
  if env -u BIZAGENT_STT_URL -u BIZAGENT_STT_BIND \
      BIZAGENT_NONINTERACTIVE=1 bash "$ROOT/scripts/install-oddbeaker-stt.sh" \
      --hub "$STT_TMP_HUB" --yes >/dev/null 2>&1; then
    grep -E '^BIZAGENT_STT_URL=http://127\.0\.0\.1:9202' "$STT_TMP_HUB/.bizagent/env" >/dev/null \
      || fail "installer did not write the loopback BIZAGENT_STT_URL to hub env"
  else
    fail "install-oddbeaker-stt.sh failed on the already-running path (temp hub)"
  fi
  rm -rf "$STT_TMP_HUB"
fi

# tts-summarizer sidecar (two-sentence spoken summaries — mirrors STT/TTS)
grep -q 'ensure_tts_summarizer' "$ROOT/install.sh" \
  || fail "install.sh missing ensure_tts_summarizer"
grep -q 'install-tts-summarizer' "$ROOT/install.sh" \
  || fail "install.sh does not call install-tts-summarizer"
[ -x "$ROOT/scripts/install-tts-summarizer.sh" ] \
  || fail "scripts/install-tts-summarizer.sh missing or not executable"
bash -n "$ROOT/scripts/install-tts-summarizer.sh" \
  || fail "install-tts-summarizer.sh bash -n failed"
grep -q 'BIZAGENT_SKIP_TTS_SUMMARIZER' "$ROOT/install.sh" \
  || fail "install.sh missing BIZAGENT_SKIP_TTS_SUMMARIZER"
grep -q 'BIZAGENT_TTS_SUMMARIZER_URL' "$ROOT/.bizagent/env.example" \
  || fail "env.example missing BIZAGENT_TTS_SUMMARIZER_URL"
grep -q 'install-tts-summarizer' "$ROOT/README.md" \
  || fail "README missing install-tts-summarizer docs"
# Loopback-only by design (the CP proxies it; browser never hits :9203)
grep -Eq 'DEFAULT_SUMMARIZER_BIND="127\.0\.0\.1"' "$ROOT/scripts/install-tts-summarizer.sh" \
  || fail "install-tts-summarizer.sh does not default the bind to 127.0.0.1"
# Hub-key credential mode (operator decision 2026-11-28): no per-summarizer key
grep -q 'credential_mode' "$ROOT/scripts/install-tts-summarizer.sh" \
  || fail "install-tts-summarizer.sh does not configure a credential mode"
grep -Eq '"credential_mode": "hub"' "$ROOT/scripts/install-tts-summarizer.sh" \
  || fail "install-tts-summarizer.sh does not default the sidecar to hub credential mode"
grep -q 'EnvironmentFile' "$ROOT/scripts/install-tts-summarizer.sh" \
  || fail "install-tts-summarizer.sh does not pass the hub environment to the daemon (hub key)"
# Never clobber an operator-set BIZAGENT_TTS_SUMMARIZER_URL in hub env
grep -q 'keeping existing BIZAGENT_TTS_SUMMARIZER_URL' "$ROOT/scripts/install-tts-summarizer.sh" \
  || fail "install-tts-summarizer.sh does not preserve an existing BIZAGENT_TTS_SUMMARIZER_URL"
grep -q 'BIZAGENT_SKIP_TTS_SUMMARIZER' "$ROOT/scripts/install-tts-summarizer.sh" \
  || fail "install-tts-summarizer.sh does not honor BIZAGENT_SKIP_TTS_SUMMARIZER"
# Config derivation comes from the hub's own provider config
grep -q 'settings.hub_agent' "$ROOT/scripts/install-tts-summarizer.sh" \
  || fail "install-tts-summarizer.sh does not derive the sidecar target from the hub provider config"
grep -q 'hub_agent.get' "$ROOT/scripts/install-tts-summarizer.sh" \
  || fail "install-tts-summarizer.sh config derivation does not read registry settings.hub_agent"

# Functional: config derivation against a scratch hub (registry + cli.json),
# including the never-overwrite rule and the missing-provider path. The
# functions are extracted and run directly — no clone/pip/network involved.
SUMCFG_TMP_HUB="$(mktemp -d)"
mkdir -p "$SUMCFG_TMP_HUB/.bizagent"
cat >"$SUMCFG_TMP_HUB/registry.json" <<'JSON'
{"org":"X","products":[],"settings":{"hub_agent":{"provider":"venice","model":"test-model"}}}
JSON
cat >"$SUMCFG_TMP_HUB/cli.json" <<'JSON'
{"venice":{"label":"Venice","baseURL":"https://api.venice.ai/api/v1/","keyEnv":"VENICE_API_KEY","models":["test-model"]}}
JSON
printf 'VENICE_API_KEY=dummy-not-a-real-key\n' >"$SUMCFG_TMP_HUB/.bizagent/env"
# derive_sidecar_config embeds a python heredoc whose dict literal closes with
# a column-0 brace — stop only at the function's own closing brace (after PY).
eval "$(awk '/^derive_sidecar_config\(\)/{f=1} f&&/^PY$/{p=1} f{print} f&&p&&/^}$/{exit}' "$ROOT/scripts/install-tts-summarizer.sh")"
eval "$(awk '/^hub_key_present\(\)/{f=1} f{print} f&&/^}$/{exit}' "$ROOT/scripts/install-tts-summarizer.sh")"
have() { command -v "$1" >/dev/null 2>&1; }
eval "$(awk '/^env_get\(\)/{f=1} f{print} f&&/^}$/{exit}' "$ROOT/scripts/install-tts-summarizer.sh")"
eval "$(awk '/^env_set\(\)/{f=1} f{print} f&&/^}$/{exit}' "$ROOT/scripts/install-tts-summarizer.sh")"
eval "$(awk '/^persist_url\(\)/{f=1} f{print} f&&/^}$/{exit}' "$ROOT/scripts/install-tts-summarizer.sh")"
ok() { :; }   # extracted installer helpers call the presentation fns
note() { :; }
HUB="$SUMCFG_TMP_HUB"
ENV_FILE="$SUMCFG_TMP_HUB/.bizagent/env"
SUMMARIZER_CONFIG_FILE="$SUMCFG_TMP_HUB/.bizagent/sumcfg.json"
PORT="9203"
SUMMARIZER_URL="http://127.0.0.1:9203"
derive_sidecar_config >/dev/null 2>&1 || fail "derive_sidecar_config failed against a valid hub config"
[ -f "$SUMMARIZER_CONFIG_FILE" ] || fail "installer did not write the derived sidecar config"
python3 - "$SUMMARIZER_CONFIG_FILE" <<'PY' || fail "derived sidecar config wrong"
import json, sys
cfg = json.load(open(sys.argv[1]))
r = cfg.get("remote") or {}
assert cfg.get("backend") == "remote", cfg
assert r.get("credential_mode") == "hub", cfg
assert r.get("base_url") == "https://api.venice.ai/api/v1", cfg  # trailing slash stripped
assert r.get("model") == "test-model", cfg
assert r.get("hub_key_env") == "VENICE_API_KEY", cfg
assert r.get("provider_hint") == "venice", cfg
assert cfg.get("host") == "127.0.0.1" and cfg.get("port") == 9203, cfg
PY
# Re-derivation must NOT overwrite an existing config (operator edits preserved).
printf '{"backend":"local"}\n' >"$SUMMARIZER_CONFIG_FILE"
derive_sidecar_config 2>/dev/null | grep -q EXISTS \
  || fail "derive_sidecar_config must report EXISTS for an existing config"
grep -q '"backend":"local"' "$SUMMARIZER_CONFIG_FILE" \
  || fail "derive_sidecar_config overwrote an existing sidecar config"
# Hub-key presence check (names only) + URL persistence (no clobber).
hub_key_present "VENICE_API_KEY" || fail "hub_key_present missed the hub key in .bizagent/env"
ENV_FILE="$(mktemp)"  # empty env → no key must be found (fallback scan too)
if hub_key_present "VENICE_API_KEY"; then
  fail "hub_key_present matched a key the env file does not carry"
fi
rm -f "$ENV_FILE"
ENV_FILE="$SUMCFG_TMP_HUB/.bizagent/env"
persist_url >/dev/null
grep -q '^BIZAGENT_TTS_SUMMARIZER_URL=http://127.0.0.1:9203' "$ENV_FILE" \
  || fail "persist_url did not write BIZAGENT_TTS_SUMMARIZER_URL to hub env"
printf 'BIZAGENT_TTS_SUMMARIZER_URL=http://10.0.0.5:9203\n' >>"$ENV_FILE"
persist_url >/dev/null
[ "$(env_get BIZAGENT_TTS_SUMMARIZER_URL)" = "http://10.0.0.5:9203" ] \
  || fail "persist_url clobbered an operator-set BIZAGENT_TTS_SUMMARIZER_URL"
# Missing provider config → derivation reports MISSING, writes nothing.
rm -f "$SUMMARIZER_CONFIG_FILE"
rm -f "$SUMCFG_TMP_HUB/cli.json"
derive_sidecar_config 2>/dev/null | grep -q MISSING \
  || fail "derive_sidecar_config must report MISSING when the hub provider is not derivable"
[ -f "$SUMMARIZER_CONFIG_FILE" ] \
  && fail "derive_sidecar_config wrote a config despite a missing provider"
rm -rf "$SUMCFG_TMP_HUB"



# Nesting guard: refuse to install inside an existing hub (nested clone bug —
# running install.sh from inside a hub with a relative BIZAGENT_DIR created
# <hub>/bizagent/, a full nested clone).
grep -q 'Refusing to install inside an existing bizagent hub' "$ROOT/install.sh" \
  || fail "install.sh missing nested-hub refusal message"
grep -q 'ancestor/registry.json' "$ROOT/install.sh" \
  || fail "install.sh nesting guard does not detect a hub by registry.json + control-plane/"
grep -q 'ancestor/control-plane' "$ROOT/install.sh" \
  || fail "install.sh nesting guard does not detect a hub by control-plane/"
bash -n "$ROOT/install.sh" || fail "install.sh bash -n failed"

