#!/usr/bin/env bash
# test-install-crons.sh — nightly/weekly cron lines are always installed.
#
# Covers the 2026-12-16 fresh-Windows-install defect pair: the one-liner
# installer never installed the WSL autostart hook (only install/install.sh and
# upgrade.sh did) and nothing installed the nightly/weekly cron lines (they
# were PTL-interview-only, agent-executed, never verified).
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fail() { echo "  FAIL: $1"; exit 1; }

# --- static wiring -----------------------------------------------------------
bash -n "$ROOT/scripts/install-crons.sh" || fail "install-crons.sh has a syntax error"
[[ -x "$ROOT/scripts/install-crons.sh" ]] || fail "install-crons.sh is not executable"
grep -q 'ensure_wsl_autostart$' "$ROOT/install.sh" \
  || fail "install.sh main() does not call ensure_wsl_autostart"
grep -q 'ensure_scheduled_crons$' "$ROOT/install.sh" \
  || fail "install.sh main() does not call ensure_scheduled_crons"
grep -q 'wsl-cp-autostart.sh" >/dev/null 2>&1' "$ROOT/install.sh" \
  || fail "install.sh handoff does not verify the WSL autostart starter command"
grep -q 'install-crons.sh' "$ROOT/scripts/upgrade.sh" \
  || fail "upgrade.sh does not ensure/repair the cron lines on existing installs"
grep -q 'install-crons.sh' "$ROOT/install/install.sh" \
  || fail "install/install.sh does not install the cron lines"
grep -q 'bizagent-nightly' "$ROOT/scripts/install-crons.sh" \
  || fail "install-crons.sh missing the nightly marker"
grep -q 'bizagent-weekly' "$ROOT/scripts/install-crons.sh" \
  || fail "install-crons.sh missing the weekly marker"
grep -q 'run-agent.sh "Follow NIGHTLY.md exactly."' "$ROOT/scripts/install-crons.sh" \
  || fail "install-crons.sh nightly line is not the canonical AGENT.md form"
grep -q 'weekly-refresh.sh' "$ROOT/scripts/install-crons.sh" \
  || fail "install-crons.sh weekly line does not invoke weekly-refresh.sh"
grep -q 'BIZAGENT_SKIP_CRONS' "$ROOT/scripts/install-crons.sh" \
  || fail "install-crons.sh has no opt-out"

# --- functional: fake crontab + sudo shims ------------------------------------
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/hub/scripts" "$TMP/hub/logs"
cat > "$TMP/bin/crontab" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -l) cat "$FAKE_CRONTAB" 2>/dev/null || true ;;
  -)  cat > "$FAKE_CRONTAB" ;;
esac
EOF
cat > "$TMP/bin/sudo" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$TMP/bin/crontab" "$TMP/bin/sudo"
cp "$ROOT/scripts/run-agent.sh" "$ROOT/scripts/weekly-refresh.sh" "$TMP/hub/scripts/" 2>/dev/null || true
run_installer() { FAKE_CRONTAB="$TMP/crontab.store" PATH="$TMP/bin:$PATH" bash "$ROOT/scripts/install-crons.sh" "$TMP/hub"; }

# 1. Defaults (no registry.json): nightly 23:00 daily, weekly Sunday 01:00.
printf '0 5 * * * /usr/bin/backup-thing\n' > "$TMP/crontab.store"
run_installer >/dev/null 2>&1 || fail "install-crons.sh failed with defaults"
grep -qF '# bizagent-nightly' "$TMP/crontab.store" || fail "nightly marker missing after install"
grep -qF '0 23 * * *' "$TMP/crontab.store" || fail "default nightly time is not 23:00"
grep -qF '0 1 * * 0' "$TMP/crontab.store" || fail "default weekly schedule is not Sunday 01:00"
grep -qF 'run-agent.sh "Follow NIGHTLY.md exactly."' "$TMP/crontab.store" || fail "nightly cron line wrong"
grep -qF 'weekly-refresh.sh' "$TMP/crontab.store" || fail "weekly cron line wrong"

# 2. Idempotent: a second run must not duplicate.
run_installer >/dev/null 2>&1 || fail "install-crons.sh second run failed"
[[ "$(grep -cF '# bizagent-nightly' "$TMP/crontab.store")" -eq 1 ]] || fail "nightly block duplicated on re-run"
[[ "$(grep -cF '# bizagent-weekly' "$TMP/crontab.store")" -eq 1 ]] || fail "weekly block duplicated on re-run"

# 3. Foreign cron lines are never touched.
grep -qF '/usr/bin/backup-thing' "$TMP/crontab.store" || fail "foreign cron line was removed"

# 4. Repair: stale lines from a moved hub directory are replaced.
sed -i "s|$TMP/hub|/OLD/hub|g" "$TMP/crontab.store"
run_installer >/dev/null 2>&1 || fail "install-crons.sh repair run failed"
grep -qF '/OLD/hub' "$TMP/crontab.store" && fail "stale hub path survived the repair run"
grep -qF "$TMP/hub/scripts/run-agent.sh" "$TMP/crontab.store" || fail "repaired nightly line does not point at the current hub"
grep -qF "$TMP/hub/scripts/weekly-refresh.sh" "$TMP/crontab.store" || fail "repaired weekly line does not point at the current hub"
grep -qF '/usr/bin/backup-thing' "$TMP/crontab.store" || fail "foreign cron line lost during repair"

# 5. Registry schedule is honored (nightly_time + refresh_day/refresh_time).
cat > "$TMP/hub/registry.json" <<'EOF'
{"settings":{"nightly_time":"23:30"},"knowledge_stack":{"enabled":true,"refresh_day":"monday","refresh_time":"02:15"}}
EOF
run_installer >/dev/null 2>&1 || fail "install-crons.sh failed with a registry schedule"
grep -qF '30 23 * * *' "$TMP/crontab.store" || fail "registry nightly_time (23:30) not honored"
grep -qF '15 2 * * 1' "$TMP/crontab.store" || fail "registry weekly schedule (monday 02:15) not honored"

# 6. Opt-out.
: > "$TMP/crontab.store"
FAKE_CRONTAB="$TMP/crontab.store" PATH="$TMP/bin:$PATH" BIZAGENT_SKIP_CRONS=1 \
  bash "$ROOT/scripts/install-crons.sh" "$TMP/hub" >/dev/null 2>&1 || fail "opt-out run failed"
[[ -s "$TMP/crontab.store" ]] && fail "opt-out run still wrote cron lines"

echo "test-install-crons: all checks passed"
