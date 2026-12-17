#!/usr/bin/env bash
# bizagent installer — macOS, Linux, and WSL on Windows.
#
# One-liner:
#   curl -fsSL https://raw.githubusercontent.com/OddbeakerLLC/bizagent/main/install.sh | bash
#
# Installs runtime deps (git, python3, curl, Node.js, cron, Java, Graphviz,
# PlantUML), clones bizagent, starts the control plane, and opens the web UI.
#
# Env vars (optional):
#   BIZAGENT_DIR=/path/to/clone    Override the default install dir (./bizagent)
#   BIZAGENT_SOURCE=/path/or/url    Override the source repo (local path, file:// URL, or git URL)
#   BIZAGENT_REINSTALL=1           Wipe an existing clone and reinstall from scratch
#   BIZAGENT_API_KEY=...           Non-interactive: write this as the selected CLI's API key
#                                  into INSTALL_DIR/.bizagent/env (preferred over prompting)
#   BIZAGENT_AUTO_UPDATE=0|1       Non-interactive: framework auto-update preference
#                                  (0=manual-only default, 1=nightly may run scripts/upgrade.sh)
#                                  Persisted as registry.json settings.auto_update
#   BIZAGENT_TTS_VOICE=id          Non-interactive: Kokoro voice id (default af_heart)
#   BIZAGENT_TTS_SOURCE=path|url   oddbeaker-tts checkout or git URL (default: discover/SSH)
#   BIZAGENT_TTS_DIR=path          Install root for oddbeaker-tts (default ~/.bizagent/oddbeaker-tts)
#   BIZAGENT_SKIP_TTS=1            Skip oddbeaker-tts install (console TTS stays browser-only)
#   BIZAGENT_SKIP_STT=1            Skip oddbeaker-stt install (mic dictation stays disabled)
#   BIZAGENT_SKIP_HEALTH_TIMER=1   Skip the out-of-process health probe timer install
#   BIZAGENT_NONINTERACTIVE=1      No prompts (provider/key/voice use env/defaults)
#   BIZAGENT_INSTALLER_URL=url     Root handoff re-download source (default: the
#                                  canonical raw.githubusercontent one-liner URL)
#   BIZAGENT_INSTALL_USER=name     Dedicated user created when run as root
#                                  (default: bizagent)
#   BIZAGENT_INSTALL_USER_GECOS=s  Full name (GECOS) for that user
#                                  (default: "agent PTL")
#
# Industry templates (vertical configuration, e.g. fitness-training):
#   install.sh --template fitness-training --answers answers.json
#   (env equivalents: BIZAGENT_TEMPLATE=<slug>, BIZAGENT_ANSWERS=<file.json>;
#   without --answers the installer runs the template's variable interview.
#   See docs/industry-templates.md.)

set -euo pipefail

# Set to 1 after the first (lazy) `sudo apt-get update` so a no-sudo user with
# every dependency already present never touches sudo at all.
APT_UPDATED=0

# --- presentation ---
BOLD=$'\033[1m'; DIM=$'\033[2m'
RED=$'\033[31m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; BLUE=$'\033[34m'
NC=$'\033[0m'

step() { printf "\n${BOLD}${BLUE}==>${NC} ${BOLD}%s${NC}\n" "$1"; }
ok()   { printf "  ${GREEN}✓${NC} %s\n" "$1"; }
note() { printf "  ${DIM}%s${NC}\n" "$1"; }
warn() { printf "  ${YELLOW}!${NC} %s\n" "$1"; }
fail() { printf "  ${RED}✗${NC} %s\n" "$1"; }
die()  { printf "\n${RED}✗ %s${NC}\n\n" "$1" >&2; exit 1; }

# Usable controlling terminal? /dev/tty always exists as a device node, and
# the access()-based [[ -r /dev/tty ]] test passes even when the open itself
# fails (no controlling terminal — CI, pipes, some service contexts). Actually
# open it to know whether the prompt loops below can run.
have_tty() {
  : </dev/tty 2>/dev/null
}

# Wipe dep-install noise before an interactive question and print a visible
# separator so the user cannot miss that the installer is waiting for input
# (long apt/npm output otherwise scrolls the prompt off-screen). Only on a
# real TTY and interactive installs — never on failure paths (call only after
# deps succeed) or CI/non-interactive runs.
clear_screen_for_onboarding() {
  if [[ -n "${BIZAGENT_NONINTERACTIVE:-}" ]]; then
    return 0
  fi
  if [[ ! -r /dev/tty ]]; then
    return 0
  fi
  # 2>/dev/null BEFORE >/dev/tty: bash reports a failed tty open on the stderr
  # current at the failure point, so the null redirect must come first or a
  # no-controlling-terminal run (CI, services) leaks "/dev/tty: No such device".
  if command -v clear >/dev/null 2>&1; then
    clear 2>/dev/null >/dev/tty || true
  else
    printf '\033c' 2>/dev/null >/dev/tty || true
  fi
  {
    printf '\n'
    printf "${BOLD}${BLUE}  ───────────────────────────────────────────────${NC}\n"
    printf "${BOLD}   The installer is waiting for your answer.${NC}\n"
    printf "${BOLD}   The question is right below.${NC}\n"
    printf "${BOLD}${BLUE}  ───────────────────────────────────────────────${NC}\n\n"
  } 2>/dev/null >/dev/tty || true
}

banner() {
  cat <<'EOF'

  ┌─────────────────────────────────────┐
  │          bizagent installer         │
  │                                     │
  │   Your Products Team Lead,          │
  │   ready in about two minutes.       │
  └─────────────────────────────────────┘

EOF
}

# --- platform + package manager ---
detect_platform() {
  case "$(uname -s)" in
    Darwin) PLATFORM="macos" ;;
    Linux)
      if grep -qiE "(microsoft|wsl)" /proc/version 2>/dev/null; then
        PLATFORM="wsl"
      else
        PLATFORM="linux"
      fi
      ;;
    *) die "Unsupported OS: $(uname -s). bizagent runs on macOS, Linux, or WSL on Windows." ;;
  esac
  ok "platform: $PLATFORM"
}

detect_pkg_manager() {
  if [[ "$PLATFORM" == "macos" ]]; then
    if ! command -v brew >/dev/null 2>&1; then
      warn "Homebrew not found — installing it (this takes a few minutes)..."
      /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
      # Make brew available in this shell (Apple Silicon vs Intel paths differ).
      if   [[ -x /opt/homebrew/bin/brew ]]; then eval "$(/opt/homebrew/bin/brew shellenv)"
      elif [[ -x /usr/local/bin/brew     ]]; then eval "$(/usr/local/bin/brew shellenv)"
      fi
    fi
    PKG="brew";  INSTALL="brew install"
  else
    if   command -v apt-get >/dev/null 2>&1; then PKG="apt";    INSTALL="sudo apt-get install -y"
    elif command -v dnf     >/dev/null 2>&1; then PKG="dnf";    INSTALL="sudo dnf install -y"
    elif command -v pacman  >/dev/null 2>&1; then PKG="pacman"; INSTALL="sudo pacman -S --noconfirm"
    elif command -v zypper  >/dev/null 2>&1; then PKG="zypper"; INSTALL="sudo zypper install -y"
    else die "No supported package manager found (need apt, dnf, pacman, or zypper)."
    fi
    # NOTE: no unconditional `sudo apt-get update` here — the index refresh
    # happens lazily in pkg_install(), only when a package actually needs
    # installing, so a no-sudo user with all deps pre-installed can complete
    # the install without ever being asked for a sudo password.
  fi
  ok "package manager: $PKG"
}

# --- dependency helpers ---
have() { command -v "$1" >/dev/null 2>&1; }

ensure() {
  local cmd="$1" pkg="${2:-$1}"
  if have "$cmd"; then
    ok "$cmd present"
  else
    note "installing $pkg..."
    local install_exit=0
    pkg_install "$pkg" || install_exit=$?
    if [[ $install_exit -ne 0 ]]; then
      # Only true hard requirements route through ensure() (git, python3; curl
      # has its own ensure_curl) — everything else has a user-local fallback
      # and must degrade, never die, on a no-sudo machine.
      if ! can_install_pkgs; then
        die "$pkg is required but this user cannot install system packages (no sudo). Ask an administrator to install it (Ubuntu/Debian: sudo apt-get install $pkg), then re-run this installer."
      fi
      die "Failed to install $pkg (exit $install_exit). Install it manually with your package manager (Ubuntu/Debian: sudo apt-get install $pkg) and re-run this installer."
    fi
    if ! have "$cmd"; then
      die "'$cmd' still not found after installing $pkg. Open a new terminal and re-run this installer."
    fi
    ok "$cmd installed"
  fi
}

CRON_AVAILABLE=1

ensure_cron() {
  if have crontab; then
    ok "cron present"
  else
    local install_exit=0
    case "$PKG" in
      brew)              : ;;   # macOS ships cron — nothing to install
      apt)               pkg_install cron || install_exit=$? ;;
      dnf|pacman|zypper) pkg_install cronie || install_exit=$? ;;
      *)                 install_exit=1 ;;
    esac
    if [[ $install_exit -ne 0 ]] || ! have crontab; then
      # Graceful degradation: cron is only needed for the scheduled jobs
      # (nightly maintenance, weekly Knowledge Stack refresh) — the hub itself
      # runs without it. The scheduled-jobs step later falls back to a systemd
      # --user timer when one is available; otherwise add cron by hand later.
      CRON_AVAILABLE=0
      warn "cron could not be installed automatically — scheduled jobs (nightly maintenance, weekly Knowledge Stack refresh) need it, but the hub runs fine without it."
      note "The install continues. If a systemd --user session is available, the scheduled jobs are installed as systemd user timers instead."
      note "To use cron instead, install it later (Debian/Ubuntu: sudo apt-get install cron) and re-run: bash <hub dir>/scripts/install-crons.sh"
      return 0
    fi
    ok "cron installed"
  fi
  if [[ "$PLATFORM" == "wsl" ]]; then
    # Try to start the cron daemon WITHOUT sudo first — some WSL setups allow
    # it — and only fall back to sudo when needed.
    if ! pgrep -x cron >/dev/null 2>&1 && ! pgrep -x crond >/dev/null 2>&1; then
      service cron start >/dev/null 2>&1 || sudo -n service cron start >/dev/null 2>&1 || sudo service cron start >/dev/null 2>&1 </dev/null || true
    fi
    if pgrep -x cron >/dev/null 2>&1 || pgrep -x crond >/dev/null 2>&1; then
      ok "WSL cron daemon running"
    else
      warn "WSL doesn't auto-start cron. After install, start it with:  service cron start  (add sudo in front only if your user is not allowed to)"
      note "To make it persist across WSL restarts, see:"
      note "  https://learn.microsoft.com/en-us/windows/wsl/tutorials/wsl-systemd"
    fi
  fi
}

# --- AI CLI detection and selection ---
# Format: "binary|display_name|prompt_flag|install_method|install_target|yolo_flag"
#   install_method: "curl" or "npm"
#   install_target: URL (curl) or package name (npm)
#   yolo_flag: the CLI-specific flag for autonomous/unattended operation (no prompts)
#              Empty string means the flag is unknown; operator must set CLI_EXTRA_ARGS manually.
KNOWN_CLIS=(
  "claude|Claude Code (Anthropic)|-p|curl|https://claude.ai/install.sh|--dangerously-skip-permissions"
  "agy|Antigravity CLI (Google)|-p|curl|https://antigravity.google/cli/install.sh|--dangerously-skip-permissions"
  "codex|Codex CLI (OpenAI)|exec|curl|https://chatgpt.com/codex/install.sh|--full-auto"
  # Grok: -p/--single is prompt *text*; hub turns pass a file path → must use --prompt-file.
  # --always-approve is required so the agent can write reserved-body / run write-message.
  "grok|Grok CLI (xAI)|--prompt-file|curl|https://raw.githubusercontent.com/superagent-ai/grok-cli/main/install.sh|--always-approve"
)

SELECTED_CLI=""
SELECTED_PROMPT_FLAG=""
SELECTED_YOLO_FLAG=""
SELECTED_API_KEY_VAR=""
SELECTED_API_KEY=""

ensure_npm() {
  if have npm; then return; fi
  note "npm not found — installing Node.js..."
  case "$PKG" in
    brew)   brew install node ;;
    apt)    pkg_install nodejs npm ;;
    dnf)    pkg_install nodejs npm ;;
    pacman) pkg_install nodejs npm ;;
    zypper) pkg_install nodejs npm ;;
  esac
  if ! have npm; then
    die "Node.js was installed but 'npm' still isn't on PATH. Open a new terminal and re-run this installer."
  fi
  ok "npm ready"
}

# Minimum Node major — keep in sync with agent-runtime engines, install/install.sh,
# scripts/lib/require-node.sh, and the README requirements table.
# 22 = oldest active LTS line (Node 20 went EOL 2026-04). When Node is missing
# or older than this, ensure_node() auto-installs the latest Node LTS.
BIZAGENT_MIN_NODE_MAJOR="${BIZAGENT_MIN_NODE_MAJOR:-22}"

_node_major() {
  local ver major
  ver="$(node -v 2>/dev/null || node --version 2>/dev/null || true)"
  ver="${ver#v}"
  major="${ver%%.*}"
  [[ "$major" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$major"
}

_die_node_too_old() {
  local detected="$1"
  cat >&2 <<EOF

${RED}✗ Node.js ${detected} is too old (need v${BIZAGENT_MIN_NODE_MAJOR}+).${NC}

Detected: ${detected}
Required: v${BIZAGENT_MIN_NODE_MAJOR}.0.0 or newer

The installer tried to install/upgrade to the latest Node LTS automatically
and could not (no sudo, unsupported distro, or no network). Fix it manually:

This machine/setup may not run BizAgent until Node is upgraded.
Older distro packages (common on WSL / Ubuntu 20.04) often ship Node 12 or 16,
which can look "installed" then fail when the control plane or agent-runtime starts.

Fix (WSL / Ubuntu / Debian) — pick one:

  # NodeSource current LTS (recommended on WSL)
  curl -fsSL https://deb.nodesource.com/setup_lts.x | sudo -E bash -
  sudo apt-get install -y nodejs

  # or nvm (user-local, no sudo)
  curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash
  # restart shell, then:
  nvm install --lts
  nvm use --lts

Then confirm:  node -v   # should print v${BIZAGENT_MIN_NODE_MAJOR}.x or newer
and re-run this installer.

EOF
  exit 1
}

_require_node_version() {
  local detected major
  if ! have node; then
    die "Node.js not found on PATH (need v${BIZAGENT_MIN_NODE_MAJOR}+)."
  fi
  detected="$(node -v 2>/dev/null || node --version 2>/dev/null || echo unknown)"
  if ! major="$(_node_major)"; then
    _die_node_too_old "$detected"
  fi
  if [[ "$major" -lt "$BIZAGENT_MIN_NODE_MAJOR" ]]; then
    _die_node_too_old "$detected"
  fi
  ok "node ${detected} (>= v${BIZAGENT_MIN_NODE_MAJOR})"
}

# Install/upgrade to the latest Node.js LTS. NodeSource (system-wide) is the
# most robust path on WSL/Debian/Ubuntu: it puts node on PATH for every future
# shell AND for systemd/cron, which a user-local nvm install does not. If the
# NodeSource setup script fails, fall back to the distro package. The caller
# re-checks the version afterwards and dies with manual instructions (incl.
# the no-sudo nvm route) if Node is still missing or too old.
_install_node_lts() {
  local ns_rc=0
  case "$PKG" in
    apt)
      note "adding the NodeSource LTS repository (needs sudo)..."
      if curl -fsSL https://deb.nodesource.com/setup_lts.x | sudo -E bash -; then
        $INSTALL nodejs || ns_rc=$?
      else
        ns_rc=$?
      fi
      if [[ $ns_rc -ne 0 ]] || ! have node; then
        note "NodeSource install failed — trying the distro package instead..."
        $INSTALL nodejs npm || true
      fi
      ;;
    dnf)
      note "adding the NodeSource LTS repository (needs sudo)..."
      if curl -fsSL https://rpm.nodesource.com/setup_lts.x | sudo bash -; then
        $INSTALL nodejs || ns_rc=$?
      else
        ns_rc=$?
      fi
      if [[ $ns_rc -ne 0 ]] || ! have node; then
        note "NodeSource install failed — trying the distro package instead..."
        $INSTALL nodejs npm || true
      fi
      ;;
    pacman) $INSTALL nodejs npm ;;   # Arch ships current Node
    zypper) $INSTALL nodejs npm ;;
    brew)   brew install node ;;
  esac
  hash -r 2>/dev/null || true
}

# User-local Node via nvm (no sudo) — the fallback when the system package
# install is impossible (no sudo, unsupported distro). nvm's install script
# only writes ~/.nvm and appends its source line to the shell rc files. The
# whole nvm flow runs in a CHILD bash with default shell flags: nvm.sh is not
# safe to source into this installer's `set -euo pipefail` shell (nvm use can
# abort the sourcing shell outright). Only the resulting node bin dir is
# imported, and it is registered in TOOLS_ENV_LINES so the control plane, cron
# lines, and systemd units inherit it via .bizagent/env.
install_node_userlocal() {
  have curl || return 1
  note "falling back to a user-local Node install via nvm (no sudo)..."
  local node_bin
  node_bin="$(bash -c '
    if [ ! -s "$HOME/.nvm/nvm.sh" ]; then
      curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash >/dev/null 2>&1 || exit 9
    fi
    export NVM_DIR="$HOME/.nvm"
    . "$NVM_DIR/nvm.sh" >/dev/null 2>&1 || exit 8
    command -v nvm >/dev/null 2>&1 || exit 7
    nvm install --lts >/dev/null 2>&1 || nvm install node >/dev/null 2>&1 || exit 6
    nvm use --lts >/dev/null 2>&1
    command -v node >/dev/null 2>&1 || exit 5
    dirname "$(command -v node)"
  ')" || { warn "user-local nvm Node install failed (no sudo) — see https://github.com/nvm-sh/nvm"; return 1; }
  if [[ -z "$node_bin" || ! -x "$node_bin/node" ]]; then
    warn "nvm did not produce a node binary"
    return 1
  fi
  # Persist for future shells/cron/systemd: the nvm bin dir via .bizagent/env.
  tools_path_prepend "$node_bin"
  ok "node installed user-local via nvm ($("$node_bin/node" -v 2>/dev/null || echo unknown version))"
}

ensure_node() {
  if have node; then
    local detected major
    detected="$(node -v 2>/dev/null || node --version 2>/dev/null || echo unknown)"
    if major="$(_node_major)" && [[ "$major" -ge "$BIZAGENT_MIN_NODE_MAJOR" ]]; then
      ok "node ${detected} (>= v${BIZAGENT_MIN_NODE_MAJOR})"
      return
    fi
    note "node ${detected} is below the required v${BIZAGENT_MIN_NODE_MAJOR} — upgrading to the latest Node LTS..."
    _install_node_lts
  else
    note "node not found — installing the latest Node.js LTS..."
    _install_node_lts
  fi
  # Still missing or too old (no sudo / failed package install)? Fall back to
  # the user-local nvm install before giving up — Node is a hard requirement,
  # so this only dies when even the fallback cannot provide a new-enough Node.
  if ! have node || ! major="$(_node_major)" || [[ "$major" -lt "$BIZAGENT_MIN_NODE_MAJOR" ]]; then
    install_node_userlocal || true
  fi
  if ! have node; then
    die "Node.js v${BIZAGENT_MIN_NODE_MAJOR}+ is required but could not be installed (no sudo, and the user-local nvm fallback failed). Install Node manually (https://nodejs.org, or the nvm route in the README) and re-run this installer."
  fi
  if ! node -v >/dev/null 2>&1; then
    die "Node.js is installed but its binary cannot run on this system — a required system library (commonly libatomic.so.1) is missing. Ask an administrator to install it (Ubuntu/Debian: sudo apt-get install libatomic1) and re-run this installer."
  fi
  # Distro packages (esp. WSL/Ubuntu) may install Node below our minimum — fail before clone/start.
  _require_node_version
}

# npm is a hard dependency: the control-plane and agent-runtime npm installs
# (and any npm-installed CLI) fail later with confusing exit-1/auth-style
# errors when npm is missing. A machine can have node without npm (tarball
# installs, partial removals), so check it explicitly in preflight.
ensure_npm_hard() {
  if have npm; then
    ok "npm present ($(npm -v 2>/dev/null))"
    return
  fi
  note "npm not found (node is present) — installing npm..."
  case "$PKG" in
    brew)   pkg_install node || true ;;   # npm ships inside the node formula
    apt)    pkg_install npm || true ;;
    dnf)    pkg_install npm || true ;;
    pacman) pkg_install npm || true ;;
    zypper) pkg_install npm || true ;;
  esac
  hash -r 2>/dev/null || true
  if have npm; then
    ok "npm installed"
    return
  fi
  # No sudo / package install failed: nvm's Node ships npm — try the user-local
  # route before dying.
  if install_node_userlocal && have npm; then
    ok "npm installed (user-local nvm Node)"
    return
  fi
  die "npm is required but was not found and could not be installed automatically.
npm ships with Node.js — install it, then re-run this installer:

  Official installer: https://nodejs.org
  Debian/Ubuntu:  sudo apt-get install -y nodejs npm
  Fedora/RHEL:    sudo dnf install -y nodejs npm
  macOS (brew):   brew install node
  No sudo:        curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash   then a NEW shell:  nvm install --lts

Then confirm:  node -v && npm -v"
}

ensure_curl() {
  if have curl; then
    ok "curl present"
    return
  fi
  note "installing curl..."
  case "$PKG" in
    brew)   brew install curl ;;
    apt)    pkg_install curl ;;
    dnf)    pkg_install curl ;;
    pacman) pkg_install curl ;;
    zypper) pkg_install curl ;;
  esac
  if ! have curl; then
    die "curl is required (downloads + API key check) but is not on PATH after install."
  fi
  ok "curl installed"
}

# User-local tool root for JDK / PlantUML / Graphviz when package install is unavailable.
# Override with BIZAGENT_TOOLS_DIR. PATH snippets are written into .bizagent/env later.
TOOLS_DIR="${BIZAGENT_TOOLS_DIR:-$HOME/.bizagent/tools}"
TOOLS_BIN="$TOOLS_DIR/bin"

# Track env exports the control plane should inherit (PATH, JAVA_HOME, GRAPHVIZ_DOT, PLANTUML_SH).
TOOLS_ENV_LINES=()

tools_env_add() {
  local line="$1"
  local i
  for i in "${TOOLS_ENV_LINES[@]+"${TOOLS_ENV_LINES[@]}"}"; do
    [[ "$i" == "$line" ]] && return
  done
  TOOLS_ENV_LINES+=("$line")
}

tools_path_prepend() {
  local dir="$1"
  [[ -d "$dir" ]] || return
  case ":$PATH:" in
    *":$dir:"*) ;;
    *) export PATH="$dir:$PATH" ;;
  esac
  tools_env_add "export PATH=\"$dir:\$PATH\""
}

can_install_pkgs() {
  # brew never needs sudo; Linux INSTALL uses sudo — accept passwordless or interactive tty.
  if [[ "$PKG" == "brew" ]]; then
    return 0
  fi
  if sudo -n true >/dev/null 2>&1; then
    return 0
  fi
  # Allow a sudo password prompt only when a real tty is available (interactive install).
  if [[ -r /dev/tty ]] && [[ -z "${BIZAGENT_NONINTERACTIVE:-}" ]]; then
    return 0
  fi
  return 1
}

pkg_install() {
  # Run package install; return non-zero on failure without dying.
  local pkgs="$*"
  [[ -n "$pkgs" ]] || return 1
  if ! can_install_pkgs; then
    return 1
  fi
  # Lazy apt index refresh: only when a package actually needs installing.
  # Best-effort — a stale index may still fail the install below, which the
  # caller reports with actionable guidance.
  if [[ "$PKG" == "apt" && "$APT_UPDATED" != "1" ]]; then
    APT_UPDATED=1
    sudo apt-get update -qq || true
  fi
  # shellcheck disable=SC2086
  eval "$INSTALL $pkgs"
}

detect_os_arch() {
  local os arch
  case "$(uname -s)" in
    Darwin) os="mac" ;;
    Linux)  os="linux" ;;
    *)      os="linux" ;;
  esac
  case "$(uname -m)" in
    x86_64|amd64) arch="x64" ;;
    aarch64|arm64) arch="aarch64" ;;
    armv7l) arch="arm" ;;
    *) arch="x64" ;;
  esac
  printf '%s %s\n' "$os" "$arch"
}

# --- Java (PlantUML) ---
ensure_java() {
  if have java; then
    ok "java present ($(java -version 2>&1 | head -1))"
    return
  fi
  # Homebrew often leaves openjdk keg-only — check common prefixes.
  if [[ "$PKG" == "brew" ]]; then
    local brew_java
    for brew_java in \
      "$(brew --prefix openjdk@17 2>/dev/null)/bin" \
      "$(brew --prefix openjdk 2>/dev/null)/bin" \
      "/opt/homebrew/opt/openjdk@17/bin" \
      "/usr/local/opt/openjdk@17/bin"
    do
      if [[ -x "$brew_java/java" ]]; then
        tools_path_prepend "$brew_java"
        tools_env_add "export JAVA_HOME=\"$(dirname "$brew_java")\""
        ok "java present (Homebrew keg)"
        return
      fi
    done
  fi

  note "java not found — installing a JRE/JDK for PlantUML..."
  local installed=0
  case "$PKG" in
    brew)
      if pkg_install openjdk@17 || pkg_install openjdk; then installed=1; fi
      ;;
    apt)
      if pkg_install openjdk-17-jre-headless || pkg_install default-jre-headless; then installed=1; fi
      ;;
    dnf)
      if pkg_install java-17-openjdk-headless || pkg_install java-11-openjdk-headless; then installed=1; fi
      ;;
    pacman)
      if pkg_install jre17-openjdk-headless || pkg_install jre-openjdk-headless; then installed=1; fi
      ;;
    zypper)
      if pkg_install java-17-openjdk-headless || pkg_install java-11-openjdk-headless; then installed=1; fi
      ;;
  esac

  # Refresh brew keg path after install.
  if [[ "$PKG" == "brew" ]]; then
    local brew_java
    for brew_java in \
      "$(brew --prefix openjdk@17 2>/dev/null)/bin" \
      "$(brew --prefix openjdk 2>/dev/null)/bin"
    do
      if [[ -x "${brew_java}/java" ]]; then
        tools_path_prepend "$brew_java"
        tools_env_add "export JAVA_HOME=\"$(dirname "$brew_java")\""
        have java && { ok "java installed (Homebrew)"; return; }
      fi
    done
  fi

  if have java; then
    ok "java installed"
    return
  fi

  # User-local Temurin JDK 17 (no sudo).
  if install_java_userlocal; then
    return
  fi
  # Java is only needed for the PlantUML diagram preview — degrade, don't die.
  warn "Java could not be installed (no sudo, and the user-local Temurin download failed) — PlantUML diagram preview will not work."
  note "Install a JRE later (Debian/Ubuntu: sudo apt-get install openjdk-17-jre-headless) and re-run this installer to finish the diagram-preview setup."
}

install_java_userlocal() {
  have curl || { warn "curl required to download a user-local JDK"; return 1; }
  local os arch
  read -r os arch <<<"$(detect_os_arch)"
  local dest="$TOOLS_DIR/jdk"
  mkdir -p "$TOOLS_DIR"
  if [[ -x "$dest/bin/java" ]]; then
    tools_path_prepend "$dest/bin"
    tools_env_add "export JAVA_HOME=\"$dest\""
    ok "java present (user-local $dest)"
    return
  fi
  note "downloading Temurin JDK 17 to $dest (user-local, no sudo)..."
  local url tmp tarball top
  url="https://api.adoptium.net/v3/binary/latest/17/ga/${os}/${arch}/jdk/hotspot/normal/eclipse?project=jdk"
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" RETURN
  if ! curl -fsSL "$url" -o "$tmp/jdk.tgz"; then
    warn "Failed to download Temurin JDK 17."
    return 1
  fi
  tar -xzf "$tmp/jdk.tgz" -C "$tmp"
  top="$(find "$tmp" -maxdepth 1 -type d -name 'jdk-*' | head -1)"
  if [[ -z "$top" || ! -x "$top/bin/java" ]]; then
    warn "JDK archive did not contain bin/java"
    return 1
  fi
  rm -rf "$dest"
  mv "$top" "$dest"
  tools_path_prepend "$dest/bin"
  tools_env_add "export JAVA_HOME=\"$dest\""
  if ! have java; then
    warn "User-local JDK installed at $dest but java is not on PATH"
    return 1
  fi
  ok "java installed user-local ($dest)"
}

# --- Graphviz / dot (PlantUML non-sequence diagrams) ---
ensure_graphviz() {
  if have dot; then
    ok "dot present ($(dot -V 2>&1 | head -1))"
    return
  fi
  note "graphviz (dot) not found — installing for PlantUML diagrams..."
  case "$PKG" in
    brew)   pkg_install graphviz || true ;;
    apt)    pkg_install graphviz || true ;;
    dnf)    pkg_install graphviz || true ;;
    pacman) pkg_install graphviz || true ;;
    zypper) pkg_install graphviz || true ;;
  esac
  hash -r 2>/dev/null || true
  if have dot; then
    ok "dot installed"
    return
  fi
  install_graphviz_userlocal && return
  # Graphviz only affects non-sequence PlantUML diagrams — degrade, don't die.
  warn "Graphviz 'dot' could not be installed (no sudo, and the user-local extraction failed) — some PlantUML diagram types will not render."
  note "Install it later (Debian/Ubuntu: sudo apt-get install graphviz) and re-run this installer."
}

install_graphviz_userlocal() {
  local dest="$TOOLS_DIR/graphviz"
  local bin_dir="$dest/usr/bin"
  if [[ -x "$bin_dir/dot" ]]; then
    expose_userlocal_graphviz "$dest"
    if have dot && dot -V >/dev/null 2>&1; then
      ok "dot present (user-local $bin_dir/dot)"
      return
    fi
  fi

  # Debian/Ubuntu: download .debs + recursive Depends and extract (no sudo).
  # Package SONAMEs change across releases (libgvc6 vs libgvc7, etc.).
  if have apt-get && have apt-cache && have dpkg-deb; then
    note "extracting graphviz packages user-local into $dest..."
    local debdir="$TOOLS_DIR/debs-graphviz"
    mkdir -p "$debdir" "$dest"
    # Resolve package names dynamically from apt metadata.
    local -a pkgs=()
    local line dep
    pkgs+=(graphviz)
    while IFS= read -r line; do
      # apt-cache depends lines look like: "  Depends: libgvc7"
      dep="$(printf '%s\n' "$line" | sed -n 's/^[[:space:]]*Depends:[[:space:]]*//p')"
      [[ -n "$dep" ]] || continue
      # Skip alternatives / debconf virtuals / libc
      case "$dep" in
        *\|*|libc6|libc6_*|libstdc++*|libgcc*|base-files|fonts-* ) continue ;;
      esac
      # Strip version operators: "libfoo (>= 1)" → libfoo
      dep="${dep%% *}"
      dep="${dep%%:*}"; # drop :any
      pkgs+=("$dep")
    done < <(apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts \
      --no-breaks --no-replaces --no-enhances graphviz 2>/dev/null | head -200)

    # Also pull common Graphviz plugin packages when present in the index.
    local plug
    for plug in libgvplugin-core8 libgvplugin-dot-layout8 libgvplugin-gd8 \
                libgvplugin-pango8 libgvplugin-neato-layout8; do
      if apt-cache show "$plug" >/dev/null 2>&1; then
        pkgs+=("$plug")
      fi
    done

    # Unique package list
    local -a uniq=()
    local p seen
    for p in "${pkgs[@]}"; do
      seen=0
      for u in "${uniq[@]+"${uniq[@]}"}"; do
        [[ "$u" == "$p" ]] && { seen=1; break; }
      done
      [[ $seen -eq 0 ]] && uniq+=("$p")
    done

    if (cd "$debdir" && apt-get download "${uniq[@]}" >/dev/null 2>&1); then
      local deb
      for deb in "$debdir"/*.deb; do
        [[ -f "$deb" ]] || continue
        dpkg-deb -x "$deb" "$dest" 2>/dev/null || true
      done
      if [[ -x "$bin_dir/dot" ]]; then
        expose_userlocal_graphviz "$dest"
        if have dot && dot -V >/dev/null 2>&1; then
          ok "dot installed user-local ($bin_dir/dot)"
          return
        fi
        # If wrapper failed, surface ldd clues in a soft warn then fall through to die.
        warn "user-local dot extracted but failed to run (missing libs?)"
      fi
    else
      warn "apt-get download of graphviz deps failed (offline or no universe mirror?)"
    fi
  fi
  return 1
}

expose_userlocal_graphviz() {
  local dest="$1"
  local bin_dir="$dest/usr/bin"
  local lib_dir=""
  # Prefer multiarch lib dir when present.
  if [[ -d "$dest/usr/lib/x86_64-linux-gnu" ]]; then
    lib_dir="$dest/usr/lib/x86_64-linux-gnu"
  elif [[ -d "$dest/usr/lib/aarch64-linux-gnu" ]]; then
    lib_dir="$dest/usr/lib/aarch64-linux-gnu"
  elif [[ -d "$dest/usr/lib" ]]; then
    lib_dir="$dest/usr/lib"
  fi
  mkdir -p "$TOOLS_BIN"

  # Register Graphviz plugins into configN (required after unpacking .debs without dpkg).
  if [[ -n "$lib_dir" && -d "$lib_dir/graphviz" && -x "$bin_dir/dot" ]]; then
    LD_LIBRARY_PATH="$lib_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
      GVBINDIR="$lib_dir/graphviz" \
      "$bin_dir/dot" -c >/dev/null 2>&1 || true
  fi

  # Wrapper so consumers only need TOOLS_BIN on PATH (sets LD_LIBRARY_PATH).
  cat > "$TOOLS_BIN/dot" <<EOF
#!/usr/bin/env bash
set -euo pipefail
LIB="$lib_dir"
BIN="$bin_dir"
if [[ -n "\$LIB" ]]; then
  export LD_LIBRARY_PATH="\$LIB\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
  # Graphviz plugins live under lib/graphviz
  export GVBINDIR="\$LIB/graphviz"
fi
exec "\$BIN/dot" "\$@"
EOF
  chmod +x "$TOOLS_BIN/dot"
  # Also expose sibling layout engines commonly invoked as `dot` alternatives.
  local eng
  for eng in neato fdp sfdp twopi circo; do
    if [[ -x "$bin_dir/$eng" && ! -e "$TOOLS_BIN/$eng" ]]; then
      cat > "$TOOLS_BIN/$eng" <<EOF
#!/usr/bin/env bash
set -euo pipefail
LIB="$lib_dir"
BIN="$bin_dir"
if [[ -n "\$LIB" ]]; then
  export LD_LIBRARY_PATH="\$LIB\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
  export GVBINDIR="\$LIB/graphviz"
fi
exec "\$BIN/$eng" "\$@"
EOF
      chmod +x "$TOOLS_BIN/$eng"
    fi
  done
  tools_path_prepend "$TOOLS_BIN"
  tools_env_add "export GRAPHVIZ_DOT=\"$TOOLS_BIN/dot\""
  if [[ -n "$lib_dir" ]]; then
    tools_env_add "export LD_LIBRARY_PATH=\"$lib_dir\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}\""
    tools_env_add "export GVBINDIR=\"$lib_dir/graphviz\""
  fi
}

# --- PlantUML (jar + wrapper) ---
find_plantuml_bin() {
  local c
  for c in \
    "${PLANTUML_SH:-}" \
    "$TOOLS_DIR/plantuml.sh" \
    "$HOME/tools/plantuml.sh" \
    "$HOME/.local/bin/plantuml" \
    "/usr/local/bin/plantuml" \
    "/usr/bin/plantuml"
  do
    [[ -n "$c" && -f "$c" && -x "$c" ]] && { printf '%s\n' "$c"; return 0; }
  done
  if have plantuml; then
    command -v plantuml
    return 0
  fi
  return 1
}

ensure_plantuml() {
  local existing
  if existing="$(find_plantuml_bin 2>/dev/null)"; then
    ok "plantuml present ($existing)"
    tools_env_add "export PLANTUML_SH=\"$existing\""
    return
  fi

  note "PlantUML not found — installing..."
  # Distro package when available (often pulls Java; Graphviz may be recommended only).
  case "$PKG" in
    brew)   pkg_install plantuml || true ;;
    apt)    pkg_install plantuml || true ;;
    dnf)    pkg_install plantuml || true ;;
    pacman) pkg_install plantuml || true ;;
    zypper) pkg_install plantuml || true ;;
  esac
  hash -r 2>/dev/null || true
  if existing="$(find_plantuml_bin 2>/dev/null)"; then
    ok "plantuml installed ($existing)"
    tools_env_add "export PLANTUML_SH=\"$existing\""
    return
  fi

  if install_plantuml_userlocal; then
    return
  fi
  # PlantUML is the diagram-preview renderer only — degrade, don't die.
  warn "PlantUML could not be installed (no sudo, and the user-local jar download failed) — diagram preview will not work."
  note "Install it later (Debian/Ubuntu: sudo apt-get install plantuml) and re-run this installer."
}

install_plantuml_userlocal() {
  have curl || { warn "curl required to download PlantUML"; return 1; }
  have java || { warn "java required before PlantUML jar install"; return 1; }
  mkdir -p "$TOOLS_DIR" "$TOOLS_BIN" "$HOME/.local/bin"
  local jar="$TOOLS_DIR/plantuml.jar"
  local wrap="$TOOLS_DIR/plantuml.sh"
  local ver="1.2024.7"
  local url="https://github.com/plantuml/plantuml/releases/download/v${ver}/plantuml-${ver}.jar"

  if [[ ! -f "$jar" ]]; then
    note "downloading PlantUML ${ver} jar to $jar..."
    if ! curl -fsSL "$url" -o "$jar"; then
      # Fallback: latest redirect from plantuml.com
      if ! curl -fsSL "https://github.com/plantuml/plantuml/releases/latest/download/plantuml.jar" -o "$jar"; then
        warn "Failed to download plantuml.jar."
        return 1
      fi
    fi
  fi

  # Portable wrapper: prefers java on PATH / JAVA_HOME, jar next to the script.
  cat > "$wrap" <<'EOF'
#!/usr/bin/env bash
# PlantUML render wrapper (user-local install).
# Usage:
#   plantuml.sh <file.puml> [format]     # format: svg (default) | png | both
#   plantuml.sh -tsvg <file.puml>        # passthrough to java -jar
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JAR="${PLANTUML_JAR:-$ROOT/plantuml.jar}"

resolve_java() {
  if [[ -n "${JAVA_HOME:-}" && -x "$JAVA_HOME/bin/java" ]]; then
    printf '%s\n' "$JAVA_HOME/bin/java"
    return
  fi
  if command -v java >/dev/null 2>&1; then
    command -v java
    return
  fi
  local c
  for c in "$ROOT/jdk/bin/java" "$HOME/.bizagent/tools/jdk/bin/java"; do
    if [[ -x "$c" ]]; then
      printf '%s\n' "$c"
      return
    fi
  done
  echo "java not found (install a JRE 17+ or set JAVA_HOME)" >&2
  exit 1
}

JAVA="$(resolve_java)"
[[ -f "$JAR" ]] || { echo "PlantUML jar not found at $JAR" >&2; exit 1; }

# Prefer installer-provided Graphviz wrapper / GRAPHVIZ_DOT.
if [[ -n "${GRAPHVIZ_DOT:-}" && -x "$GRAPHVIZ_DOT" ]]; then
  export GRAPHVIZ_DOT
elif [[ -x "$HOME/.bizagent/tools/bin/dot" ]]; then
  export GRAPHVIZ_DOT="$HOME/.bizagent/tools/bin/dot"
  export PATH="$HOME/.bizagent/tools/bin:$PATH"
fi

DOT_ARGS=()
if [[ -n "${GRAPHVIZ_DOT:-}" && -x "$GRAPHVIZ_DOT" ]]; then
  DOT_ARGS=(-graphvizdot "$GRAPHVIZ_DOT")
fi

if [[ $# -eq 0 ]]; then
  echo "Usage: plantuml.sh <file.puml> [svg|png|both]" >&2
  exit 1
fi

if [[ "$1" == -* ]]; then
  exec "$JAVA" -jar "$JAR" ${DOT_ARGS[@]+"${DOT_ARGS[@]}"} "$@"
fi

PUML="$1"
FMT="${2:-svg}"
case "$FMT" in
  svg)  "$JAVA" -jar "$JAR" ${DOT_ARGS[@]+"${DOT_ARGS[@]}"} -tsvg "$PUML" ;;
  png)  "$JAVA" -jar "$JAR" ${DOT_ARGS[@]+"${DOT_ARGS[@]}"} -tpng "$PUML" ;;
  both)
    "$JAVA" -jar "$JAR" ${DOT_ARGS[@]+"${DOT_ARGS[@]}"} -tsvg "$PUML"
    "$JAVA" -jar "$JAR" ${DOT_ARGS[@]+"${DOT_ARGS[@]}"} -tpng "$PUML"
    ;;
  *)    echo "Unknown format: $FMT (use svg|png|both)" >&2; exit 1 ;;
esac
EOF
  chmod +x "$wrap"

  # PATH convenience: plantuml → wrapper
  ln -sfn "$wrap" "$TOOLS_BIN/plantuml"
  ln -sfn "$wrap" "$HOME/.local/bin/plantuml" 2>/dev/null || true
  tools_path_prepend "$TOOLS_BIN"
  tools_path_prepend "$HOME/.local/bin"
  tools_env_add "export PLANTUML_SH=\"$wrap\""
  tools_env_add "export PLANTUML_JAR=\"$jar\""

  if ! find_plantuml_bin >/dev/null; then
    warn "PlantUML wrapper written to $wrap but not discoverable"
    return 1
  fi
  ok "plantuml installed user-local ($wrap)"
}

validate_source() {
  local source="$1"
  case "$source" in
    ''|'-'*)
      die "BIZAGENT_SOURCE must be a local path, file:// URL, http(s) URL, ssh:// URL, or scp-style git URL."
      ;;
    file://*|https://*|http://*|ssh://*)
      return
      ;;
    *://*)
      die "Unsupported BIZAGENT_SOURCE URL scheme. Use file://, https://, http://, ssh://, a local path, or scp-style git URL."
      ;;
    *@*:*)
      return
      ;;
  esac
  if [[ -e "$source" ]]; then
    return
  fi
  die "BIZAGENT_SOURCE local path does not exist: $source"
}

install_cli() {
  local bin="$1" method="$2" target="$3"
  have "$bin" && return
  note "installing $bin..."
  local install_failed=0

  case "$method" in
    curl)
      # Capture curl-piped-bash failures explicitly.
      if ! curl -fsSL "$target" | bash; then
        die "Failed to download or run the $bin installer from $target. Check your network connection and try again."
      fi
      for p in "$HOME/.local/bin" "$HOME/.claude/bin" "$HOME/.grok/bin"; do
        [[ -d "$p" ]] && export PATH="$p:$PATH"
      done
      ;;
    npm)
      ensure_npm
      # Try a global install first; fall back to a user-writable prefix on EACCES.
      local npm_out npm_exit
      npm_out=$(npm install -g "$target" 2>&1)
      npm_exit=$?
      if [[ $npm_exit -ne 0 ]]; then
        if echo "$npm_out" | grep -qiE "EACCES|permission denied"; then
          warn "Global npm install failed (permission denied). Retrying with --prefix=\$HOME/.npm-global ..."
          local npm_global="$HOME/.npm-global"
          mkdir -p "$npm_global"
          if npm install -g --prefix "$npm_global" "$target" 2>&1; then
            export PATH="$npm_global/bin:$PATH"
            note "Installed to $npm_global/bin — add this to your shell profile to make it permanent:"
            note "  export PATH=\"\$HOME/.npm-global/bin:\$PATH\""
          else
            install_failed=1
            die "Failed to install $bin even with --prefix=$npm_global.\nTry adding npm-global to your PATH:\n  export PATH=\"\$HOME/.npm-global/bin:\$PATH\"\nOr use sudo: sudo npm install -g $target"
          fi
        else
          install_failed=1
          printf "%s\n" "$npm_out" >&2
          die "Failed to install $bin via npm. If you see an EACCES error above, try:\n  npm install -g --prefix=\$HOME/.npm-global $target\nThen add to your shell profile:\n  export PATH=\"\$HOME/.npm-global/bin:\$PATH\""
        fi
      fi
      ;;
  esac
  hash -r 2>/dev/null || true
  if ! have "$bin"; then
    if [[ $install_failed -eq 1 ]]; then
      die "Installation of $bin failed. See error messages above for details."
    else
      die "$bin was installed but not found on PATH. Try opening a new terminal and re-running this installer, or manually add the install directory to your PATH."
    fi
  fi
  ok "$bin installed"
}

# Default LLM provider for new hubs (bizagent-agent is always the runtime).
# Override with BIZAGENT_PROVIDER=openai|venice|openrouter|grok
select_default_provider() {
  if [[ -n "${BIZAGENT_PROVIDER:-}" ]]; then
    # Non-interactive: respect the env override.
    SELECTED_PROVIDER="${BIZAGENT_PROVIDER}"
    case "$SELECTED_PROVIDER" in
      grok|chatgpt|claude|gemini|venice|ollama) ;;
      xai) SELECTED_PROVIDER="grok" ;;
      openai|codex) SELECTED_PROVIDER="chatgpt" ;;
      openrouter) SELECTED_PROVIDER="claude" ;;
      agy) SELECTED_PROVIDER="gemini" ;;
      *)
        die "Unknown BIZAGENT_PROVIDER=$SELECTED_PROVIDER — valid values: grok, chatgpt, claude, gemini, venice, ollama (aliases: xai, openai, codex, openrouter, agy)."
        ;;
    esac
  else
    # Interactive: let the user pick a provider (default venice).
    # Prefer /dev/tty so piping the installer still works when a real terminal exists.
    printf "\nChoose an LLM provider for the hub:\n"
    printf "  1) venice\n  2) grok\n  3) chatgpt\n  4) claude\n  5) gemini\n  6) ollama\n"
    _provider_choice=""
    if [[ -r /dev/tty ]]; then
      read -r -p "  Select provider [1-6, default 1 (venice)]: " _provider_choice </dev/tty || true
    else
      # No TTY (fully non-interactive pipe without BIZAGENT_PROVIDER): default venice.
      _provider_choice="1"
    fi
    case "${_provider_choice:-1}" in
      2|grok)    SELECTED_PROVIDER="grok" ;;
      3|chatgpt) SELECTED_PROVIDER="chatgpt" ;;
      4|claude)  SELECTED_PROVIDER="claude" ;;
      5|gemini)  SELECTED_PROVIDER="gemini" ;;
      6|ollama)  SELECTED_PROVIDER="ollama" ;;
      *)         SELECTED_PROVIDER="venice" ;;
    esac
  fi
  # Legacy vars still set for older install paths that reference SELECTED_CLI
  SELECTED_CLI="bizagent-agent"
  SELECTED_PROMPT_FLAG="-f"
  SELECTED_YOLO_FLAG="-y"
  ok "LLM runtime: bizagent-agent · default provider: $SELECTED_PROVIDER"

  # If the user doesn't already have their API key, now is the time to grab it:
  # the install will NOT complete until a valid key is entered at the next step.
  if [[ -z "${BIZAGENT_API_KEY:-}" ]]; then
    note "If you don't already have an API key for ${SELECTED_PROVIDER:-venice}, grab it now —"
    note "the next step requires it and the install will not finish until a valid key is entered."
  fi
}

# Map provider → primary API key env var for .bizagent/env
api_key_var_for_cli() {
  case "$1" in
    grok|xai) echo "XAI_API_KEY" ;;
    chatgpt|openai|codex) echo "OPENAI_API_KEY" ;;
    claude) echo "ANTHROPIC_API_KEY" ;;
    openrouter) echo "OPENROUTER_API_KEY" ;;
    gemini|agy) echo "GEMINI_API_KEY" ;;

    venice) echo "VENICE_API_KEY" ;;
    ollama) echo "OLLAMA_API_KEY" ;;
    *) echo "XAI_API_KEY" ;;
  esac
}

# Provider → OpenAI-compatible endpoint + a cheap model for the hello check.
provider_hello_endpoint() {
  case "$1" in
    grok|xai)        echo "https://api.x.ai/v1|grok-4.3" ;;
    chatgpt|openai|codex) echo "https://api.openai.com/v1|gpt-5.4-mini" ;;
    claude)          echo "https://api.anthropic.com/v1/|claude-haiku-4-5-20251001" ;;
    openrouter)      echo "https://openrouter.ai/api/v1|anthropic/claude-sonnet-4" ;;
    gemini|agy)      echo "https://generativelanguage.googleapis.com/v1beta/openai/|gemini-2.5-flash-lite" ;;
    venice)          echo "https://api.venice.ai/api/v1|deepseek-v4-flash-0731" ;;
    ollama)          echo "http://127.0.0.1:11434/v1|llama3.2" ;;
    *)               echo "" ;;
  esac
}

# Send a tiny 'hello' prompt to the LLM to confirm the API key works before
# proceeding. Returns 0 on success, 1 on failure. Skips (returns 0) when the
# provider endpoint is unknown or curl is unavailable — never blocks install.
validate_api_key() {
  local provider="$1" key="$2"
  local ep base model code
  ep="$(provider_hello_endpoint "$provider")"
  [[ -z "$ep" ]] && return 0
  base="${ep%%|*}"; model="${ep#*|}"
  base="${base%/}"
  if ! have curl; then
    warn "curl not found — skipping API key validation"
    return 0
  fi
  code="$(curl -sS -o /dev/null -w '%{http_code}' \
    -X POST "$base/chat/completions" \
    -H "Authorization: Bearer $key" \
    -H "Content-Type: application/json" \
    -d "{\"model\":\"$model\",\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}],\"max_tokens\":1}" 2>/dev/null)"
  [[ "$code" == "200" ]]
}

prompt_api_key() {
  SELECTED_API_KEY_VAR="$(api_key_var_for_cli "${SELECTED_PROVIDER:-venice}")"
  SELECTED_API_KEY=""

  # Keyless providers (local Ollama) need no API key — the runtime falls back.
  if [[ "${SELECTED_PROVIDER:-}" == "ollama" ]]; then
    note "Ollama is local and needs no API key — skipping (the runtime handles it automatically)."
    return
  fi

  # Non-interactive / CI: BIZAGENT_API_KEY wins when set.
  if [[ -n "${BIZAGENT_API_KEY:-}" ]]; then
    if [[ -z "$SELECTED_API_KEY_VAR" ]]; then
      SELECTED_API_KEY_VAR="XAI_API_KEY"
    fi
    SELECTED_API_KEY="$BIZAGENT_API_KEY"
    ok "Using BIZAGENT_API_KEY for $SELECTED_API_KEY_VAR (will write .bizagent/env)"
    if ! validate_api_key "$SELECTED_PROVIDER" "$SELECTED_API_KEY"; then
      die "BIZAGENT_API_KEY was rejected by $SELECTED_PROVIDER (provider hello-check failed). Nothing was written to .bizagent/env — fix the key and re-run the installer."
    fi
    return
  fi

  if [[ -z "$SELECTED_API_KEY_VAR" ]]; then
    note "No standard API-key variable — put keys in $INSTALL_DIR/.bizagent/env later."
    return
  fi

  # Already present in the installer shell (e.g. headless export before curl|bash).
  local existing="${!SELECTED_API_KEY_VAR:-}"
  if [[ -n "$existing" ]]; then
    local save
    if have_tty; then
      clear_screen_for_onboarding
      read -r -p "  $SELECTED_API_KEY_VAR is set in this shell. Save it to .bizagent/env for the hub? [Y/n]: " save </dev/tty
      save="${save:-Y}"
    else
      # Headless install with an exported provider key: default to saving it
      # (the documented non-interactive path) instead of dying on /dev/tty.
      save="Y"
      note "No terminal attached — saving $SELECTED_API_KEY_VAR from the environment to .bizagent/env."
    fi
    if [[ "$save" =~ ^[Yy] ]]; then
      SELECTED_API_KEY="$existing"
      ok "Will write $SELECTED_API_KEY_VAR to .bizagent/env"
    else
      note "Leaving .bizagent/env without $SELECTED_API_KEY_VAR (hub must inherit the key another way)."
    fi
    return
  fi

  # No terminal and no key handed to us: the prompt loop below cannot run.
  # Fail with instructions instead of cryptic "/dev/tty" errors.
  if ! have_tty; then
    die "No API key provided and no terminal is available to prompt for one.
Hand the key to the installer through its environment, e.g.:

  curl -fsSL https://raw.githubusercontent.com/OddbeakerLLC/bizagent/main/install.sh | BIZAGENT_API_KEY=yourkey bash

or export BIZAGENT_API_KEY (or the provider key, e.g. XAI_API_KEY) before
running the installer. Note: 'BIZAGENT_API_KEY=... curl ... | bash' does NOT
work — the variable prefix applies to curl, not to the installer."
  fi

  clear_screen_for_onboarding
  printf "\n${BOLD}API key for provider %s${NC}\n" "${SELECTED_PROVIDER:-venice}"
  warn "An incorrectly entered API key will prevent completing the installation."
  note "Hub turns need $SELECTED_API_KEY_VAR in .bizagent/env (sourced by control-plane + hub-daemon)."
  note "Paste the key (input hidden). It is required — installation cannot finish without it."
  local key=""
  # -r: raw; -s: silent. Read from /dev/tty so curl|bash still works.
  # Loop until a non-empty key that passes a live 'hello' check is entered
  # (required for the hub to run turns — keeps the install error-free).
  while true; do
    read -r -s -p "  $SELECTED_API_KEY_VAR (required): " key </dev/tty
    printf "\n"
    if [[ -z "$key" ]]; then
      warn "API key is required — an empty or incorrect key will prevent completing the installation. Please enter it."
      continue
    fi
    if validate_api_key "$SELECTED_PROVIDER" "$key"; then
      break
    fi
    warn "That API key was rejected by the provider. Please re-enter it."
    key=""
  done
  SELECTED_API_KEY="$key"
  ok "$SELECTED_API_KEY_VAR validated and will be written to .bizagent/env (mode 600)"
}

# Seed cli.json (LLM provider catalog + fixed _runtime). Runtime is always bizagent-agent.
write_cli_json() {
  local dest="$INSTALL_DIR/cli.json"
  local src="$INSTALL_DIR/cli.json.example"
  local provider="${SELECTED_PROVIDER:-venice}"

  if [[ ! -f "$dest" ]]; then
    if [[ -f "$src" ]]; then
      cp "$src" "$dest"
      ok "cli.json seeded from example (provider catalog)"
    else
      cat > "$dest" <<'EOF'
{
  "_runtime": {
    "executable": "scripts/bizagent-agent",
    "promptFlag": "-f",
    "flags": { "extra": "-y" }
  },
  "venice": {
    "label": "Venice",
    "baseURL": "https://api.venice.ai/api/v1",
    "keyEnv": "VENICE_API_KEY",
    "models": ["z-ai-glm-5-3-flash"]
  },
  "grok": {
    "label": "Grok (xAI)",
    "baseURL": "https://api.x.ai/v1",
    "keyEnv": "XAI_API_KEY",
    "models": ["grok-4.5"]
  },
  "openai": {
    "label": "OpenAI",
    "baseURL": "https://api.openai.com/v1",
    "keyEnv": "OPENAI_API_KEY",
    "models": ["gpt-4o"]
  }
}
EOF
      ok "cli.json written (built-in provider catalog)"
    fi
  fi

  if ! python3 - "$dest" "$provider" <<'PY'
import json, sys
path, provider = sys.argv[1:3]
try:
    d = json.load(open(path))
except Exception:
    d = {}
if not isinstance(d, dict):
    d = {}
if "_runtime" not in d or not isinstance(d.get("_runtime"), dict):
    d["_runtime"] = {
        "executable": "scripts/bizagent-agent",
        "promptFlag": "-f",
        "flags": {"extra": "-y"},
    }
# Ensure selected provider exists as a minimal entry
if provider not in d or not isinstance(d.get(provider), dict):
    defaults = {
        "grok": {"label": "Grok", "baseURL": "https://api.x.ai/v1", "keyEnv": "XAI_API_KEY", "models": ["grok-4.5"]},
        "chatgpt": {"label": "ChatGPT", "baseURL": "https://api.openai.com/v1", "keyEnv": "OPENAI_API_KEY", "models": ["gpt-5.4", "gpt-5.4-mini", "gpt-4o"]},
        "claude": {"label": "Claude", "baseURL": "https://api.anthropic.com/v1/", "keyEnv": "ANTHROPIC_API_KEY", "models": ["claude-sonnet-4-6", "claude-opus-5", "claude-sonnet-4"]},
        "gemini": {"label": "Gemini", "baseURL": "https://generativelanguage.googleapis.com/v1beta/openai/", "keyEnv": "GEMINI_API_KEY", "models": ["gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.0-flash"]},
        "venice": {"label": "Venice", "baseURL": "https://api.venice.ai/api/v1", "keyEnv": "VENICE_API_KEY", "models": ["z-ai-glm-5-3-flash", "z-ai-glm-5-3", "zai-org-glm-5-2", "zai-org-glm-5-1", "zai-org-glm-5", "kimi-k3", "kimi-k3-fast-api", "kimi-k2-7-code", "kimi-k2-6", "kimi-k2-5", "deepseek-v3.2", "deepseek-v4-flash-0731", "deepseek-v4-pro-0813", "qwen-3-8-27b", "qwen-3-8-2-4t-a95b", "qwen3-5-9b", "google-gemma-4-31b-it"]},
        "ollama": {"label": "Ollama (local)", "baseURL": "http://127.0.0.1:11434/v1", "keyEnv": "OLLAMA_API_KEY", "optionalKey": True, "models": ["llama3.2"]},
        "openrouter": {"label": "OpenRouter", "baseURL": "https://openrouter.ai/api/v1", "keyEnv": "OPENROUTER_API_KEY", "models": ["anthropic/claude-sonnet-4"]},
    }
    d[provider] = defaults.get(provider, {"label": provider, "baseURL": "https://api.x.ai/v1", "keyEnv": "XAI_API_KEY", "models": []})
json.dump(d, open(path, "w"), indent=2)
open(path, "a").write("\n")
print("ok")
PY
  then
    die "Could not ensure cli.json provider catalog (python seed failed) — the runtime may fail until cli.json has a '$provider' entry. Fix cli.json and re-run the installer."
  else
    ok "cli.json has provider '$provider' (runtime: bizagent-agent)"
  fi

  # Install root (control-plane) deps if present — e.g. `ws` for the web UI.
  if [[ -f "$INSTALL_DIR/package.json" ]]; then
    if command -v npm >/dev/null 2>&1; then
      (cd "$INSTALL_DIR" && npm install --silent) \
        && ok "control-plane npm dependencies installed" \
        || die "control-plane npm install failed (hard dependency). Re-run it manually, then re-run the installer: cd $INSTALL_DIR && npm install"
    fi
  fi

  # Install agent-runtime deps if present
  if [[ -f "$INSTALL_DIR/agent-runtime/package.json" ]]; then
    if command -v npm >/dev/null 2>&1; then
      (cd "$INSTALL_DIR/agent-runtime" && npm install --silent) \
        && ok "agent-runtime npm dependencies installed" \
        || die "agent-runtime npm install failed (hard dependency). Re-run it manually, then re-run the installer: cd $INSTALL_DIR/agent-runtime && npm install"
    fi
    chmod +x "$INSTALL_DIR/scripts/bizagent-agent" "$INSTALL_DIR/agent-runtime/bin/bizagent-agent" 2>/dev/null || true
  fi
}

# Ask (or take BIZAGENT_AUTO_UPDATE) whether nightly may auto-upgrade framework code.
# Default: manual-only (false). Choice is written to registry.json settings.auto_update.
SELECTED_AUTO_UPDATE="false"

prompt_auto_update() {
  # Non-interactive override
  if [[ -n "${BIZAGENT_AUTO_UPDATE:-}" ]]; then
    case "${BIZAGENT_AUTO_UPDATE}" in
      1|true|TRUE|yes|YES|on|ON)
        SELECTED_AUTO_UPDATE="true"
        ok "auto-update: enabled (BIZAGENT_AUTO_UPDATE) — nightly may run scripts/upgrade.sh"
        ;;
      0|false|FALSE|no|NO|off|OFF)
        SELECTED_AUTO_UPDATE="false"
        ok "auto-update: manual-only (BIZAGENT_AUTO_UPDATE)"
        ;;
      *)
        warn "Unknown BIZAGENT_AUTO_UPDATE=$BIZAGENT_AUTO_UPDATE — defaulting to manual-only"
        SELECTED_AUTO_UPDATE="false"
        ;;
    esac
    return
  fi

  # No TTY: safe default
  if [[ ! -r /dev/tty ]] || [[ -n "${BIZAGENT_NONINTERACTIVE:-}" ]]; then
    SELECTED_AUTO_UPDATE="false"
    ok "auto-update: manual-only (non-interactive default)"
    note "Change later: registry.json → settings.auto_update true|false"
    return
  fi

  clear_screen_for_onboarding
  step "Framework updates"
  note "BizAgent can pull framework upgrades from the public repo (OddbeakerLLC/bizagent)."
  note "Upgrades never overwrite registry.json, cli.json, agents/, company/, or mail."
  note "Default is manual-only — you (or PTL) run scripts/upgrade.sh when ready."
  printf "\n"
  printf "  ${BOLD}1)${NC} Manual only ${DIM}(recommended default)${NC}\n"
  printf "  ${BOLD}2)${NC} Automatic ${DIM}(nightly may run upgrade when appropriate)${NC}\n"
  printf "\n"
  local choice=""
  while true; do
    read -r -p "  Choose [1/2] (default 1): " choice </dev/tty || choice="1"
    choice="${choice:-1}"
    case "$choice" in
      1|m|M|manual|Manual)
        SELECTED_AUTO_UPDATE="false"
        ok "auto-update: manual-only"
        break
        ;;
      2|a|A|auto|Auto|automatic|Automatic)
        SELECTED_AUTO_UPDATE="true"
        ok "auto-update: enabled (nightly may run scripts/upgrade.sh)"
        break
        ;;
      *)
        warn "Enter 1 (manual) or 2 (automatic)"
        ;;
    esac
  done
}

# Seed operator registry.json; set settings.hub_agent.provider to the default LLM.
# registry.json is gitignored; the public repo only ships registry.example.json.
write_registry_seed() {
  local dest="$INSTALL_DIR/registry.json"
  local src="$INSTALL_DIR/registry.example.json"
  local provider="${SELECTED_PROVIDER:-venice}"
  local auto_update="${SELECTED_AUTO_UPDATE:-false}"

  if [[ ! -f "$dest" ]]; then
    if [[ ! -f "$src" ]]; then
      die "registry.example.json missing from the source checkout — the control plane needs a registry.json. Re-clone the repo (BIZAGENT_SOURCE) and re-run the installer."
    fi
    if ! python3 - "$src" "$dest" "$provider" "$auto_update" <<'PY'
import json, sys
src, dest, provider, auto_update = sys.argv[1:5]
d = json.load(open(src))
d["org"] = ""
d["products"] = []
d["cross_product_edges"] = []
# Drop the example MCP server — a fresh install ships no servers; industry
# templates (scripts/apply-template.sh) add real ones and set enabled=true.
mcp = d.get("settings", {}).get("mcp")
if isinstance(mcp, dict):
    mcp["servers"] = []
    mcp["enabled"] = False
if "hub" in d and isinstance(d["hub"], dict):
    d["hub"]["name"] = "BizAgent"
settings = d.setdefault("settings", {})
settings["auto_update"] = auto_update.strip().lower() in ("1", "true", "yes", "on")
hub_agent = settings.setdefault("hub_agent", {})
hub_agent["provider"] = provider
hub_agent["cliName"] = provider  # legacy alias
# Provider first-model defaults (must match cli.json.example / PROVIDER_CATALOG).
PROVIDER_DEFAULT_MODEL = {
    "grok": "grok-4.5",
    "chatgpt": "gpt-5.4",
    "openai": "gpt-4o",
    "claude": "claude-sonnet-4-6",
    "gemini": "gemini-2.5-flash",
    "venice": "z-ai-glm-5-3-flash",
    "ollama": "llama3.2",
    "openrouter": "anthropic/claude-sonnet-4",
}
default_model = PROVIDER_DEFAULT_MODEL.get(provider, "")
# The example ships a provider-default model (z-ai-glm-5-3-flash) — replace it
# (or fill the gap) with the selected provider's default so installs don't
# inherit another provider's model.
if default_model and (not str(hub_agent.get("model") or "").strip()
                      or hub_agent.get("model") in ("grok-4.5", "z-ai-glm-5-3-flash")):
    hub_agent["model"] = default_model
# Product agents need an explicit default too (no silent runtime fallback).
# Replace example-default artifacts (grok-4.5 / z-ai-glm-5-3-flash) with the
# selected provider's default; keep any other operator value.
models = settings.setdefault("models", {})
cur_default = str(models.get("agent_default") or "").strip()
if default_model and (not cur_default or cur_default in ("grok-4.5", "z-ai-glm-5-3-flash")):
    models["agent_default"] = default_model
json.dump(d, open(dest, "w"), indent=2)
open(dest, "a").write("\n")
PY
    then
      if cp "$src" "$dest" 2>/dev/null; then
        fail "REGISTRY SEED DEGRADED: python seed failed — registry.json is a full example copy (example products/settings included). Inspect $dest and remove the example entries before adding real products."
      else
        die "Could not seed registry.json (python seed failed and $src could not be copied). Place a writable registry.json at $dest and re-run the installer."
      fi
    else
      ok "registry.json seeded (empty products, hub_agent.provider=$provider, auto_update=$auto_update)"
    fi
  else
    # Existing registry: ensure hub provider + auto_update preference are set.
    if ! python3 - "$dest" "$provider" "$auto_update" <<'PY'
import json, sys
path, provider, auto_update = sys.argv[1:4]
d = json.load(open(path))
settings = d.setdefault("settings", {})
# Only set auto_update when missing so re-install over existing clone keeps operator choice
# unless they explicitly passed BIZAGENT_AUTO_UPDATE (SELECTED already resolved).
# Installer always writes the choice from this run when key was prompted/env-set.
settings["auto_update"] = auto_update.strip().lower() in ("1", "true", "yes", "on")
hub_agent = settings.setdefault("hub_agent", {})
current = (hub_agent.get("provider") or hub_agent.get("cliName") or hub_agent.get("cli") or "").strip()
legacy_map = {"claude": "openrouter", "codex": "openai", "agy": "openrouter", "bizagent-agent": provider or "grok", "xai": "grok"}
if current:
    current = legacy_map.get(current, current)
    hub_agent["provider"] = current
    hub_agent["cliName"] = current
else:
    hub_agent["provider"] = provider
    hub_agent["cliName"] = provider
final_provider = hub_agent.get("provider") or provider
PROVIDER_DEFAULT_MODEL = {
    "grok": "grok-4.5",
    "chatgpt": "gpt-5.4",
    "openai": "gpt-4o",
    "claude": "claude-sonnet-4-6",
    "gemini": "gemini-2.5-flash",
    "venice": "z-ai-glm-5-3-flash",
    "ollama": "llama3.2",
    "openrouter": "anthropic/claude-sonnet-4",
}
default_model = PROVIDER_DEFAULT_MODEL.get(final_provider, "")
# Replace (or fill) the hub model when it is empty or still an example-default
# artifact (grok-4.5 / z-ai-glm-5-3-flash); keep any other operator value.
if default_model and (not str(hub_agent.get("model") or "").strip()
                      or hub_agent.get("model") in ("grok-4.5", "z-ai-glm-5-3-flash")):
    hub_agent["model"] = default_model
# Seed agent_default when missing/empty or still an example-default artifact
# (grok-4.5 / z-ai-glm-5-3-flash); never clobber any other operator choice.
models = settings.setdefault("models", {})
cur_default = str(models.get("agent_default") or "").strip()
if default_model and (not cur_default or cur_default in ("grok-4.5", "z-ai-glm-5-3-flash")):
    models["agent_default"] = default_model
json.dump(d, open(path, "w"), indent=2)
open(path, "a").write("\n")
print(settings.get("auto_update"))
PY
    then
      warn "could not set hub_agent.provider / auto_update on existing registry.json"
    else
      ok "registry.json hub_agent.provider + auto_update ensured"
    fi
  fi

  if [[ -f "$INSTALL_DIR/.cli" ]]; then
    note "legacy .cli present — hub provider is in registry.json; .cli is migration-only"
  fi
}

# Persist selected API key (and nothing else) under .bizagent/env — never committed.
write_env_file() {
  mkdir -p "$INSTALL_DIR/.bizagent"
  local env_file="$INSTALL_DIR/.bizagent/env"
  if [[ -z "$SELECTED_API_KEY" || -z "$SELECTED_API_KEY_VAR" ]]; then
    if [[ ! -f "$env_file" ]] && [[ -f "$INSTALL_DIR/.bizagent/env.example" ]]; then
      note "No API key saved. See .bizagent/env.example for the format."
    fi
    write_tools_env_lines
    return
  fi

  # Merge: replace existing KEY= line or append. Preserve other keys/comments.
  if [[ -f "$env_file" ]]; then
    local tmp
    tmp="$(mktemp)"
    # Drop prior lines for this key (exact key= prefix).
    grep -v -E "^${SELECTED_API_KEY_VAR}=" "$env_file" > "$tmp" || true
    printf '%s=%s\n' "$SELECTED_API_KEY_VAR" "$SELECTED_API_KEY" >> "$tmp"
    mv "$tmp" "$env_file"
  else
    cat > "$env_file" <<EOF
# Written by install.sh — never commit this file.
# Sourced by control-plane.sh, hub-daemon, and systemd EnvironmentFile.
${SELECTED_API_KEY_VAR}=${SELECTED_API_KEY}
EOF
  fi
  chmod 600 "$env_file"
  ok "API key written to .bizagent/env ($SELECTED_API_KEY_VAR)"
  write_tools_env_lines
}

# Wire BIZAGENT_LLMAPI_URL into .bizagent/env so live dispatch routes through
# the llmapi REST API by default (llmapi listens on 8788; 8787 is the control
# plane's default). Idempotent: never overwrites an operator-set value.
write_llmapi_env_line() {
  local env_file="$INSTALL_DIR/.bizagent/env"
  [[ -f "$INSTALL_DIR/llmapi.js" ]] || return 0
  mkdir -p "$INSTALL_DIR/.bizagent"
  touch "$env_file"
  chmod 600 "$env_file" 2>/dev/null || true
  if grep -qE '^BIZAGENT_LLMAPI_URL=' "$env_file" 2>/dev/null; then
    ok ".bizagent/env already has BIZAGENT_LLMAPI_URL"
    return 0
  fi
  local port="${LLMAPI_PORT:-8788}"
  printf 'BIZAGENT_LLMAPI_URL=http://127.0.0.1:%s\n' "$port" >> "$env_file"
  ok ".bizagent/env: BIZAGENT_LLMAPI_URL written (dispatch routes through llmapi)"
}

# Append tool PATH / PlantUML / Graphviz exports so control-plane.sh inherits them.
write_tools_env_lines() {
  local env_file="$INSTALL_DIR/.bizagent/env"
  mkdir -p "$INSTALL_DIR/.bizagent"
  if [[ ${#TOOLS_ENV_LINES[@]} -eq 0 ]]; then
    # Still record discovery hints when tools were already on PATH from packages.
    local puml
    if puml="$(find_plantuml_bin 2>/dev/null)"; then
      TOOLS_ENV_LINES+=("export PLANTUML_SH="$puml"")
    fi
    if have dot; then
      TOOLS_ENV_LINES+=("export GRAPHVIZ_DOT="$(command -v dot)"")
    fi
  fi
  [[ ${#TOOLS_ENV_LINES[@]} -eq 0 ]] && return 0
  touch "$env_file"
  chmod 600 "$env_file" 2>/dev/null || true
  local line key
  for line in "${TOOLS_ENV_LINES[@]}"; do
    # Idempotent: drop prior export of same VAR then append.
    key="${line%%=*}"
    key="${key#export }"
    if grep -qE "^export ${key}=" "$env_file" 2>/dev/null; then
      local tmp
      tmp="$(mktemp)"
      grep -v -E "^export ${key}=" "$env_file" > "$tmp" || true
      mv "$tmp" "$env_file"
    fi
    printf '%s
' "$line" >> "$env_file"
  done
  ok "tool paths written to .bizagent/env (PlantUML/Graphviz/Java)"
}

# --- optional oddbeaker-tts (Kokoro) local service ---
# Installs/starts shared daemon on :9201 when possible; prompts for voice;
# persists BIZAGENT_TTS_VOICE in .bizagent/env. Soft-fails so hub install still succeeds.
ensure_oddbeaker_tts() {
  if [[ -n "${BIZAGENT_SKIP_TTS:-}" ]]; then
    ok "skipping oddbeaker-tts (BIZAGENT_SKIP_TTS)"
    return 0
  fi
  local helper=""
  if [[ -x "$INSTALL_DIR/scripts/install-oddbeaker-tts.sh" ]]; then
    helper="$INSTALL_DIR/scripts/install-oddbeaker-tts.sh"
  elif [[ -x "$(dirname "${BASH_SOURCE[0]}")/scripts/install-oddbeaker-tts.sh" ]]; then
    helper="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/install-oddbeaker-tts.sh"
  fi
  if [[ -z "$helper" ]]; then
    warn "install-oddbeaker-tts.sh missing — console TTS will use browser speechSynthesis only"
    note "Later: place oddbeaker-tts on the host and run scripts/install-oddbeaker-tts.sh"
    return 0
  fi
  step "Console TTS (oddbeaker-tts / Kokoro)"
  note "Optional local service on port 9201 (binds 0.0.0.0; advertised at the host's LAN IP so other devices can reach it). UI TTS toggle stays off until you enable it."
  note "One daemon per host — shared with other Oddbeaker products if already running."
  local args=(--hub "$INSTALL_DIR" --yes)
  # Interactive install: prompt for voice when a TTY exists
  if [[ -r /dev/tty ]] && [[ -z "${BIZAGENT_NONINTERACTIVE:-}" ]]; then
    args+=(--prompt-voice)
  fi
  if [[ -n "${BIZAGENT_TTS_VOICE:-}" ]]; then
    args+=(--voice "$BIZAGENT_TTS_VOICE")
  fi
  if [[ -n "${BIZAGENT_TTS_SOURCE:-}" ]]; then
    args+=(--source "$BIZAGENT_TTS_SOURCE")
  fi
  # Do not fail the whole BizAgent install if TTS cannot be built on this host.
  if ! bash "$helper" "${args[@]}"; then
    warn "oddbeaker-tts install reported failure — hub continues; browser TTS fallback remains"
    return 0
  fi
  ok "oddbeaker-tts step finished (voice in .bizagent/env when set)"
}

# --- optional oddbeaker-stt (mic dictation) local service ---
# Installs/starts the shared daemon on 127.0.0.1:9202 when possible; persists
# BIZAGENT_STT_URL in .bizagent/env (never clobbers an existing value).
# Soft-fails so hub install still succeeds — the mic button simply stays
# disabled and chat input keeps working without it.
ensure_oddbeaker_stt() {
  if [[ -n "${BIZAGENT_SKIP_STT:-}" ]]; then
    ok "skipping oddbeaker-stt (BIZAGENT_SKIP_STT)"
    return 0
  fi
  local helper=""
  if [[ -x "$INSTALL_DIR/scripts/install-oddbeaker-stt.sh" ]]; then
    helper="$INSTALL_DIR/scripts/install-oddbeaker-stt.sh"
  elif [[ -x "$(dirname "${BASH_SOURCE[0]}")/scripts/install-oddbeaker-stt.sh" ]]; then
    helper="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/install-oddbeaker-stt.sh"
  fi
  if [[ -z "$helper" ]]; then
    warn "install-oddbeaker-stt.sh missing — mic dictation stays disabled (chat input unaffected)"
    note "Later: place oddbeaker-stt on the host and run scripts/install-oddbeaker-stt.sh"
    return 0
  fi
  step "Console STT (oddbeaker-stt / mic dictation)"
  note "Optional local service on 127.0.0.1:9202 (loopback-only; the control plane proxies it)."
  note "One daemon per host — shared with other Oddbeaker products if already running."
  local args=(--hub "$INSTALL_DIR" --yes)
  if [[ -n "${BIZAGENT_STT_SOURCE:-}" ]]; then
    args+=(--source "$BIZAGENT_STT_SOURCE")
  fi
  # Do not fail the whole BizAgent install if STT cannot be built on this host.
  if ! bash "$helper" "${args[@]}"; then
    warn "oddbeaker-stt install reported failure — hub continues; mic dictation stays disabled"
    return 0
  fi
  ok "oddbeaker-stt step finished (BIZAGENT_STT_URL in .bizagent/env when set)"
}

# --- optional tts-summarizer (two-sentence spoken summaries) local service ---
# Installs/starts the shared sidecar on 127.0.0.1:9203 when possible; configures
# hub-key credential mode (the sidecar reuses the hub's own API key — no
# per-summarizer key) and persists BIZAGENT_TTS_SUMMARIZER_URL in .bizagent/env
# (never clobbers an existing value). Soft-fails so hub install still succeeds —
# the console falls back to its inline spoken summary without it.
ensure_tts_summarizer() {
  if [[ -n "${BIZAGENT_SKIP_TTS_SUMMARIZER:-}" ]]; then
    ok "skipping tts-summarizer (BIZAGENT_SKIP_TTS_SUMMARIZER)"
    return 0
  fi
  local helper=""
  if [[ -x "$INSTALL_DIR/scripts/install-tts-summarizer.sh" ]]; then
    helper="$INSTALL_DIR/scripts/install-tts-summarizer.sh"
  elif [[ -x "$(dirname "${BASH_SOURCE[0]}")/scripts/install-tts-summarizer.sh" ]]; then
    helper="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scripts/install-tts-summarizer.sh"
  fi
  if [[ -z "$helper" ]]; then
    warn "install-tts-summarizer.sh missing — spoken summaries fall back to the inline two-sentence extract"
    note "Later: place tts-summarizer on the host and run scripts/install-tts-summarizer.sh"
    return 0
  fi
  step "Spoken summaries (tts-summarizer sidecar)"
  note "Optional local service on 127.0.0.1:9203 (loopback-only; the control plane proxies it)."
  note "Uses the hub's own API key (hub credential mode) — no separate key to configure."
  local args=(--hub "$INSTALL_DIR" --yes)
  if [[ -n "${BIZAGENT_TTS_SUMMARIZER_SOURCE:-}" ]]; then
    args+=(--source "$BIZAGENT_TTS_SUMMARIZER_SOURCE")
  fi
  # Do not fail the whole BizAgent install if the sidecar cannot be built here.
  if ! bash "$helper" "${args[@]}"; then
    warn "tts-summarizer install reported failure — hub continues; inline spoken summary remains"
    return 0
  fi
  ok "tts-summarizer step finished (BIZAGENT_TTS_SUMMARIZER_URL in .bizagent/env when set)"
}

# --- out-of-process health watchdog (survival instinct) ---
# Installs the systemd user timer (or cron fallback) for scripts/health-probe.sh
# so the operator does not have to run scripts/install-health-timer.sh by hand.
# Soft-fails: prints the one command to run if auto-enable is impossible here.
ensure_health_timer() {
  if [[ -n "${BIZAGENT_SKIP_HEALTH_TIMER:-}" ]]; then
    ok "skipping health probe timer (BIZAGENT_SKIP_HEALTH_TIMER)"
    return 0
  fi
  local helper="$INSTALL_DIR/scripts/install-health-timer.sh"
  if [[ ! -f "$helper" ]]; then
    warn "install-health-timer.sh missing — out-of-process health probe not installed"
    note "Later: bash scripts/install-health-timer.sh (from the hub directory)"
    return 0
  fi
  step "Health watchdog"
  note "Out-of-process probe every 2 min (systemd user timer, cron fallback)."
  if bash "$helper" "$INSTALL_DIR"; then
    ok "health probe timer installed and enabled"
  else
    warn "could not enable the health probe timer automatically (no systemd user session?)"
    note "Enable it with one command:"
    note "  bash $INSTALL_DIR/scripts/install-health-timer.sh $INSTALL_DIR"
  fi
}

# --- WSL shell-open autostart (Windows installs) -----------------------------
# Same marker/hook as install/install.sh and scripts/upgrade.sh — all three
# paths install the identical guarded block, so re-runs never duplicate.
# The one-liner installer (curl … | bash, what install.ps1 runs inside Ubuntu)
# previously skipped this entirely: only the repo-internal installer and
# upgrade.sh installed the hook, so a fresh Windows install did not start the
# hub when WSL launched.
ensure_wsl_autostart() {
  if [[ "$(uname -s)" != "Linux" ]] || ! grep -qiE "(microsoft|wsl)" /proc/version 2>/dev/null; then
    return 0
  fi
  if [[ -n "${BIZAGENT_SKIP_WSL_AUTOSTART:-}" ]]; then
    ok "skipping WSL autostart hook (BIZAGENT_SKIP_WSL_AUTOSTART)"
    return 0
  fi
  step "WSL auto-start"
  local starter="$INSTALL_DIR/scripts/wsl-cp-autostart.sh"
  if [[ ! -f "$starter" ]]; then
    warn "scripts/wsl-cp-autostart.sh missing — WSL shell-open autostart hook not installed"
    return 0
  fi
  chmod +x "$starter" 2>/dev/null || true
  local marker="# bizagent-cp-autostart"
  local hook="bash \"$INSTALL_DIR/scripts/wsl-cp-autostart.sh\" >/dev/null 2>&1"
  local rc hooked=0
  for rc in "$HOME/.bashrc" "$HOME/.zshrc" "$HOME/.profile"; do
    [[ -f "$rc" ]] || continue
    if ! grep -qF "$marker" "$rc" 2>/dev/null; then
      { echo ""; echo "$marker (idempotent - do not duplicate)"; echo "$hook"; } >> "$rc"
    fi
    hooked=1
  done
  if [[ "$hooked" -ne 1 ]]; then
    warn "no shell profile found (~/.bashrc, ~/.zshrc, ~/.profile) — WSL autostart hook not installed"
    return 0
  fi
  ok "WSL autostart hook added to your shell profile — the control plane starts when a WSL shell opens"
}

# --- scheduled jobs: nightly + weekly cron lines (always installed) ----------
# Decision 2026-12-16: NOT optional — the nightly pass (mail routing, pruning,
# short-term memory promotion, optional auto-upgrade) and the weekly Knowledge
# Stack refresh depend on them. scripts/install-crons.sh is idempotent, reads
# the schedule from registry.json, verifies the lines after writing, and doubles
# as the repair script for existing installs (re-run it any time).
# Fallback when cron is unavailable: systemd --user timers running the same
# nightly/weekly commands as the cron lines, with the schedule read from
# registry.json. Requires a working systemd user session; returns 1 otherwise.
install_scheduled_timers_systemd() {
  command -v systemctl >/dev/null 2>&1 || return 1
  systemctl --user status >/dev/null 2>&1 || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  local sched
  sched="$(python3 - "$INSTALL_DIR/registry.json" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("23:00\tsunday\t01:00"); raise SystemExit
s = d.get("settings", {}) or {}
ks = d.get("knowledge_stack", {}) or s.get("knowledge_stack", {}) or {}
print("%s\t%s\t%s" % (s.get("nightly_time", "23:00"), ks.get("refresh_day", "sunday"), ks.get("refresh_time", "01:00")))
PY
)" || return 1
  local nightly_time weekly_day weekly_time
  nightly_time="$(printf '%s' "$sched" | cut -f1)"
  weekly_day="$(printf '%s' "$sched" | cut -f2)"
  weekly_time="$(printf '%s' "$sched" | cut -f3)"
  local dow
  case "$(printf '%s' "$weekly_day" | tr '[:upper:]' '[:lower:]')" in
    monday|mon|1)    dow=Mon ;;
    tuesday|tue|2)   dow=Tue ;;
    wednesday|wed|3) dow=Wed ;;
    thursday|thu|4)  dow=Thu ;;
    friday|fri|5)    dow=Fri ;;
    saturday|sat|6)  dow=Sat ;;
    *)               dow=Sun ;;
  esac
  [[ "$nightly_time" =~ ^([0-1]?[0-9]|2[0-3]):[0-5][0-9]$ ]] || nightly_time="23:00"
  [[ "$weekly_time" =~ ^([0-1]?[0-9]|2[0-3]):[0-5][0-9]$ ]] || weekly_time="01:00"
  local unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  mkdir -p "$unit_dir" "$INSTALL_DIR/logs"
  local name cal exec_line
  for name in nightly weekly; do
    if [[ "$name" == "nightly" ]]; then
      cal="*-*-* ${nightly_time}:00"
      exec_line="$INSTALL_DIR/scripts/run-agent.sh \"Follow NIGHTLY.md exactly.\" >> $INSTALL_DIR/logs/nightly.log 2>&1"
    else
      cal="$dow *-*-* ${weekly_time}:00"
      exec_line="$INSTALL_DIR/scripts/weekly-refresh.sh >> $INSTALL_DIR/logs/weekly.log 2>&1"
    fi
    cat > "$unit_dir/bizagent-$name.service" <<EOF
[Unit]
Description=BizAgent $name job

[Service]
Type=oneshot
ExecStart=/bin/bash -c '$exec_line'
EOF
    cat > "$unit_dir/bizagent-$name.timer" <<EOF
[Unit]
Description=BizAgent $name schedule

[Timer]
OnCalendar=$cal
Persistent=true
Unit=bizagent-$name.service

[Install]
WantedBy=timers.target
EOF
  done
  systemctl --user daemon-reload || return 1
  systemctl --user enable --now bizagent-nightly.timer bizagent-weekly.timer || return 1
  return 0
}

ensure_scheduled_crons() {
  if [[ -n "${BIZAGENT_SKIP_CRONS:-}" ]]; then
    ok "skipping nightly/weekly cron lines (BIZAGENT_SKIP_CRONS)"
    return 0
  fi
  local helper="$INSTALL_DIR/scripts/install-crons.sh"
  if [[ ! -f "$helper" ]]; then
    warn "scripts/install-crons.sh missing — nightly/weekly cron lines not installed"
    note "Later: bash scripts/install-crons.sh (from the hub directory)"
    return 0
  fi
  step "Scheduled jobs"
  note "Nightly maintenance + weekly Knowledge Stack refresh (always installed)."
  if bash "$helper" "$INSTALL_DIR"; then
    ok "nightly + weekly cron lines installed and verified"
  elif install_scheduled_timers_systemd; then
    ok "cron unavailable — nightly + weekly jobs installed as systemd --user timers instead"
  else
    warn "scheduled jobs could not be installed/verified (no cron and no systemd --user session, or cron verification failed) — the hub runs fine without them; nightly maintenance and the weekly Knowledge Stack refresh just will not fire automatically."
    note "Later: install cron if missing (Debian/Ubuntu: sudo apt-get install cron) and re-run to repair: bash $helper $INSTALL_DIR"
  fi
}

# --- optional industry template (vertical configuration) ---
# Runs AFTER registry.json is seeded so the template merges into a real registry.
# On success the registry has products, so the first-run seed treats the hub as
# configured (non-destructive welcome — no re-interview).
apply_industry_template() {
  if [[ -z "$TEMPLATE_SLUG" ]]; then
    return 0
  fi
  step "Industry template ($TEMPLATE_SLUG)"
  local args=(--template "$TEMPLATE_SLUG" --hub "$INSTALL_DIR")
  if [[ -n "$ANSWERS_FILE" ]]; then
    args+=(--answers "$ANSWERS_FILE")
    note "unattended answers: $ANSWERS_FILE"
  fi
  if ! bash "$INSTALL_DIR/scripts/apply-template.sh" "${args[@]}"; then
    die "Industry template '$TEMPLATE_SLUG' failed to apply. Fix the issue above and re-run, or install without --template."
  fi
  ok "hub configured for '$TEMPLATE_SLUG'"
}

# --- clone + handoff ---
DEFAULT_DIR="$HOME/bizagent"
BIZAGENT_SOURCE_EXPLICIT=0
if [[ -n "${BIZAGENT_SOURCE:-}" ]]; then
  BIZAGENT_SOURCE_EXPLICIT=1
fi
BIZAGENT_SOURCE="${BIZAGENT_SOURCE:-https://github.com/OddbeakerLLC/bizagent.git}"

choose_dir() {
  INSTALL_DIR="${BIZAGENT_DIR:-$DEFAULT_DIR}"

  # Refuse to nest a fresh clone inside an existing operational hub (running
  # install.sh from inside a hub with a relative BIZAGENT_DIR used to create
  # <hub>/bizagent/ — a full nested clone). A hub is a git repo with
  # registry.json + control-plane/. Installing INTO the hub dir itself is
  # still allowed (existing-clone / reinstall paths below).
  local nest_check="$INSTALL_DIR"
  [[ "$nest_check" = /* ]] || nest_check="$PWD/$nest_check"
  local ancestor="$nest_check"
  while :; do
    ancestor="$(dirname "$ancestor")"
    [[ "$ancestor" = "/" || "$ancestor" = "." ]] && break
    if [[ -d "$ancestor/.git" && -f "$ancestor/registry.json" && -d "$ancestor/control-plane" ]]; then
      die "Refusing to install inside an existing bizagent hub: $ancestor looks like a hub (registry.json + control-plane/). Running the installer here would nest a clone inside it. Set BIZAGENT_DIR to a fresh path outside the hub."
    fi
  done

  if [[ -d "$INSTALL_DIR" ]] && [[ ! -d "$INSTALL_DIR/.git" ]]; then
    # H1 guard (2026-11-15 review): never wipe a non-empty directory that does
    # not look like a prior bizagent install/partial clone without an explicit
    # opt-in. A typo'd BIZAGENT_DIR (e.g. $HOME) must not be destroyed.
    local wipe_dir_nonempty=0 wipe_dir_marker=0 wipe_reply=""
    [[ -n "$(ls -A "$INSTALL_DIR" 2>/dev/null)" ]] && wipe_dir_nonempty=1
    [[ -f "$INSTALL_DIR/install.sh" || -f "$INSTALL_DIR/AGENT.md" ]] && wipe_dir_marker=1
    if [[ "$wipe_dir_nonempty" == "1" && "$wipe_dir_marker" == "0" ]]; then
      if [[ "${BIZAGENT_REINSTALL:-}" == "1" ]]; then
        warn "BIZAGENT_REINSTALL=1: wiping non-bizagent directory $INSTALL_DIR"
      elif [[ -t 0 ]]; then
        clear_screen_for_onboarding
        read -r -p "$INSTALL_DIR exists, is not empty, and is not a bizagent install. DELETE it and install here? [y/N] " wipe_reply
        [[ "$wipe_reply" =~ ^[Yy]$ ]] || die "Refusing to delete $INSTALL_DIR. Set BIZAGENT_DIR to a fresh path, or BIZAGENT_REINSTALL=1 to force."
      else
        die "$INSTALL_DIR exists, is not empty, and is not a bizagent install — refusing to delete it. Set BIZAGENT_DIR to a fresh path, or BIZAGENT_REINSTALL=1 to force."
      fi
    fi
    if pgrep -f "bizagent-control-plane" >/dev/null 2>&1; then
      note "Stopping running control plane..."
      pkill -f "bizagent-control-plane" 2>/dev/null || true
      sleep 1
    fi
    note "Clearing $INSTALL_DIR (no .git found)..."
    rm -rf "$INSTALL_DIR"
  fi
  if [[ -d "$INSTALL_DIR/.git" ]] && [[ -n "${BIZAGENT_REINSTALL:-}" ]]; then
    if ! ([[ -f "$INSTALL_DIR/AGENT.md" ]] && grep -qi "bizagent" "$INSTALL_DIR/AGENT.md" 2>/dev/null); then
      die "$INSTALL_DIR has a .git but isn't a bizagent clone — refusing to wipe. Unset BIZAGENT_REINSTALL or set BIZAGENT_DIR to a fresh path."
    fi
    if pgrep -f "bizagent-control-plane" >/dev/null 2>&1; then
      note "Stopping running control plane..."
      pkill -f "bizagent-control-plane" 2>/dev/null || true
      sleep 1
    fi
    note "Wiping existing clone for reinstall..."
    rm -rf "$INSTALL_DIR"
  fi
  if [[ -e "$INSTALL_DIR" ]]; then
    if [[ -d "$INSTALL_DIR/.git" ]] && [[ -f "$INSTALL_DIR/AGENT.md" ]] && grep -qi "bizagent" "$INSTALL_DIR/AGENT.md" 2>/dev/null; then
      if [[ "$BIZAGENT_SOURCE_EXPLICIT" == "1" ]]; then
        die "$INSTALL_DIR already exists and BIZAGENT_SOURCE is set. Remove it or set BIZAGENT_DIR to a fresh path so the requested source is tested."
      fi
      warn "$INSTALL_DIR already exists — using existing clone."
      ALREADY_CLONED=1
      return
    fi
    die "$INSTALL_DIR exists and isn't a bizagent clone. If you deleted it while the control plane was running, try: pkill -f bizagent-control-plane && rm -rf '$INSTALL_DIR' — then re-run."
  fi
  # Ensure parent directory is writable before attempting clone.
  local parent_dir
  parent_dir=$(dirname "$INSTALL_DIR")
  if [[ ! -d "$parent_dir" ]]; then
    if ! mkdir -p "$parent_dir" 2>/dev/null; then
      die "Cannot create $parent_dir. Check that you have write permission and try again, or set BIZAGENT_DIR to a different path."
    fi
  elif [[ ! -w "$parent_dir" ]]; then
    die "Cannot write to $parent_dir. Set BIZAGENT_DIR to a directory you can write to and try again."
  fi
  ALREADY_CLONED=0
}

clone_repo() {
  [[ "$ALREADY_CLONED" == "1" ]] && return
  validate_source "$BIZAGENT_SOURCE"
  # USB-stick bundles: a repo tarball (made with `tar czf bizagent-bundle.tgz`
  # from a clone, .git included) is extracted to a temp dir and cloned from
  # there — no internet needed for the framework itself (model/API access still
  # requires connectivity).
  local tar_src=""
  case "$BIZAGENT_SOURCE" in
    *.tar.gz|*.tgz)
      if [[ -f "$BIZAGENT_SOURCE" ]]; then
        tar_src="$BIZAGENT_SOURCE"
      fi
      ;;
  esac
  if [[ -n "$tar_src" ]]; then
    have tar || die "tar is required to extract the bundle tarball: $tar_src"
    local extract_dir
    extract_dir="$(mktemp -d "${TMPDIR:-/tmp}/bizagent-bundle.XXXXXX")"
    note "extracting bundle $tar_src ..."
    if ! tar -xzf "$tar_src" -C "$extract_dir"; then
      rm -rf "$extract_dir"
      die "Failed to extract bundle tarball: $tar_src"
    fi
    # The repo root is whichever extracted dir holds AGENT.md (bundle may or may
    # not have a top-level directory).
    local repo_dir
    if [[ -f "$extract_dir/AGENT.md" ]]; then
      repo_dir="$extract_dir"
    else
      repo_dir="$(find "$extract_dir" -maxdepth 2 -name AGENT.md -print -quit 2>/dev/null | xargs -r dirname)"
    fi
    if [[ -z "$repo_dir" || ! -d "$repo_dir/.git" ]]; then
      rm -rf "$extract_dir"
      die "Bundle tarball does not contain a bizagent git checkout (expected a directory with .git and AGENT.md): $tar_src"
    fi
    BIZAGENT_SOURCE="$repo_dir"
    ok "bundle extracted to $repo_dir"
  fi
  note "cloning bizagent into $INSTALL_DIR..."
  local clone_err=""
  if ! clone_err="$(git clone --quiet -- "$BIZAGENT_SOURCE" "$INSTALL_DIR" 2>&1)"; then
    rm -rf "$INSTALL_DIR" 2>/dev/null || true
    clone_err="$(printf '%s' "$clone_err" | tr '\n' ' ' | cut -c1-300)"
    die "Failed to clone bizagent into $INSTALL_DIR. Check that BIZAGENT_SOURCE is reachable and that you have write permission to the directory.${clone_err:+ git said: $clone_err}"
  fi
  ok "cloned"
}

# Sever the public framework remote so ops data can never push there. Advise a
# private hub remote for nightly commit/push of registry, journals, KS, etc.
detach_framework_remote() {
  if [[ ! -x "$INSTALL_DIR/scripts/detach-framework-remote.sh" ]]; then
    warn "detach-framework-remote.sh missing — remove public origin manually before first commit"
    return
  fi
  step "Detach public framework remote"
  local detach_err=""
  if ! detach_err="$(bash "$INSTALL_DIR/scripts/detach-framework-remote.sh" "$INSTALL_DIR" 2>&1)"; then
    warn "could not detach the public framework remote automatically — do it manually before the first commit:"
    note "  git -C \"$INSTALL_DIR\" remote remove origin"
    [[ -n "$detach_err" ]] && printf '%s\n' "$detach_err" | sed 's/^/    /'
    return
  fi
  ok "framework remote detached (or none found); private hub remote recommended — see message above"
}

# Print "PID<TAB>CMD" when a process that is NOT the bizagent control plane
# holds the port; return 0 in that case, 1 otherwise (nothing listening, or
# our own control plane). Tries ss, then lsof, then fuser — whichever exists.
find_port_squatter() {
  local port="$1" pid="" line=""
  if command -v ss >/dev/null 2>&1; then
    line="$(ss -lptnH "sport = :$port" 2>/dev/null | head -n 1)"
    if [[ -n "$line" ]]; then
      pid="$(printf '%s' "$line" | grep -oE 'pid=[0-9]+' | head -n 1 | cut -d= -f2)"
      if [[ -z "$pid" ]]; then
        # A listener exists but we lack permission to see its pid.
        printf 'unknown\ta process holding port %s (no permission to identify it — try: sudo ss -lptn "sport = :%s")\n' "$port" "$port"
        return 0
      fi
    fi
  fi
  if [[ -z "$pid" ]] && command -v lsof >/dev/null 2>&1; then
    pid="$(lsof -t -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | head -n 1)"
  fi
  if [[ -z "$pid" ]] && command -v fuser >/dev/null 2>&1; then
    pid="$(fuser "$port"/tcp 2>/dev/null | tr -s ' \t' '\n' | head -n 1)"
  fi
  [[ -n "$pid" ]] || return 1
  local cmd=""
  cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
  [[ -n "$cmd" ]] || cmd="$(ps -p "$pid" -o args= 2>/dev/null || true)"
  [[ -n "$cmd" ]] || cmd="(pid $pid, command unknown)"
  if [[ "$cmd" == *bizagent-control-plane* ]]; then return 1; fi
  printf '%s\t%s\n' "$pid" "$cmd"
}

# Verify the console actually answers HTTP 200 on / before any URL is printed.
# A raw TCP connect is not proof the console is serving: a 404 means either the
# control plane's public/ assets are missing or the responder is not our
# control plane (a foreign process squatting on the port). Without curl the
# TCP verdict stands; anything other than HTTP 200 stops the install instead
# of printing a dead URL.
verify_console_http() {
  local port="$1" http_code squatter reason=""
  http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "http://localhost:$port/" 2>/dev/null || echo 000)"
  if [[ "$http_code" == "200" ]]; then
    ok "control plane serving HTTP on port $port (HTTP 200)"
    return 0
  fi
  if [[ "$http_code" == "000" ]]; then
    reason="Port $port accepted the connection but the control plane did not answer HTTP"
  else
    reason="Port $port answered HTTP $http_code on / — the console must answer HTTP 200"
  fi
  if squatter="$(find_port_squatter "$port")"; then
    reason+="; the port is held by another process (pid ${squatter%%$'\t'*}: ${squatter#*$'\t'}) — it is not the BizAgent control plane"
  elif [[ "$http_code" != "000" ]]; then
    reason+="; the control plane's public/ assets may be missing or corrupted"
  fi
  warn "$reason — not printing the URL."
  if [[ -f "$INSTALL_DIR/logs/control-plane-server.log" ]]; then
    note "Last log lines ($INSTALL_DIR/logs/control-plane-server.log):"
    tail -n 15 "$INSTALL_DIR/logs/control-plane-server.log" 2>/dev/null | sed 's/^/    | /' || true
  fi
  note "Fix the issue above and re-run the installer, or start manually:"
  note "  bash $INSTALL_DIR/scripts/control-plane.sh start $INSTALL_DIR"
  return 1
}

handoff() {
  local port
  port=$(python3 - "$INSTALL_DIR/registry.json" <<'PY' 2>/dev/null || echo "8787"
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    print(d.get('settings', {}).get('control_plane', {}).get('port', 8787))
except Exception:
    print(8787)
PY
)
  port="${port:-8787}"
  # BIZAGENT_PORT overrides the registry port for the control plane itself
  # (control-plane/lib/config.js) — the wait + printed URL must follow it.
  port="${BIZAGENT_PORT:-$port}"

  # First-run inbox + Welcome conversation seed BEFORE control-plane start so
  # the first UI load can show the short PTL bubble (and TTS can speak it).
  step "First-run readiness"
  if [[ -x "$INSTALL_DIR/scripts/seed-first-run.sh" ]]; then
    bash "$INSTALL_DIR/scripts/seed-first-run.sh" "$INSTALL_DIR" || true
  else
    warn "scripts/seed-first-run.sh missing — no first-run welcome seed"
  fi

  # A foreign process squatting on the port must never get a BizAgent URL
  # printed for it: name it here, before the control plane even starts.
  step "Port check"
  local squatter
  if squatter="$(find_port_squatter "$port")"; then
    die "Port $port is already held by another process (pid ${squatter%%$'\t'*}: ${squatter#*$'\t'}) — it is not the BizAgent control plane. Stop that process or pick another port (BIZAGENT_PORT=<port>) and re-run the installer."
  fi
  ok "port $port is not held by a foreign process"

  step "Starting BizAgent"
  local cp_start_rc=0
  bash "$INSTALL_DIR/scripts/control-plane.sh" start "$INSTALL_DIR" || cp_start_rc=$?

  note "Waiting for port $port..."
  local i=0
  while (( i < 10 )); do
    if (echo >/dev/tcp/localhost/"$port") 2>/dev/null; then
      break
    fi
    sleep 1
    i=$(( i + 1 ))
  done

  if ! (echo >/dev/tcp/localhost/"$port") 2>/dev/null; then
    warn "Control plane did not respond on port $port within 10s — install did not finish cleanly."
    if [[ -f "$INSTALL_DIR/logs/control-plane-server.log" ]]; then
      note "Last log lines ($INSTALL_DIR/logs/control-plane-server.log):"
      tail -n 15 "$INSTALL_DIR/logs/control-plane-server.log" 2>/dev/null | sed 's/^/    | /' || true
    fi
    note "Fix the issue above and re-run the installer, or start manually:"
    note "  bash $INSTALL_DIR/scripts/control-plane.sh start $INSTALL_DIR"
    exit 1
  fi
  ok "control plane answering on port $port"

  # A raw TCP connect is not proof the console is actually serving — verify a
  # real HTTP 200 on / before pointing the user's browser at the URL. Without
  # curl the TCP verdict stands; anything else stops the install instead of
  # printing a dead URL.
  if have curl; then
    verify_console_http "$port" || exit 1
  fi

  # Verify the WSL shell-open autostart path end-to-end: run the exact command
  # the shell hook will run. With the control plane already up it is a silent
  # no-op — but a clean exit proves the hook's command works on this install.
  if [[ "$(uname -s)" == "Linux" ]] && grep -qiE "(microsoft|wsl)" /proc/version 2>/dev/null \
     && [[ -z "${BIZAGENT_SKIP_WSL_AUTOSTART:-}" ]]; then
    if bash "$INSTALL_DIR/scripts/wsl-cp-autostart.sh" >/dev/null 2>&1; then
      ok "WSL autostart verified: the shell-open hook command runs clean with the control plane up"
    else
      warn "WSL autostart hook command failed — check $INSTALL_DIR/logs/control-plane-server.log"
    fi
  fi

  # llmapi probe: with BIZAGENT_LLMAPI_URL configured (fresh installs write it
  # into .bizagent/env) every agent LLM call routes through llmapi — a dead
  # llmapi must not pass as a healthy install.
  local llmapi_url=""
  if [[ -f "$INSTALL_DIR/.bizagent/env" ]]; then
    llmapi_url="$(grep -E '^BIZAGENT_LLMAPI_URL=' "$INSTALL_DIR/.bizagent/env" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d '"\t\r\n ' || true)"
  fi
  if [[ -n "$llmapi_url" ]] && have curl; then
    local llmapi_code
    llmapi_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "${llmapi_url%/}/health" 2>/dev/null || echo 0)"
    if [[ "$llmapi_code" != "200" ]]; then
      warn "llmapi not reachable at ${llmapi_url%/}/health (HTTP ${llmapi_code:-no answer}) — agent LLM calls will fail (502 llmapi unreachable)."
      if [[ -f "$INSTALL_DIR/logs/llmapi.log" ]]; then
        note "Last log lines ($INSTALL_DIR/logs/llmapi.log):"
        tail -n 10 "$INSTALL_DIR/logs/llmapi.log" 2>/dev/null | sed 's/^/    | /' || true
      fi
      note "Start it: bash $INSTALL_DIR/scripts/llmapi.sh start $INSTALL_DIR · log: $INSTALL_DIR/logs/llmapi.log"
      exit 1
    fi
    ok "llmapi answering at ${llmapi_url%/}/health"
  fi

  # The final call-to-action gets its own blank screen: clear the terminal
  # right before printing it so it is not buried at the tail of the install
  # output. Degrades gracefully — when output is piped, clear is missing, or
  # there is no terminal, the instructions simply print after a separator.
  if [[ -t 1 ]]; then
    if command -v clear >/dev/null 2>&1; then
      clear 2>/dev/null || true
    else
      printf '\033[2J\033[H' 2>/dev/null || true
    fi
  else
    printf '\n%s\n' "───────────────────────────────────────────────"
  fi

  printf "\n${BOLD}BizAgent is installed and running.${NC}\n\n"
  printf "${BOLD}Now it's your turn: open your web browser, paste this link, and finish the onboarding process:${NC}\n\n"
  printf "  ${BOLD}http://localhost:%s${NC}\n\n" "$port"

  if command -v xdg-open >/dev/null 2>&1; then
    xdg-open "http://localhost:$port" 2>/dev/null &
  elif command -v open >/dev/null 2>&1; then
    open "http://localhost:$port"
  fi

  exit 0
}

# --- main ---
TEMPLATE_SLUG="${BIZAGENT_TEMPLATE:-}"
ANSWERS_FILE="${BIZAGENT_ANSWERS:-}"

usage() {
  cat <<'EOF'
Usage: install.sh [--template <slug>] [--answers <file.json>]

  --template <slug>   Configure the hub for an industry vertical after install
                      (templates/industries/<slug>.json). Equivalent env var:
                      BIZAGENT_TEMPLATE=<slug>
  --answers <file>    JSON object of template variable answers for unattended
                      installs (door-to-door: pre-fill before the site visit).
                      Equivalent env var: BIZAGENT_ANSWERS=<file>
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --template)  TEMPLATE_SLUG="${2:-}"; shift 2 ;;
    --template=*) TEMPLATE_SLUG="${1#*=}"; shift ;;
    --answers)   ANSWERS_FILE="${2:-}"; shift 2 ;;
    --answers=*) ANSWERS_FILE="${1#*=}"; shift ;;
    -h|--help)   usage; exit 0 ;;
    *) die "Unknown option: $1 (supported: --template <slug>, --answers <file.json>, --help)" ;;
  esac
done

if [[ -n "$ANSWERS_FILE" && ! -f "$ANSWERS_FILE" ]]; then
  die "--answers file not found: $ANSWERS_FILE"
fi

# --- privilege self-adaptation ------------------------------------------------
# One-liner contract: the same `curl … | bash` works no matter what you are.
#   root                  → make sure the hard deps (git, curl, python3) exist
#                           system-wide, create the dedicated 'bizagent' user
#                           (once), and re-exec this installer as that user so
#                           nothing root-owned lands in the hub directory.
#   regular user + sudo   → proceed; missing packages install via sudo
#                           (passwordless or tty prompt, see can_install_pkgs).
#   regular user, no sudo → proceed fully user-local: Node via nvm, JDK 17 via
#                           the Temurin tarball, Graphviz via deb extraction,
#                           PlantUML via the jar — all under $HOME/.bizagent.
# Escape hatch: BIZAGENT_ALLOW_ROOT=1 installs as root in place (containers).
CANONICAL_INSTALL_URL="https://raw.githubusercontent.com/OddbeakerLLC/bizagent/main/install.sh"

maybe_reexec_as_bizagent() {
  [[ "$(id -u)" -eq 0 ]] || return 0
  if [[ -n "${BIZAGENT_ALLOW_ROOT:-}" ]]; then
    warn "BIZAGENT_ALLOW_ROOT=1 — installing as root in place (no dedicated user)."
    return 0
  fi
  step "Running as root — switching to a dedicated '${BIZAGENT_INSTALL_USER:-bizagent}' user"
  # Root phase: the hard requirements must exist system-wide (root needs no
  # sudo for this); everything else the bizagent user installs user-local.
  local -a missing=()
  have git || missing+=(git)
  have curl || missing+=(curl)
  have python3 || missing+=(python3)
  # curl needs a CA bundle for the HTTPS re-download (a Recommends on
  # Debian/Ubuntu — skipped by --no-install-recommends).
  [[ -r /etc/ssl/certs/ca-certificates.crt ]] || missing+=(ca-certificates)
  # Node's official Linux binaries link libatomic — minimal containers often
  # lack it and a user-local Node would then install but not run.
  if [[ "$PKG" != "brew" ]] && ! (ldconfig -p 2>/dev/null | grep -q 'libatomic\.so'); then
    case "$PKG" in
      apt)          missing+=(libatomic1) ;;
      dnf|zypper)   missing+=(libatomic) ;;
      pacman)       missing+=(gcc-libs) ;;
    esac
  fi
  if [[ "${#missing[@]}" -gt 0 ]]; then
    note "installing hard requirements as root: ${missing[*]}"
    case "$PKG" in
      apt)    apt-get update -qq || true; apt-get install -y --no-install-recommends "${missing[@]}" || true ;;
      dnf)    dnf install -y -q "${missing[@]}" || true ;;
      pacman) pacman -S --noconfirm "${missing[@]}" || true ;;
      zypper) zypper --non-interactive install "${missing[@]}" || true ;;
      brew)   : ;;
    esac
  fi
  local c
  for c in git curl python3; do
    have "$c" || die "As root I could not install '$c' (a hard requirement). Install it manually and re-run this installer."
  done
  # Dedicated user: create it if missing. Fully non-interactive — no password
  # prompt, no GECOS questions (useradd -c sets the full name; the account
  # stays passwordless/locked, which is all the installer needs).
  local install_user="${BIZAGENT_INSTALL_USER:-bizagent}"
  local install_user_gecos="${BIZAGENT_INSTALL_USER_GECOS:-agent PTL}"
  if ! id "$install_user" >/dev/null 2>&1; then
    note "creating the dedicated '$install_user' user (non-interactive — no password or GECOS prompts)..."
    if command -v useradd >/dev/null 2>&1; then
      useradd -m -s /bin/bash -c "$install_user_gecos" "$install_user" 2>/dev/null || true
    fi
    if ! id "$install_user" >/dev/null 2>&1 && command -v adduser >/dev/null 2>&1; then
      adduser --disabled-password --gecos "$install_user_gecos" "$install_user" >/dev/null 2>&1 || true
    fi
  fi
  id "$install_user" >/dev/null 2>&1 || die "Could not create the dedicated '$install_user' user. Create it manually (useradd -m -s /bin/bash $install_user) and re-run, or set BIZAGENT_ALLOW_ROOT=1 to install as root."
  # Re-exec this installer as bizagent. The piped case has no script file —
  # re-download the canonical one-liner (BIZAGENT_* env vars carry over).
  local script=""
  if [[ -f "$0" && -r "$0" && -s "$0" ]]; then
    script="$0"
  else
    # Piped (curl … | bash): no script file exists — re-download it. The
    # canonical URL is what a piped run almost always is; override with
    # BIZAGENT_INSTALLER_URL for mirrors or pinned versions.
    script="$(mktemp /tmp/bizagent-install-XXXXXX.sh)"
    chmod 644 "$script"
    curl -fsSL "${BIZAGENT_INSTALLER_URL:-$CANONICAL_INSTALL_URL}" -o "$script" || die "Could not re-download the installer to re-run as the '$install_user' user."
  fi
  local -a envargs=()
  local var
  for var in "${!BIZAGENT_@}"; do
    [[ "$var" == "BIZAGENT_ALLOW_ROOT" ]] && continue
    envargs+=("$var=${!var}")
  done
  local bu_home
  bu_home="$(getent passwd "$install_user" 2>/dev/null | cut -d: -f6)"
  bu_home="${bu_home:-/home/$install_user}"
  note "handing off to the '$install_user' user — everything from here runs without root..."
  if have sudo; then
    exec sudo -u "$install_user" env HOME="$bu_home" ${envargs[@]+"${envargs[@]}"} bash "$script" "$@"
  elif have runuser; then
    exec runuser -u "$install_user" -- env HOME="$bu_home" ${envargs[@]+"${envargs[@]}"} bash "$script" "$@"
  elif have su; then
    local cmd="env HOME=$(printf '%q' "$bu_home")"
    local a
    for a in ${envargs[@]+"${envargs[@]}"}; do cmd+=" $(printf '%q' "$a")"; done
    cmd+=" bash $(printf '%q' "$script")"
    exec su "$install_user" -c "$cmd"
  fi
  die "No sudo/runuser/su available to switch to the '$install_user' user. Set BIZAGENT_ALLOW_ROOT=1 to install as root instead."
}

main() {
  banner

  step "Checking your system"
  detect_platform
  detect_pkg_manager

  # Self-adapt to the privilege level BEFORE anything else: root hands off to
  # a dedicated 'bizagent' user (created on the spot); regular users proceed
  # as-is — with sudo the package manager is used, without it everything
  # degrades to the user-local stack under ~/.bizagent.
  maybe_reexec_as_bizagent "$@"

  # Early no-sudo heads-up (regular users only — root never gets here): sudo
  # is only needed for the hard requirements (git, curl, python3); Node, Java,
  # Graphviz, and PlantUML fall back to user-local installs under
  # ~/.bizagent/tools when sudo is unavailable.
  if [[ "$PKG" != "brew" ]] && ! sudo -n true >/dev/null 2>&1; then
    warn "sudo is not available without a password prompt for this user."
    note "Missing Node/Java/Graphviz/PlantUML will be installed user-local under ~/.bizagent/tools instead. Only git, curl, and python3 truly require an admin install — if one of those is missing, pre-install it from an admin/sudo account (README 'Optional hardening') and re-run."
  fi

  step "Installing dependencies"
  ensure git
  ensure python3
  ensure_curl
  ensure_node
  ensure_npm_hard
  ensure_cron
  # PlantUML UI preview stack (must be present before software setup / handoff)
  ensure_java
  ensure_graphviz
  ensure_plantuml

  # Deps succeeded — blank the terminal so provider/key questions aren't buried
  # under apt/npm noise. Skipped when non-interactive or no TTY.
  clear_screen_for_onboarding

  step "Default LLM provider"
  select_default_provider

  step "API key for hub agents"
  # INSTALL_DIR is not finalized yet; prompt still works — path hints use default until choose_dir.
  INSTALL_DIR="${BIZAGENT_DIR:-$HOME/bizagent}"
  prompt_api_key

  prompt_auto_update

  step "Setting up bizagent"
  choose_dir
  clone_repo
  detach_framework_remote
  write_cli_json
  write_registry_seed
  write_env_file
  write_llmapi_env_line
  apply_industry_template
  ensure_oddbeaker_tts
  ensure_oddbeaker_stt
  ensure_tts_summarizer
  ensure_health_timer
  ensure_wsl_autostart
  ensure_scheduled_crons

  handoff
}

main "$@"
