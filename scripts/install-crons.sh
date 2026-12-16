#!/usr/bin/env bash
# install-crons.sh — install (or repair) the nightly + weekly cron lines.
#
# Decision 2026-12-16: these jobs are NOT optional. The nightly pass routes
# mail, prunes archives, promotes the short-term memory tier and (optionally)
# auto-upgrades; the weekly pass refreshes the Knowledge Stack. A fresh install
# without them silently loses all of that, so the installer always installs
# both lines — the onboarding interview only adjusts the times.
#
# Idempotent and self-repairing: marker-comment-guarded, never duplicates,
# never touches foreign cron lines, and re-running it on an existing hub
# replaces stale lines (e.g. after the hub directory moved). This script is
# the repair path — run it again any time:
#
#   bash scripts/install-crons.sh [HUB_DIR]
#
# Env: BIZAGENT_SKIP_CRONS=1 → opt out (not recommended).
#
# Lines installed (canonical forms from AGENT.md § Onboarding step 10):
#   # bizagent-nightly (idempotent - do not duplicate)
#   <min> <hr> * * *   <HUB>/scripts/run-agent.sh "Follow NIGHTLY.md exactly." >> <HUB>/logs/nightly.log 2>&1
#   # bizagent-weekly (idempotent - do not duplicate)
#   <min> <hr> * * <dow> <HUB>/scripts/weekly-refresh.sh >> <HUB>/logs/weekly.log 2>&1
#
# Schedule source: registry.json settings.nightly_time (default 23:00) and
# knowledge_stack.refresh_day / refresh_time (default sunday 01:00).
set -u

HUB="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
HUB="$(cd "$HUB" && pwd)"

ok()   { printf '  [ok] %s\n' "$1"; }
warn() { printf '  [!] %s\n' "$1" >&2; }
note() { printf '  %s\n' "$1"; }

if [[ -n "${BIZAGENT_SKIP_CRONS:-}" ]]; then
  note "skipping nightly/weekly cron lines (BIZAGENT_SKIP_CRONS)"
  exit 0
fi
if ! command -v crontab >/dev/null 2>&1; then
  warn "crontab not available — nightly/weekly cron lines NOT installed (install cron/cronie and re-run: bash $HUB/scripts/install-crons.sh)"
  exit 1
fi

mkdir -p "$HUB/logs"

# --- schedule from registry.json (defaults match registry.example.json) ------
NIGHTLY_TIME="23:00"
WEEKLY_DAY="sunday"
WEEKLY_TIME="01:00"
if [[ -f "$HUB/registry.json" ]] && command -v python3 >/dev/null 2>&1; then
  reg_line="$(python3 - "$HUB/registry.json" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("23:00\tsunday\t01:00"); raise SystemExit
s = d.get("settings", {}) or {}
ks = d.get("knowledge_stack", {}) or s.get("knowledge_stack", {}) or {}
print("%s\t%s\t%s" % (s.get("nightly_time", "23:00"), ks.get("refresh_day", "sunday"), ks.get("refresh_time", "01:00")))
PY
)" || true
  NIGHTLY_TIME="$(printf '%s' "$reg_line" | cut -f1)"
  WEEKLY_DAY="$(printf '%s' "$reg_line" | cut -f2)"
  WEEKLY_TIME="$(printf '%s' "$reg_line" | cut -f3)"
fi

parse_hhmm() { # $1 = HH:MM, $2 = default → echoes "min hr"
  local t="$1" def="$2" hr min
  if [[ "$t" =~ ^([0-1]?[0-9]|2[0-3]):([0-5][0-9])$ ]]; then
    hr="${t%%:*}"; min="${t##*:}"
    # strip leading zeros without triggering octal interpretation
    hr=$((10#$hr)); min=$((10#$min))
    echo "$min $hr"
  else
    echo "$def"
  fi
}
read -r NIGHTLY_MIN NIGHTLY_HR <<< "$(parse_hhmm "$NIGHTLY_TIME" "0 23")"
read -r WEEKLY_MIN WEEKLY_HR <<< "$(parse_hhmm "$WEEKLY_TIME" "0 1")"

day_to_dow() { # cron day-of-week, 0-6, Sunday = 0
  case "$(echo "$1" | tr '[:upper:]' '[:lower:]')" in
    sunday|sun|0)    echo 0 ;;
    monday|mon|1)    echo 1 ;;
    tuesday|tue|2)   echo 2 ;;
    wednesday|wed|3) echo 3 ;;
    thursday|thu|4)  echo 4 ;;
    friday|fri|5)    echo 5 ;;
    saturday|sat|6)  echo 6 ;;
    *)               echo 0 ;;
  esac
}
WEEKLY_DOW="$(day_to_dow "$WEEKLY_DAY")"

NIGHTLY_MARKER="# bizagent-nightly"
WEEKLY_MARKER="# bizagent-weekly"
NIGHTLY_LINE="$NIGHTLY_MIN $NIGHTLY_HR * * * $HUB/scripts/run-agent.sh \"Follow NIGHTLY.md exactly.\" >> $HUB/logs/nightly.log 2>&1"
WEEKLY_LINE="$WEEKLY_MIN $WEEKLY_HR * * $WEEKLY_DOW $HUB/scripts/weekly-refresh.sh >> $HUB/logs/weekly.log 2>&1"

# Upsert one marker-guarded block: drop any previous block for this job (the
# marker comment, the line right after it, and any line invoking this job's
# script — fixed-string match, hub paths are never treated as regexes; the
# signature also catches stale lines left behind when the hub directory moved)
# and append the current one.
upsert_cron() {
  local marker="$1" line="$2" sig="$3"
  local current filtered
  current="$(crontab -l 2>/dev/null || true)"
  filtered="$(printf '%s\n' "$current" \
    | awk -v m="$marker" 'index($0, m) == 1 { skip = 1; next } skip { skip = 0; next } { print }' \
    | grep -vF -- "$sig" || true)"
  {
    [[ -n "$filtered" ]] && printf '%s\n' "$filtered"
    echo "$marker (idempotent - do not duplicate)"
    echo "$line"
  } | crontab -
}

upsert_cron "$NIGHTLY_MARKER" "$NIGHTLY_LINE" 'scripts/run-agent.sh "Follow NIGHTLY.md exactly."'
upsert_cron "$WEEKLY_MARKER" "$WEEKLY_LINE" 'scripts/weekly-refresh.sh >>'

# --- verify: the lines must actually be in the crontab -----------------------
verify_failed=0
if crontab -l 2>/dev/null | grep -qF "$NIGHTLY_LINE"; then
  ok "nightly cron installed ($NIGHTLY_HR:$(printf '%02d' "$NIGHTLY_MIN") daily)"
else
  warn "nightly cron line missing from crontab after install"
  verify_failed=1
fi
if crontab -l 2>/dev/null | grep -qF "$WEEKLY_LINE"; then
  ok "weekly cron installed ($WEEKLY_HR:$(printf '%02d' "$WEEKLY_MIN") on day $WEEKLY_DOW)"
else
  warn "weekly cron line missing from crontab after install"
  verify_failed=1
fi

# --- cron daemon must be running for the jobs to fire ------------------------
if [[ "$(uname -s)" == "Linux" ]]; then
  if ! pgrep -x cron >/dev/null 2>&1 && ! pgrep -x crond >/dev/null 2>&1; then
    sudo -n service cron start >/dev/null 2>&1 || true
    sudo -n service crond start >/dev/null 2>&1 || true
  fi
  if pgrep -x cron >/dev/null 2>&1 || pgrep -x crond >/dev/null 2>&1; then
    ok "cron daemon running"
  else
    warn "cron daemon is NOT running — the jobs are scheduled but will not fire until it starts"
    note "  Start it now:            sudo service cron start"
    note "  One-time WSL fix (recommended): enable systemd so cron starts with WSL —"
    note "    printf '[boot]\\nsystemd=true\\n' | sudo tee /etc/wsl.conf"
    note "    then from PowerShell: wsl --shutdown   (reopen Ubuntu afterwards)"
  fi
fi

if [[ "$verify_failed" -ne 0 ]]; then
  warn "cron verification failed — re-run this script to repair: bash $HUB/scripts/install-crons.sh"
  exit 1
fi
exit 0
