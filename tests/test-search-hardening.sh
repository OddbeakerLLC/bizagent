#!/usr/bin/env bash
# test-search-hardening.sh — 2026-12-26 hub incident regression suite.
#
# Incident: 22 stale dispatch-*.stderr.NNN.fifo files in logs/ hung every
# recursive grep (grep -R opens FIFOs and blocks forever), the model wandered
# reading unrelated journals, and the loop guard's temperature escalation made
# the stuck turn erratic. This suite pins the four fixes:
#   1. search tools never block on non-regular files (real FIFO in the tree),
#   2. hard timeout on every tool execution (shell + global tool wrapper),
#   3. loop guard injects a diagnostic hint instead of raising temperature,
#   4. dispatch FIFOs live in a per-run tmpdir + nightly logs/ sweep.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$SCRIPT_DIR/.."
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "  FAIL: $1"; exit 1; }

# --- sandbox tree with a live named pipe ------------------------------------
TREE="$TMP/tree"
mkdir -p "$TREE/logs" "$TREE/src"
echo "needle in a regular file" > "$TREE/src/a.txt"
echo "needle in logs too" > "$TREE/logs/b.log"
mkfifo "$TREE/logs/dispatch-stderr.123.fifo"
mkfifo "$TREE/logs/dispatch-stderr.456.fifo"

# --- 1+2. grep_search / read_file / shell timeout behavior (real tools) -----
node - "$ROOT" "$TREE" <<'NODE' || fail "tool hardening checks failed"
const assert = require("assert");
const path = require("path");
const repo = process.argv[2];
const tree = process.argv[3];
const tools = require(path.join(repo, "agent-runtime", "src", "tools.js"));

function timed(promise, ms) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_r, rej) => { timer = setTimeout(() => rej(new Error("test itself hung")), ms); }),
  ]).finally(() => clearTimeout(timer));
}

(async () => {
  // 1a. grep over a tree containing live FIFOs must complete quickly and skip
  // the pipes (old code used `grep -RIn`, which blocks on FIFOs forever).
  const t0 = Date.now();
  const res = await timed(tools.grepSearchTool({ pattern: "needle", path: tree }), 15000);
  assert.ok(Date.now() - t0 < 12000, `grep took too long: ${Date.now() - t0}ms`);
  assert.equal(res.success, true, `grep failed: ${res.error}`);
  assert.ok(res.matches.some((l) => l.includes("a.txt")), "regular-file match missing");
  assert.ok(res.matches.some((l) => l.includes("b.log")), "logs match missing");
  assert.ok(!res.matches.some((l) => l.includes(".fifo")), "fifo must not be searched");

  // 1b. same via the full tool dispatch (executeToolCall path).
  const call = (name, args) =>
    tools.executeToolCall({ function: { name, arguments: JSON.stringify(args) } });
  const res2 = await timed(call("grep_search", { pattern: "needle", path: tree }), 15000);
  assert.equal(res2.success, true, `executeToolCall grep failed: ${res2.error}`);

  // 1c. read_file on a FIFO must refuse quickly, not block forever.
  const t1 = Date.now();
  const rf = await timed(call("read_file", { path: path.join(tree, "logs", "dispatch-stderr.123.fifo") }), 10000);
  assert.ok(Date.now() - t1 < 8000, "read_file on fifo took too long");
  assert.equal(rf.success, false, "read_file on a fifo must fail");
  assert.match(rf.error, /fifo|regular file/);

  // 2a. shell command that ignores SIGTERM (grandchild sleeps) must be killed
  // by the group-kill timeout and return a clear timed_out result.
  const t2 = Date.now();
  const sh = await timed(call("execute_shell_command", { command: "sleep 30 & wait", timeout: 2000 }), 15000);
  const took = Date.now() - t2;
  assert.ok(took < 10000, `shell timeout took ${took}ms — group kill not working`);
  assert.equal(sh.success, false, "hanging command must fail");
  assert.equal(sh.timed_out, true, "result must be marked timed_out");
  assert.match(sh.error, /timed out/);

  // 2b. global tool wrapper: a never-settling tool returns timed_out within
  // BIZAGENT_TOOL_TIMEOUT_MS instead of hanging the turn.
  process.env.BIZAGENT_TOOL_TIMEOUT_MS = "1500";
  const t3 = Date.now();
  const slow = await timed(
    tools.withToolTimeout("grep_search", new Promise(() => {})),
    10000,
  );
  assert.ok(Date.now() - t3 < 8000, "global tool timeout did not fire");
  assert.equal(slow.timed_out, true, "global wrapper must mark timed_out");
  assert.match(slow.error, /timed out/);
  assert.match(slow.error, /Narrow the request/, "timeout error must tell the model what to do instead");
  delete process.env.BIZAGENT_TOOL_TIMEOUT_MS;

  // 2c. hire_helper is exempt from the global wrapper (own lifecycle).
  let settled = false;
  tools.withToolTimeout("hire_helper", new Promise((r) => setTimeout(() => { settled = true; r({ ok: 1 }); }, 300)));
  await new Promise((r) => setTimeout(r, 100));
  assert.equal(settled, false, "hire_helper must not be wrapped in the global timeout");

  console.log("tool hardening checks OK");
})().catch((err) => { console.error(err); process.exit(1); });
NODE

# --- 1d. force the grep fallback engine (no rg on PATH) ----------------------
mkdir -p "$TMP/bin"
for b in bash find grep xargs; do ln -sf "$(command -v "$b")" "$TMP/bin/$b" 2>/dev/null; done
node - "$ROOT" "$TREE" "$TMP/bin" <<'NODE' || fail "grep-fallback fifo check failed"
const assert = require("assert");
const path = require("path");
const tools = require(path.join(process.argv[2], "agent-runtime", "src", "tools.js"));
process.env.PATH = process.argv[4]; // no rg → grep fallback engine
(async () => {
  const res = await tools.grepSearchTool({ pattern: "needle", path: process.argv[3] });
  assert.equal(res.success, true, `fallback grep failed: ${res.error}`);
  assert.equal(res.engine, "grep", "expected the grep fallback engine");
  assert.ok(res.matches.some((l) => l.includes("a.txt")), "fallback: regular-file match missing");
  assert.ok(!res.matches.some((l) => l.includes(".fifo")), "fallback: fifo must not be searched");
  console.log("grep-fallback fifo check OK");
})().catch((err) => { console.error(err); process.exit(1); });
NODE

# --- 3+4. static wiring: loop-guard policy, dispatcher tmpdir, nightly sweep -
grep -q 'LOOP_DIAGNOSE_TEXT' "$ROOT/agent-runtime/src/index.js" \
  || fail "runtime missing LOOP_DIAGNOSE_TEXT"
grep -q 'loopEscalationTemperature\|BIZAGENT_AGENT_LOOP_ESCALATION_TEMP\|escalatedTemp' \
  "$ROOT/agent-runtime/src/index.js" \
  && fail "runtime still escalates loop-guard temperature"
grep -q 'withToolTimeout' "$ROOT/agent-runtime/src/index.js" \
  || fail "runtime does not wrap tool execution in the global timeout"
# Dispatcher: FIFO inside a per-run tmpdir, removed by trap AND after the run.
grep -q 'mktemp -d "$HUB/logs/.dispatch-\$\$\.XXXXXX"' "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher does not create the stderr fifo in a per-run tmpdir"
grep -q 'errfifo="$runtmp/stderr.fifo"' "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher fifo not inside the per-run tmpdir"
grep -q 'rm -rf "$runtmp"' "$ROOT/control-plane/lib/dispatcher.js" \
  || fail "dispatcher never removes the per-run tmpdir"
grep -q 'stderrlog\.\$\$\.fifo' "$ROOT/control-plane/lib/dispatcher.js" \
  && fail "dispatcher still creates a fifo directly in logs/"
# Nightly: sweep stale fifos/temp files from logs/.
grep -q 'sweeping stale fifos' "$ROOT/scripts/nightly.sh" \
  || fail "nightly missing the logs/ fifo sweep"
grep -q -- '-type p' "$ROOT/scripts/nightly.sh" \
  || fail "nightly sweep does not target fifos"

echo "OK: search-hardening"
