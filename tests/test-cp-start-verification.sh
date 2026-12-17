#!/usr/bin/env bash
# test-cp-start-verification.sh — control-plane.sh start must never exit 0 for
# a control plane that is dead or not serving.
#
# Covers the 2026-12-17 oddbeaker-03 addendum: the installer's TCP + HTTP
# checks once validated a FOREIGN responder on 8787 while the real control
# plane had died — so `start` itself must verify the child it spawned:
#   - child dies during startup → rc 1 + the child's own log lines surfaced
#   - child alive but port never accepts → rc 1 (not a success line)
#   - port already held before start (squatter) + child dies → rc 1 + log tail
#   - child alive AND port comes up → rc 0 success line
#   - systemd path falls through to the same verification (static wiring)
#
# Behavioral scenarios run a COPY of control-plane.sh from a temp ROOT with
# stubbed llmapi/hub-daemon helpers and a stubbed `node` on PATH; nothing
# outside the temp dirs is touched and no real control plane is started.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CP="$ROOT/scripts/control-plane.sh"
fail() { echo "FAIL: $*" >&2; exit 1; }
ok()   { echo "  ok: $1"; }

bash -n "$CP" || fail "control-plane.sh does not parse"

# --- static wiring ------------------------------------------------------------
grep -q 'started_via_systemd' "$CP" \
  || fail "control-plane.sh has no started_via_systemd tracking"
grep -q 'Fall through to the shared readiness verification' "$CP" \
  || fail "systemd start path does not fall through to readiness verification"
grep -q 'give the child one final beat before claiming success' "$CP" \
  || fail "port-was-up success path has no final liveness beat"
grep -q 'may restart the service' "$CP" \
  || fail "failure report does not mention the systemd restart caveat"
ok "static wiring: systemd fall-through + final liveness beat present"

# --- harness ------------------------------------------------------------------
TROOT="$(mktemp -d)"
HOMEDIR="$(mktemp -d)"
STUBBIN="$TROOT/bin"
mkdir -p "$STUBBIN" "$TROOT/scripts/lib"
cp "$CP" "$TROOT/scripts/control-plane.sh"
cp "$ROOT/scripts/lib/require-node.sh" "$TROOT/scripts/lib/require-node.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TROOT/scripts/llmapi.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TROOT/scripts/hub-daemon.sh"
chmod +x "$TROOT/scripts/llmapi.sh" "$TROOT/scripts/hub-daemon.sh"

cat > "$STUBBIN/node" <<'EOF'
#!/usr/bin/env bash
# stub node: version probe passes, registry port probe stays silent,
# control-plane serve mode is driven by STUB_CP_MODE (die|hang|bind).
for a in "$@"; do
  case "$a" in
    -v|--version) echo "v22.11.0"; exit 0 ;;
    -e) exit 0 ;;
  esac
done
if printf '%s\n' "$@" | grep -q 'bizagent-control-plane.js'; then
  case "${STUB_CP_MODE:-die}" in
    die)  echo "stub-cp: fatal: listen EADDRINUSE:1699" >&2; sleep 0.3; exit 1 ;;
    hang) sleep 30 ;;
    bind) exec python3 -c "import socket,time,os; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('127.0.0.1',int(os.environ['BIZAGENT_PORT']))); s.listen(5); time.sleep(30) # CPTESTBIND" ;;
  esac
fi
exit 0
EOF
chmod +x "$STUBBIN/node"

pick_port() {
  local p
  for p in "$@"; do
    if ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
      printf '%s\n' "$p"
      return 0
    fi
  done
  return 1
}

run_start() { # $1 = hub dir, $2 = port, $3 = STUB_CP_MODE
  local hub="$1" port="$2" mode="${3:-die}" out rc
  out="$(STUB_CP_MODE="$mode" BIZAGENT_PORT="$port" HOME="$HOMEDIR" \
        PATH="$STUBBIN:$PATH" \
        bash "$TROOT/scripts/control-plane.sh" start "$hub" 2>&1)"
  rc=$?
  printf '%s\nrc=%s\n' "$out" "$rc"
}

# --- 1. child dies during startup → rc 1 + the child's own log lines ----------
H1="$(mktemp -d)"; P1="$(pick_port 18791 18792 18793 18794)" || fail "no free port"
out1="$(run_start "$H1" "$P1" die)"
grep -q 'rc=1' <<<"$out1" || fail "start exited 0 although the child died instantly ($out1)"
grep -q 'failed to start' <<<"$out1" || fail "instant death does not report failure ($out1)"
grep -q 'stub-cp: fatal: listen EADDRINUSE' <<<"$out1" \
  || fail "instant death does not surface the child's log lines ($out1)"
grep -q 'bizagent-control-plane started' <<<"$out1" \
  && fail "instant death still printed a started line ($out1)"
ok "child dies during startup: rc 1 + log tail surfaced, no started line"

# --- 2. child alive but port never accepts → rc 1, not a success line ---------
H2="$(mktemp -d)"; P2="$(pick_port 18795 18796 18797 18798)" || fail "no free port"
out2="$(run_start "$H2" "$P2" hang)"
grep -q 'rc=1' <<<"$out2" || fail "start exited 0 although the port never accepted ($out2)"
grep -q 'FAILED to start: pid .* alive but port .* not accepting' <<<"$out2" \
  || fail "never-accepting child is not reported as a failure ($out2)"
grep -q 'bizagent-control-plane started' <<<"$out2" \
  && fail "never-accepting child still printed a started line ($out2)"
[ -f "$H2/.bizagent/control-plane.pid" ] && kill "$(cat "$H2/.bizagent/control-plane.pid")" 2>/dev/null || true
ok "child alive but port never accepts: rc 1 with the not-accepting failure"

# --- 3. squatter holds the port + our child dies → rc 1 + log tail ------------
H3="$(mktemp -d)"; P3="$(pick_port 18799 18801 18802 18803)" || fail "no free port"
python3 -c "import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind(('127.0.0.1',$P3)); s.listen(5); time.sleep(30) # CPTESTSQUAT" &
SQUAT_PID=$!
sleep 0.5
out3="$(run_start "$H3" "$P3" die)"
kill "$SQUAT_PID" 2>/dev/null || true
grep -q 'rc=1' <<<"$out3" || fail "squatter + instant child death exited 0 ($out3)"
grep -q 'failed to start' <<<"$out3" || fail "squatter scenario does not report failure ($out3)"
grep -q 'stub-cp: fatal: listen EADDRINUSE' <<<"$out3" \
  || fail "squatter scenario does not surface the child's log lines ($out3)"
grep -q 'bizagent-control-plane started' <<<"$out3" \
  && fail "squatter scenario still printed a started line ($out3)"
ok "foreign squatter + dying child: rc 1 + log tail, never a success line"

# --- 4. child alive AND port comes up → rc 0 success line ---------------------
H4="$(mktemp -d)"; P4="$(pick_port 18804 18805 18806 18807)" || fail "no free port"
out4="$(run_start "$H4" "$P4" bind)"
grep -q 'rc=0' <<<"$out4" || fail "healthy start did not succeed ($out4)"
grep -q "bizagent-control-plane started: pid .*, port $P4" <<<"$out4" \
  || fail "healthy start does not print the success line with the port ($out4)"
[ -f "$H4/.bizagent/control-plane.pid" ] && kill "$(cat "$H4/.bizagent/control-plane.pid")" 2>/dev/null || true
ok "child alive + port accepting: rc 0 with the success line"

rm -rf "$TROOT" "$HOMEDIR" "$H1" "$H2" "$H3" "$H4" 2>/dev/null || true
echo "ok: control-plane start verification"
