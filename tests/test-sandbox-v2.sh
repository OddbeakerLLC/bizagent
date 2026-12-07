#!/usr/bin/env bash
# test-sandbox-v2.sh — protocol-v2 sandbox: verbs, envelope format, dispatcher
# loop end-to-end against a mock OpenAI-compatible endpoint (no GPU needed).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
V2DIR="$ROOT/sandbox/protocol-v2"
fail() { echo "FAIL: $*" >&2; exit 1; }

[ -f "$V2DIR/dispatch.js" ] || fail "sandbox/protocol-v2/dispatch.js missing"
[ -f "$V2DIR/v2" ] || fail "sandbox/protocol-v2/v2 missing"
[ -f "$V2DIR/README.md" ] || fail "sandbox README missing"
[ -f "$V2DIR/tasks/example-task.md" ] || fail "example task missing"
node --check "$V2DIR/dispatch.js" || fail "dispatch.js syntax error"
node --check "$V2DIR/v2" || fail "v2 syntax error"

TMP="$(mktemp -d)"
trap '[ "${KEEP:-0}" = 1 ] || rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------------------
# Verb unit tests (v2 copied into a workspace, exactly like the dispatcher does)
# ---------------------------------------------------------------------------
WS="$TMP/verbs"
mkdir -p "$WS"
cp "$V2DIR/v2" "$WS/v2"
chmod +x "$WS/v2"
v2() { (cd "$WS" && V2_AGENT=alpha ./v2 "$@"); }

# messy args are corrected, not rejected: path-ish recipient, punctuated topic
out="$(v2 send ' Hub/' 'My Topic!!' 'Hello there')"
grep -q '^sent: [0-9]\{13\}--alpha--hub--my-topic\.md$' <<<"$out" || fail "messy send envelope wrong: $out"
F="$WS/agents/hub/inbox/$(ls "$WS/agents/hub/inbox")"
[ "$(head -1 "$F")" = "Hello there" ] || fail "subject line wrong"
[ -s "$F" ] && [ "$(sed -n 2p "$F")" = "" ] || fail "body must start with blank line after subject"
if grep -q '^---' "$F"; then fail "YAML found in v2 mail body"; fi

# flag-style args also accepted
out="$(v2 send --to hub --topic flags --subject 'Flag form')"
grep -q '^sent: [0-9]\{13\}--alpha--hub--flags\.md$' <<<"$out" || fail "flag-form send envelope wrong: $out"

# stdin body lands after the subject + blank line
printf 'body line one\nbody line two\n' | v2 send hub piped 'Piped body' >/dev/null
F2="$WS/agents/hub/inbox/$(ls "$WS/agents/hub/inbox" | grep piped)"
grep -q '^body line one$' "$F2" || fail "piped body missing"
[ "$(head -1 "$F2")" = "Piped body" ] || fail "piped subject wrong"

# missing recipient -> corrective guidance, exit 2, no stack trace
out="$(v2 send 2>&1 || true)"
grep -q 'Usage: ./v2 send' <<<"$out" || fail "send with no args lacks corrective usage: $out"
if grep -q 'at Object\|throw' <<<"$out"; then fail "send with no args leaked a stack trace"; fi

# unknown verb -> corrective guidance, exit 2
out="$(v2 frobnicate 2>&1 || true)"
grep -q 'send / read / done' <<<"$out" || fail "unknown verb lacks guidance: $out"

# read: prints + auto-archives; second read is a clean empty inbox
mkdir -p "$WS/agents/alpha/inbox"
printf 'Topic request\n\nPlease answer about widgets.\n' > "$WS/agents/alpha/inbox/1700000000000--hub--alpha--request.md"
out="$(v2 read)"
grep -q '== 1700000000000--hub--alpha--request.md ==' <<<"$out" || fail "read did not print envelope name"
grep -q 'Please answer about widgets.' <<<"$out" || fail "read did not print body"
grep -q '(archived' <<<"$out" || fail "read did not archive"
[ -f "$WS/agents/alpha/read/1700000000000--hub--alpha--request.md" ] || fail "read archive file missing"
[ "$(v2 read)" = "inbox empty" ] || fail "second read should report empty inbox"

# read tolerates a full path and a garbled (digit-corrupted) filename
printf 'A\n\nbody a\n' > "$WS/agents/alpha/inbox/1700000001000--hub--alpha--aa.md"
printf 'B\n\nbody b\n' > "$WS/agents/alpha/inbox/1700000002000--hub--alpha--bb.md"
out="$(v2 read "$WS/agents/alpha/inbox/1700000002000--hub--alpha--bb.md")"
grep -q 'body b' <<<"$out" || fail "read with full path failed"
out="$(v2 read '1700000001500--hub--alpha--aa.md')" # one corrupted digit
grep -q 'body a' <<<"$out" || fail "read with garbled filename failed (fuzzy match)"
printf 'C\n\nbody c\n' > "$WS/agents/alpha/inbox/1700000003000--hub--alpha--cc.md"
out="$(v2 read totally-wrong-name.md 2>&1 || true)"
grep -q 'no mail matches' <<<"$out" || fail "read with wrong name should list inbox"

# done writes the marker the dispatcher consumes
out="$(v2 done 'all steps complete')"
[ "$(cat "$WS/DONE")" = "all steps complete" ] || fail "done marker content wrong"

# ---------------------------------------------------------------------------
# Mock OpenAI-compatible endpoint
# ---------------------------------------------------------------------------
cat > "$TMP/mock.js" <<'EOF'
const http = require('http');
const fs = require('fs');
const scenario = fs.readFileSync(process.argv[2], 'utf8').split('\n').filter(Boolean).map(JSON.parse);
const reqLog = process.argv[3];
let i = 0;
http.createServer((req, res) => {
  if (req.method === 'POST' && req.url.endsWith('/chat/completions')) {
    let body = '';
    req.on('data', (d) => { body += d; });
    req.on('end', () => {
      fs.appendFileSync(reqLog, JSON.stringify({ url: req.url, body: JSON.parse(body) }) + '\n');
      const step = i < scenario.length ? scenario[i++] : scenario[scenario.length - 1];
      if (step && step.__status) {
        res.writeHead(step.__status, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: { message: 'mock failure ' + step.__status } }));
        return;
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(step));
    });
  } else { res.writeHead(404); res.end(); }
}).listen(Number(process.env.MOCK_PORT), '127.0.0.1', () => console.log('mock ready'));
EOF

start_mock() { # $1 scenario file -> echoes port (mock pid written to $TMP/mock.pid;
  #               command substitution runs this in a subshell, so a variable
  #               would not survive to the caller)
  local port
  port="$(node -e 'const s=require("net").createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')"
  nohup env MOCK_PORT="$port" node "$TMP/mock.js" "$1" "$TMP/requests-$port.jsonl" \
    > "$TMP/mock-$port.log" 2>&1 &
  echo $! > "$TMP/mock.pid"
  local up=0
  for _ in $(seq 1 100); do
    if node -e "require('net').connect({port:$port,host:'127.0.0.1'}).on('connect',()=>process.exit(0)).on('error',()=>process.exit(1))" 2>/dev/null; then up=1; break; fi
    sleep 0.1
  done
  [ "$up" = 1 ] || { cat "$TMP/mock-$port.log" >&2; fail "mock did not start"; }
  echo "$port"
}
stop_mock() {
  local pid
  pid="$(cat "$TMP/mock.pid" 2>/dev/null || true)"
  [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
}

toolresp() { # $1 command -> scripted tool-call completion JSON (one JSONL line)
  node -e 'const cmd=process.argv[1];process.stdout.write(JSON.stringify({choices:[{message:{tool_calls:[{id:"c"+Date.now()+Math.random(),type:"function",function:{name:"shell",arguments:JSON.stringify({command:cmd})}}]}}]}) + "\n")' "$1"
}

run_dispatch() { # $1 port, $2 workspace, extra args after
  local port="$1" ws="$2"; shift 2
  node "$V2DIR/dispatch.js" --task "$V2DIR/tasks/example-task.md" --agent alpha \
    --base-url "http://127.0.0.1:$port" --model mock --workspace "$ws" \
    --max-iters 12 --quiet "$@" > "$ws/result.json" 2>"$ws/stderr.log"
}

# ---------------------------------------------------------------------------
# End-to-end happy path: read -> work -> send -> done, scripted verbs only
# ---------------------------------------------------------------------------
PORT="$(start_mock <(
  toolresp './v2 read'
  toolresp 'printf "The topic is widgets and grommets.\n" > work/answer.txt'
  toolresp './v2 send hub report "Answer ready" < work/answer.txt'
  toolresp './v2 done "answer sent"'
))"
WS="$TMP/e2e"
mkdir -p "$WS"
printf 'Topic request\n\nAnswer about widgets.\n' > "$TMP/seed.md"
RC=0; run_dispatch "$PORT" "$WS" --seed-mail "$TMP/seed.md" || RC=$?
if [ "$RC" != "0" ]; then cat "$WS/result.json" "$WS/stderr.log" >&2; fail "e2e dispatch exit $RC"; fi
stop_mock
STATUS="$(node -e 'const r=require("'"$WS"'/result.json");console.log(r.status)')"
[ "$STATUS" = "done" ] || { cat "$WS/result.json" >&2; fail "e2e status=$STATUS"; }
node -e 'const r=require("'"$WS"'/result.json");
if (r.done_summary !== "answer sent") process.exit(1);
if (r.mails_sent !== 1) process.exit(1);
if (r.iterations !== 4) process.exit(1);' || fail "e2e result fields wrong"

# envelope + body format of the sent mail
SENT="$WS/agents/hub/inbox/$(ls "$WS/agents/hub/inbox")"
[[ "$(basename "$SENT")" =~ ^[0-9]{13}--alpha--hub--report\.md$ ]] || fail "e2e envelope filename wrong: $SENT"
[ "$(head -1 "$SENT")" = "Answer ready" ] || fail "e2e subject line wrong"
grep -q 'widgets and grommets' "$SENT" || fail "e2e body missing"
if grep -q '^---' "$SENT"; then fail "e2e mail contains YAML"; fi

# seed mail was read and auto-archived
[ -f "$WS/agents/alpha/read/seed.md" ] || fail "seed mail not archived after read"
# dispatcher copied the verbs script into the workspace
[ -x "$WS/v2" ] || fail "dispatcher did not install ./v2 in workspace"

# bootstrap is one line, no essay (recorded by the mock)
node -e 'const fs=require("fs");
const lines=fs.readFileSync("'"$TMP"'/requests-'"$PORT"'.jsonl","utf8").trim().split("\n").map(JSON.parse);
const first=lines[0].body;
if (first.messages.length !== 2) process.exit(1);
const sys=first.messages[0];
if (sys.role !== "system") process.exit(1);
if (sys.content.split("\n").length !== 1) process.exit(1);
if (!/^Read \/.*example-task\.md and do what it says\.$/.test(sys.content)) process.exit(1);
if (first.messages[1].role !== "user") process.exit(1);
if (!first.tools || first.tools[0].function.name !== "shell") process.exit(1);' || fail "bootstrap is not the one-line prompt"

# ---------------------------------------------------------------------------
# Piped send (`echo x | ./v2 send ...`) is counted and guard-tracked too
# ---------------------------------------------------------------------------
PORT="$(start_mock <(
  toolresp 'printf "piped body\n" | ./v2 send hub piped "Piped send"'
  toolresp './v2 done "piped ok"'
))"
WS="$TMP/piped"
mkdir -p "$WS"
RC=0; run_dispatch "$PORT" "$WS" || RC=$?
stop_mock
[ "$RC" = "0" ] || { cat "$WS/result.json" >&2; fail "piped send should succeed, exit $RC"; }
node -e 'const r=require("'"$WS"'/result.json");if(r.mails_sent!==1)process.exit(1)' || fail "piped send not counted in mails_sent"
[ -f "$WS/agents/hub/inbox/$(ls "$WS/agents/hub/inbox")" ] || fail "piped send mail missing"

# ---------------------------------------------------------------------------
# Loop guard: identical command repeated -> nudge then deterministic stop
# ---------------------------------------------------------------------------
PORT="$(start_mock <(
  toolresp './v2 read'
  toolresp './v2 read'
  toolresp './v2 read'
  toolresp './v2 read'
  toolresp './v2 read'
  toolresp './v2 read'
))"
WS="$TMP/loop"
mkdir -p "$WS"
RC=0; run_dispatch "$PORT" "$WS" || RC=$?
stop_mock
[ "$RC" = "2" ] || fail "loop guard should exit 2, got $RC"
node -e 'const r=require("'"$WS"'/result.json");
if (r.stop_reason !== "loop_guard") process.exit(1);
if (r.nudges < 1) process.exit(1);' || fail "loop guard stop_reason/nudges wrong"

# ---------------------------------------------------------------------------
# Dispatcher-owned retries: two 500s then success
# ---------------------------------------------------------------------------
PORT="$(start_mock <(
  echo '{"__status":500}'
  echo '{"__status":500}'
  toolresp './v2 done "retried ok"'
))"
WS="$TMP/retry"
mkdir -p "$WS"
RC=0; run_dispatch "$PORT" "$WS" || RC=$?
stop_mock
[ "$RC" = "0" ] || { cat "$WS/result.json" >&2; fail "retry path should succeed, exit $RC"; }
node -e 'const fs=require("fs");
const lines=fs.readFileSync("'"$TMP"'/requests-'"$PORT"'.jsonl","utf8").trim().split("\n").map(JSON.parse);
if (lines.length !== 3) process.exit(1);' || fail "retry should have made 3 API attempts"

# ---------------------------------------------------------------------------
# No-tool loop: model talks instead of acting -> deterministic stop
# ---------------------------------------------------------------------------
PORT="$(start_mock <(
  echo '{"choices":[{"message":{"content":"I will start soon."}}]}'
  echo '{"choices":[{"message":{"content":"Still thinking."}}]}'
  echo '{"choices":[{"message":{"content":"Any moment now."}}]}'
))"
WS="$TMP/notool"
mkdir -p "$WS"
RC=0; run_dispatch "$PORT" "$WS" || RC=$?
stop_mock
[ "$RC" = "2" ] || fail "no-tool loop should exit 2, got $RC"
node -e 'const r=require("'"$WS"'/result.json");if(r.stop_reason!=="no_tool_loop")process.exit(1)' || fail "no_tool_loop stop_reason wrong"

echo "test-sandbox-v2: OK"
