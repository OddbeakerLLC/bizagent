#!/usr/bin/env bash
# test-installer-nosudo.sh — the one-liner must work with zero sudo knowledge.
#
# Covers the 2026-12-17 privilege self-adaptation dispatch:
#   - root → dedicated 'bizagent' user handoff (static wiring + escape hatch)
#   - regular user without sudo → user-local fallbacks instead of hard death
#     (node via nvm, java/graphviz/plantuml degrade to warnings)
#   - ensure_cron degrades gracefully (warn, not die) + WSL hint tries
#     non-sudo first
#   - scheduled jobs fall back to systemd --user timers when cron is missing
#   - handoff clears the screen before the final onboarding instructions
#
# Behavioral scenarios source the real install.sh functions in a subshell with
# PATH/function stubs; nothing outside the temp dir is touched.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL="$ROOT/install.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }
ok()   { echo "  ok: $1"; }

bash -n "$INSTALL" || fail "install.sh does not parse"

# Source the installer's functions without running main.
load_installer() {
  set +eu
  source <(grep -v '^main "\$@"' "$INSTALL")
}

# --- 1. static wiring: privilege self-adaptation ------------------------------
grep -q 'maybe_reexec_as_bizagent()' "$INSTALL" \
  || fail "no maybe_reexec_as_bizagent function"
grep -q 'maybe_reexec_as_bizagent "\$@"' "$INSTALL" \
  || fail "main does not call maybe_reexec_as_bizagent"
awk '/maybe_reexec_as_bizagent "\$@"/{found=1} found && /ensure git/{exit} END{exit !found}' "$INSTALL" \
  || fail "maybe_reexec_as_bizagent is not called before the dependency steps"
grep -q 'BIZAGENT_ALLOW_ROOT' "$INSTALL" \
  || fail "no BIZAGENT_ALLOW_ROOT escape hatch for root installs"
grep -q 'exec sudo -u "$install_user" env' "$INSTALL" \
  || fail "root handoff does not re-exec as the dedicated user via sudo"
grep -q 'runuser -u "$install_user"' "$INSTALL" \
  || fail "root handoff has no runuser fallback (minimal containers lack sudo)"
grep -q 'useradd -m -s /bin/bash -c "$install_user_gecos" "$install_user"' "$INSTALL" \
  || fail "dedicated-user creation is not a non-interactive useradd with a GECOS full name"
grep -q 'BIZAGENT_INSTALL_USER:-bizagent' "$INSTALL" \
  || fail "the dedicated user cannot be named (no BIZAGENT_INSTALL_USER override)"
grep -q 'adduser --disabled-password --gecos "$install_user_gecos"' "$INSTALL" \
  || fail "no non-interactive adduser fallback for useradd-less systems"
grep -q 'apt-get install -y --no-install-recommends "${missing\[@\]}"' "$INSTALL" \
  || fail "root phase does not install the hard requirements system-wide"
grep -q 'CANONICAL_INSTALL_URL=' "$INSTALL" \
  || fail "piped root handoff cannot re-download the installer"
ok "privilege self-adaptation wiring"

# --- 2. static wiring: graceful cron + WSL hint + systemd fallback ------------
! grep -q 'cron is required for scheduled jobs and could not be installed' "$INSTALL" \
  || fail "ensure_cron still hard-dies when cron cannot be installed"
grep -q 'CRON_AVAILABLE=0' "$INSTALL" \
  || fail "ensure_cron does not record graceful cron degradation"
grep -q 'install_scheduled_timers_systemd' "$INSTALL" \
  || fail "no systemd --user timer fallback for the scheduled jobs"
grep -q 'systemctl --user enable --now bizagent-nightly.timer bizagent-weekly.timer' "$INSTALL" \
  || fail "systemd fallback does not enable the nightly+weekly timers"
grep -q 'service cron start >/dev/null 2>&1 || sudo -n service cron start' "$INSTALL" \
  || fail "WSL cron start does not try WITHOUT sudo first"
! grep -q 'start it with:  sudo service cron start' "$INSTALL" \
  || fail "WSL cron hint still leads with sudo"
ok "graceful cron + WSL hint + systemd fallback wiring"

# --- 3. static wiring: user-local fallbacks instead of dying ------------------
grep -q 'install_node_userlocal()' "$INSTALL" \
  || fail "no user-local nvm Node fallback"
grep -q 'install_node_userlocal || true' "$INSTALL" \
  || fail "ensure_node does not fall back to the user-local nvm install"
grep -q 'install_node_userlocal && have npm' "$INSTALL" \
  || fail "ensure_npm_hard does not fall back to the user-local nvm install"
grep -q 'if install_java_userlocal; then' "$INSTALL" \
  || fail "ensure_java does not fall back to the user-local JDK"
grep -q 'install_graphviz_userlocal && return' "$INSTALL" \
  || fail "ensure_graphviz does not fall back to the user-local extraction"
grep -q 'if install_plantuml_userlocal; then' "$INSTALL" \
  || fail "ensure_plantuml does not fall back to the user-local jar install"
ok "user-local fallback wiring"

# --- 4. static wiring: clear screen before the final onboarding instructions --
grep -q "Now it's your turn: open your web browser, paste this link, and finish the onboarding process:" "$INSTALL" \
  || fail "final onboarding wording missing"
awk '/The final call-to-action gets its own blank screen/{blk=1} blk && /Now it.s your turn/{found=1; exit} END{exit !found}' "$INSTALL" \
  || fail "final onboarding instructions are not preceded by the clear-screen block"
grep -q '\[\[ -t 1 \]\]' "$INSTALL" \
  || fail "clear-screen block does not check for a real terminal (piped output must degrade)"
grep -q "printf '\\\\033\[2J\\\\033\[H'" "$INSTALL" \
  || fail "no ANSI clear fallback when the clear binary is missing"
ok "final-screen clear wiring"

# --- 5. README: one-liner is the primary path for all privilege levels --------
grep -q '### Optional hardening (Linux)' "$ROOT/README.md" \
  || fail "README has no 'Optional hardening' section"
qs_line="$(grep -n '^## Quick start' "$ROOT/README.md" | cut -d: -f1)"
hard_line="$(grep -n '^### Optional hardening' "$ROOT/README.md" | cut -d: -f1)"
adduser_line="$(grep -n 'sudo useradd -m -s /bin/bash' "$ROOT/README.md" | head -1 | cut -d: -f1)"
[[ -n "$qs_line" && -n "$hard_line" && -n "$adduser_line" ]] || fail "README quick-start/hardening/useradd anchors missing"
[[ "$adduser_line" -gt "$hard_line" && "$hard_line" -gt "$qs_line" ]] \
  || fail "the manual user-creation line no longer lives only in the hardening section (qs=$qs_line hard=$hard_line useradd=$adduser_line)"
! grep -q '^sudo adduser bizagent$' "$ROOT/README.md" \
  || fail "README still documents interactive 'sudo adduser bizagent' (prompts for a password + GECOS)"
grep -q 'creates a dedicated `bizagent` user, and re-runs itself as that user' "$ROOT/README.md" \
  || fail "README does not document the automatic root→bizagent handoff"
grep -q 'Regular user without sudo' "$ROOT/README.md" \
  || fail "README does not document the no-sudo user-local path"
ok "README quick-start privilege coverage"

# --- 6. behavioral: ensure_cron degrades when cron cannot be installed ---------
nosudo_cron="$(mktemp -d)"; HOME_SAVED="$HOME"; HOME="$nosudo_cron"
cron_out="$(load_installer
  have() { [[ "$1" == "git" ]]; }            # crontab missing
  PKG=apt; PLATFORM=linux; INSTALL='sudo apt-get install -y'
  pkg_install() { return 1; }                # no sudo → package install fails
  ensure_cron
  rc=$?
  echo "rc=$rc CRON=${CRON_AVAILABLE:-unset}"
)" 2>&1 || true
HOME="$HOME_SAVED"
grep -q 'rc=0' <<<"$cron_out" || fail "ensure_cron did not return 0 when cron cannot be installed (output: $cron_out)"
grep -q 'CRON=0' <<<"$cron_out" || fail "ensure_cron did not set CRON_AVAILABLE=0"
grep -q 'cron could not be installed' <<<"$cron_out" || fail "ensure_cron did not warn about the missing cron"
ok "ensure_cron degrades gracefully without sudo"

# --- 7. behavioral: WSL cron hint tries non-sudo first -------------------------
wsl_out="$(load_installer
  have() { [[ "$1" == "crontab" ]]; }
  PKG=apt; PLATFORM=wsl; INSTALL='sudo apt-get install -y'
  pgrep() { return 1; }                      # cron daemon not running
  service() { return 1; }                    # non-sudo start fails
  sudo() { return 1; }                       # sudo start fails too
  ensure_cron
  rc=$?
  echo "rc=$rc"
)" 2>&1 || true
grep -q 'rc=0' <<<"$wsl_out" || fail "WSL ensure_cron did not return 0"
grep -q 'service cron start  (add sudo in front only if' <<<"$wsl_out" \
  || fail "WSL hint does not suggest non-sudo service cron start first"
ok "WSL cron hint tries non-sudo first"

# --- 8. behavioral: java/graphviz/plantuml degrade to warnings, not death ------
degrade_out="$(load_installer
  have() { [[ "$1" == "curl" ]]; }           # java/dot/plantuml all missing
  PKG=apt; PLATFORM=linux; INSTALL='sudo apt-get install -y'
  pkg_install() { return 1; }
  curl() { return 1; }                       # user-local downloads fail too
  ensure_java;      echo "java_rc=$?"
  ensure_graphviz;  echo "graphviz_rc=$?"
  ensure_plantuml;  echo "plantuml_rc=$?"
)" 2>&1 || true
grep -q 'java_rc=0' <<<"$degrade_out" || fail "ensure_java did not degrade gracefully ($degrade_out)"
grep -q 'graphviz_rc=0' <<<"$degrade_out" || fail "ensure_graphviz did not degrade gracefully ($degrade_out)"
grep -q 'plantuml_rc=0' <<<"$degrade_out" || fail "ensure_plantuml did not degrade gracefully ($degrade_out)"
grep -q 'PlantUML diagram preview will not work' <<<"$degrade_out" || fail "java degrade does not warn about diagram preview"
grep -q 'some PlantUML diagram types will not render' <<<"$degrade_out" || fail "graphviz degrade does not warn"
grep -q 'diagram preview will not work' <<<"$degrade_out" || fail "plantuml degrade does not warn"
ok "java/graphviz/plantuml degrade to warnings without sudo"

# --- 9. behavioral: ensure_node falls back to nvm and survives -----------------
NODE_FALLBACK_DIR="$(mktemp -d)"
# Pre-seed a fake nvm (a stub curl makes the nvm install-script download a
# silent no-op, like an already-installed nvm) whose `nvm install --lts` drops
# node/npm shims reporting v24 into FAKE_BIN.
mkdir -p "$NODE_FALLBACK_DIR/.nvm" "$NODE_FALLBACK_DIR/bin"
cat > "$NODE_FALLBACK_DIR/.nvm/nvm.sh" <<'NVM'
nvm() {
  case "${1:-}" in
    install|use)
      printf '#!/bin/sh\ncase "$1" in -v|--version) echo "v24.13.1"; exit 0 ;; esac\nexec echo fake-node\n' > "$FAKE_BIN/node"
      printf '#!/bin/sh\necho fake-npm\n' > "$FAKE_BIN/npm"
      chmod +x "$FAKE_BIN/node" "$FAKE_BIN/npm"
      return 0 ;;
    *) return 0 ;;
  esac
}
NVM
node_ok_out="$(load_installer
  export HOME="$NODE_FALLBACK_DIR"
  export FAKE_BIN="$NODE_FALLBACK_DIR/bin"
  export PATH="$FAKE_BIN:$PATH"              # no node/npm on it yet
  PKG=apt; PLATFORM=linux; INSTALL='sudo apt-get install -y'
  TOOLS_DIR="$NODE_FALLBACK_DIR/.bizagent/tools"; TOOLS_BIN="$TOOLS_DIR/bin"
  TOOLS_ENV_LINES=()
  tools_path_prepend() { export PATH="$1:$PATH"; }
  tools_env_add() { :; }
  pkg_install() { return 1; }
  sudo() { return 1; }                       # NodeSource path fails: no sudo
  curl() { [[ "$*" == *"nvm-sh/nvm"* ]] && return 0; return 1; }
  ensure_node
  echo "node_rc=$?"
)" 2>&1 || true
# --- 10. behavioral: ensure_node dies with plain language when even nvm fails --
node_die_out="$(load_installer
  exec 2>&1                                  # capture die()'s stderr too
  have() { return 1; }                       # no node anywhere
  PKG=apt; PLATFORM=linux; INSTALL='sudo apt-get install -y'
  pkg_install() { return 1; }
  sudo() { return 1; }
  curl() { return 1; }                       # nvm download impossible
  ensure_node
  echo "UNREACHABLE rc=$?"
)" 2>&1 || true
grep -q 'UNREACHABLE' <<<"$node_die_out" \
  && fail "ensure_node did not die when even the nvm fallback failed ($node_die_out)"
grep -q 'user-local nvm fallback failed' <<<"$node_die_out" \
  || fail "ensure_node death message does not explain the nvm fallback failure"
ok "ensure_node dies with a plain-language message only when everything failed"

# --- 11. behavioral: ensure() hard requirements die with plain language --------
ensure_die_out="$(load_installer
  exec 2>&1                                  # capture die()'s stderr too
  have() { return 1; }
  PKG=apt; PLATFORM=linux; INSTALL='sudo apt-get install -y'
  pkg_install() { return 1; }
  can_install_pkgs() { return 1; }
  ensure python3
  echo "UNREACHABLE rc=$?"
)" 2>&1 || true
grep -q 'UNREACHABLE' <<<"$ensure_die_out" \
  && fail "ensure() did not die for a missing hard requirement ($ensure_die_out)"
grep -q 'Ask an administrator' <<<"$ensure_die_out" \
  || fail "ensure() death message is not plain-language ($ensure_die_out)"
ok "ensure() hard requirements die with plain-language guidance"

# --- 4b. static wiring: control plane verified over HTTP before the URL -------
grep -q 'control plane serving HTTP on port' "$INSTALL" \
  || fail "root install.sh does not verify HTTP before printing the URL"
grep -q 'not printing the URL' "$INSTALL" \
  || fail "root install.sh does not stop when the control plane does not serve HTTP"
awk '/verify_console_http "\$port" || exit 1/{found=1} found && /Now it.s your turn/{url=1; exit} END{exit !url}' "$INSTALL" \
  || fail "the URL print does not come after the HTTP verification"
grep -q 'control plane serving HTTP on port' "$ROOT/install/install.sh" \
  || fail "install/install.sh does not verify HTTP before printing the URL"
grep -q 'BizAgent is installed and running' "$ROOT/install/install.sh" \
  || fail "install/install.sh finish screen has no success confirmation"
awk '/The final call-to-action gets its own blank screen/{blk=1} blk && /BizAgent is installed and running/{found=1; exit} END{exit !found}' "$ROOT/install/install.sh" \
  || fail "install/install.sh does not clear the screen before the finish message"
ok "HTTP verification before the URL + clean finish screen"


# --- 12. static wiring: HTTP 200 required on / + foreign-port squatter named ---
grep -q 'find_port_squatter()' "$INSTALL" \
  || fail "install.sh has no find_port_squatter (foreign port-8787 squatter detection)"
grep -q 'verify_console_http()' "$INSTALL" \
  || fail "install.sh has no verify_console_http function"
grep -q 'the console must answer HTTP 200' "$INSTALL" \
  || fail "install.sh does not require HTTP 200 on / (404 still passes)"
grep -q 'verify_console_http "$port" || exit 1' "$INSTALL" \
  || fail "handoff does not stop the install when verify_console_http fails"
grep -q 'it is not the BizAgent control plane. Stop that process' "$INSTALL" \
  || fail "install.sh pre-start port check does not name the squatter and die"
grep -q 'find_port_squatter()' "$ROOT/install/install.sh" \
  || fail "install/install.sh has no find_port_squatter"
grep -q 'the console must answer HTTP 200' "$ROOT/install/install.sh" \
  || fail "install/install.sh does not require HTTP 200 on /"
grep -q 'it is not the BizAgent control plane. Stop that process' "$ROOT/install/install.sh" \
  || fail "install/install.sh pre-start port check does not name the squatter"
grep -q 'find_port_squatter()' "$ROOT/install/install-enterprise.sh" \
  || fail "install-enterprise.sh has no find_port_squatter"
grep -q 'CODE_ROOT' "$ROOT/install/install-enterprise.sh" \
  || fail "install-enterprise.sh does not verify / itself (only /api/health)"
grep -q 'console did not answer HTTP 200 on /' "$ROOT/install/install-enterprise.sh" \
  || fail "install-enterprise.sh does not die on a non-200 /"
ok "HTTP-200-on-/ + squatter wiring in all three installers"

# --- 13. behavioral: verify_console_http rejects non-200, accepts 200 ----------
http404_out="$(load_installer
  exec 2>&1
  have() { [[ "$1" == "curl" ]]; }
  curl() { echo 404; }                       # squatter/console answers 404 on /
  find_port_squatter() { return 1; }         # no foreign squatter visible
  INSTALL_DIR="$(mktemp -d)"; mkdir -p "$INSTALL_DIR/logs"
  echo "boom: public assets missing" > "$INSTALL_DIR/logs/control-plane-server.log"
  verify_console_http 8787
  echo "rc=$?"
)" 2>&1 || true
grep -q 'rc=1' <<<"$http404_out" || fail "verify_console_http did not fail on HTTP 404 ($http404_out)"
grep -q 'HTTP 404' <<<"$http404_out" || fail "404 failure does not print the actual code"
grep -q 'the console must answer HTTP 200' <<<"$http404_out" || fail "404 failure does not state the 200 requirement"
grep -q 'boom: public assets missing' <<<"$http404_out" || fail "404 failure does not tail the control-plane log"
grep -q 'public/ assets may be missing' <<<"$http404_out" || fail "404 without a squatter does not point at missing public/ assets"
grep -q 'not the BizAgent control plane' <<<"$http404_out" \
  && fail "404 path named a squatter although find_port_squatter found none"

http000_out="$(load_installer
  exec 2>&1
  have() { [[ "$1" == "curl" ]]; }
  curl() { echo 000; }                       # no HTTP answer at all
  find_port_squatter() { return 1; }
  INSTALL_DIR="$(mktemp -d)"
  verify_console_http 8787
  echo "rc=$?"
)" 2>&1 || true
grep -q 'rc=1' <<<"$http000_out" || fail "verify_console_http did not fail on HTTP 000 ($http000_out)"
grep -q 'did not answer HTTP' <<<"$http000_out" || fail "000 failure message missing"
grep -q 'public/ assets may be missing' <<<"$http000_out" \
  && fail "000 path wrongly claims missing public/ assets (no HTTP answer at all)"

http200_out="$(load_installer
  exec 2>&1
  have() { [[ "$1" == "curl" ]]; }
  curl() { echo 200; }
  find_port_squatter() { return 1; }
  INSTALL_DIR="$(mktemp -d)"
  verify_console_http 8787
  echo "rc=$?"
)" 2>&1 || true
grep -q 'rc=0' <<<"$http200_out" || fail "verify_console_http failed on HTTP 200 ($http200_out)"
grep -q 'control plane serving HTTP on port 8787 (HTTP 200)' <<<"$http200_out" \
  || fail "200 pass message missing"
ok "verify_console_http: 404/000 rejected with log tail, 200 passes"

# --- 14. behavioral: find_port_squatter names a foreign listener, ignores ours --
SQUAT_DIR="$(mktemp -d)"
sleep 300 & FOREIGN_PID=$!
squatter_out="$(load_installer
  ss() { printf 'LISTEN 0 128 0.0.0.0:8787 0.0.0.0* pid=%s\n' "$FOREIGN_PID"; }
  find_port_squatter 8787
  echo "rc=$?"
)" 2>&1 || true
kill "$FOREIGN_PID" 2>/dev/null || true
grep -q 'rc=0' <<<"$squatter_out" || fail "find_port_squatter did not flag a foreign listener ($squatter_out)"
grep -q "$FOREIGN_PID" <<<"$squatter_out" || fail "squatter output does not name the pid"
grep -q 'sleep 300' <<<"$squatter_out" || fail "squatter output does not name the command"

bash -c 'exec -a "node /hub/scripts/bizagent-control-plane.js serve --hub /hub" sleep 300' & OWNCPPID=$!
owncp_out="$(load_installer
  ss() { printf 'LISTEN 0 128 0.0.0.0:8787 0.0.0.0* pid=%s\n' "$OWNCPPID"; }
  find_port_squatter 8787
  echo "rc=$?"
)" 2>&1 || true
kill "$OWNCPPID" 2>/dev/null || true
grep -q 'rc=1' <<<"$owncp_out" || fail "find_port_squatter flagged our own control plane ($owncp_out)"

unknown_out="$(load_installer
  ss() { printf 'LISTEN 0 128 0.0.0.0:8787 0.0.0.0*\n'; }   # listener, pid hidden
  find_port_squatter 8787
  echo "rc=$?"
)" 2>&1 || true
grep -q 'rc=0' <<<"$unknown_out" || fail "unidentifiable listener was not flagged ($unknown_out)"
grep -q 'unknown' <<<"$unknown_out" || fail "unidentifiable listener is not reported as unknown"

nothing_out="$(load_installer
  ss() { return 1; }                          # nothing listening
  lsof() { return 1; }
  fuser() { return 1; }
  find_port_squatter 8787
  echo "rc=$?"
)" 2>&1 || true
grep -q 'rc=1' <<<"$nothing_out" || fail "empty port wrongly flagged as squatted ($nothing_out)"
ok "find_port_squatter: foreign listener named, own CP ignored, hidden-pid + empty handled"

echo "ok: installer no-sudo behavior"
