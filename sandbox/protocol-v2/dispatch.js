#!/usr/bin/env node
'use strict';
// protocol-v2 sandbox dispatcher (spec: docs/2026-12-07-protocol-v2-spec.md).
//
// Sandbox only — this does NOT touch the live control plane. It proves the v2
// machine layer: one-line bootstrap, task files composed from include modules,
// three scripted mail verbs, and a dispatcher that owns retries, validation,
// sequencing, iteration caps, and loop-guards in code (never in the prompt).
//
// Usage:
//   node sandbox/protocol-v2/dispatch.js --task <task-file> --agent <slug> \
//     --base-url <openai-compatible-root> --model <model-id> \
//     [--workspace <dir>] [--max-iters 40] [--max-minutes 30] ...
//
// stdout: exactly one JSON result object (harness-readable). Progress -> stderr.
// Exit: 0 done · 2 loop/no-tool/iteration/time stop · 3 hard error.

const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');

// ---------------------------------------------------------------------------
// Args
// ---------------------------------------------------------------------------

function parseArgs(argv) {
  const a = { 'seed-mail': [] };
  for (let i = 2; i < argv.length; i++) {
    const s = argv[i];
    const eq = s.indexOf('=');
    const key = eq > 2 ? s.slice(2, eq) : null;
    const val = (k) => (eq > 2 ? s.slice(eq + 1) : argv[++i]);
    if (s === '--task') a.task = val();
    else if (s === '--agent') a.agent = val();
    else if (s === '--workspace') a.workspace = val();
    else if (s === '--base-url') a['base-url'] = val();
    else if (s === '--model') a.model = val();
    else if (s === '--api-key-env') a['api-key-env'] = val();
    else if (s === '--max-iters') a['max-iters'] = Number(val());
    else if (s === '--max-minutes') a['max-minutes'] = Number(val());
    else if (s === '--cmd-timeout') a['cmd-timeout'] = Number(val());
    else if (s === '--api-timeout') a['api-timeout'] = Number(val());
    else if (s === '--temperature') a.temperature = Number(val());
    else if (s === '--max-tokens') a['max-tokens'] = Number(val());
    else if (s === '--extra-body') a['extra-body'] = val();
    else if (s === '--seed-mail') a['seed-mail'].push(val());
    else if (s === '--quiet') a.quiet = true;
    else { process.stderr.write('dispatch: unknown arg ' + s + '\n'); process.exit(3); }
  }
  return a;
}

const args = parseArgs(process.argv);
const log = (...m) => { if (!args.quiet) process.stderr.write(m.join(' ') + '\n'); };

function need(name, v) {
  if (!v) { process.stderr.write('dispatch: missing --' + name + '\n'); process.exit(3); }
  return v;
}
const taskPath = path.resolve(need('task', args.task));
const agent = need('agent', args.agent).trim();
const baseUrl = (args['base-url'] || process.env.BIZAGENT_V2_BASE_URL || '').replace(/\/+$/, '');
const model = args.model || process.env.BIZAGENT_V2_MODEL || '';
need('base-url', baseUrl);
need('model', model);
const apiKey = args['api-key-env'] ? (process.env[args['api-key-env']] || '') : (process.env.BIZAGENT_V2_API_KEY || '');
const maxIters = args['max-iters'] || 40;
const maxMinutes = args['max-minutes'] || 30;
const cmdTimeoutMs = args['cmd-timeout'] || 120000;
const apiTimeoutMs = args['api-timeout'] || 300000;
const temperature = args.temperature != null ? args.temperature : 0.7;
const maxTokens = args['max-tokens'] || 4096;
const startedAt = Date.now();

// ---------------------------------------------------------------------------
// Workspace setup
// ---------------------------------------------------------------------------

const workspace = path.resolve(args.workspace || path.join(__dirname, 'workspace', agent + '-' + startedAt));
const agentsDir = path.join(workspace, 'agents');
const selfDir = path.join(agentsDir, agent);
for (const d of [path.join(selfDir, 'inbox'), path.join(selfDir, 'read'), path.join(agentsDir, 'hub', 'inbox'), path.join(workspace, 'work')]) {
  fs.mkdirSync(d, { recursive: true });
}
// Fresh copy of the verbs script every run (the agent runs `./v2 ...`).
fs.copyFileSync(path.join(__dirname, 'v2'), path.join(workspace, 'v2'));
fs.chmodSync(path.join(workspace, 'v2'), 0o755);
// Stale completion marker from a previous run in a reused workspace.
try { fs.unlinkSync(path.join(workspace, 'DONE')); } catch (e) { /* none */ }
for (const f of args['seed-mail']) {
  fs.copyFileSync(path.resolve(f), path.join(selfDir, 'inbox', path.basename(path.resolve(f))));
}

// ---------------------------------------------------------------------------
// The one-line bootstrap (design rule 1 — no system-prompt essay)
// ---------------------------------------------------------------------------

const BOOTSTRAP = 'Read ' + taskPath + ' and do what it says.';
const SHELL_TOOL = {
  type: 'function',
  function: {
    name: 'shell',
    description: 'Run one shell command in the workspace. Mail I/O uses the ./v2 script: send, read, done.',
    parameters: {
      type: 'object',
      properties: { command: { type: 'string', description: 'The shell command to run.' } },
      required: ['command'],
    },
  },
};

// ---------------------------------------------------------------------------
// Model client (OpenAI-compatible chat completions, dispatcher-owned retries)
// ---------------------------------------------------------------------------

function apiUrl() {
  return (baseUrl.endsWith('/v1') ? baseUrl : baseUrl + '/v1') + '/chat/completions';
}

function isTransient(status, code) {
  if (status === 429 || (typeof status === 'number' && status >= 500)) return true;
  return ['ECONNRESET', 'ECONNREFUSED', 'ETIMEDOUT', 'EPIPE', 'EAI_AGAIN', 'ENOTFOUND', 'UND_ERR_CONNECT_TIMEOUT'].includes(code);
}

async function chat(messages, attempt) {
  const body = {
    model,
    messages,
    tools: [SHELL_TOOL],
    temperature,
    max_tokens: maxTokens,
  };
  if (args['extra-body']) Object.assign(body, JSON.parse(args['extra-body']));
  const headers = { 'Content-Type': 'application/json' };
  if (apiKey) headers.Authorization = 'Bearer ' + apiKey;
  try {
    const res = await fetch(apiUrl(), {
      method: 'POST',
      headers,
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(apiTimeoutMs),
    });
    const text = await res.text();
    if (!res.ok) {
      const err = new Error('HTTP ' + res.status + (text ? ': ' + text.slice(0, 300) : ''));
      err.status = res.status;
      throw err;
    }
    return JSON.parse(text);
  } catch (err) {
    const status = err.status != null ? err.status : err.statusCode;
    const code = err.code || (err.cause && err.cause.code) || '';
    if (attempt < 3 && isTransient(status, code)) {
      const delay = 2000 * Math.pow(2, attempt);
      log('api transient error (attempt ' + (attempt + 1) + '), retrying in ' + delay + 'ms:', err.message);
      await new Promise((r) => setTimeout(r, delay));
      return chat(messages, attempt + 1);
    }
    throw err;
  }
}

// ---------------------------------------------------------------------------
// Shell tool execution
// ---------------------------------------------------------------------------

function runShell(command) {
  return new Promise((resolve) => {
    const child = spawn('/bin/bash', ['-c', command], {
      cwd: workspace,
      env: Object.assign({}, process.env, { V2_AGENT: agent }),
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    child.stdin.end();
    let stdout = '', stderr = '', finished = false;
    const timer = setTimeout(() => {
      if (finished) return;
      finished = true;
      try { child.kill('SIGKILL'); } catch (e) { /* already gone */ }
      resolve({ code: 124, stdout, stderr: stderr + '\n[v2] command timed out after ' + cmdTimeoutMs + 'ms' });
    }, cmdTimeoutMs);
    child.stdout.on('data', (d) => { if (stdout.length < 200000) stdout += d; });
    child.stderr.on('data', (d) => { if (stderr.length < 200000) stderr += d; });
    child.on('error', (e) => {
      if (finished) return;
      finished = true; clearTimeout(timer);
      resolve({ code: 1, stdout, stderr: stderr + '\n[v2] spawn error: ' + e.message });
    });
    child.on('close', (code) => {
      if (finished) return;
      finished = true; clearTimeout(timer);
      resolve({ code: code == null ? 1 : code, stdout, stderr });
    });
  });
}

function toolResultText(r) {
  const MAX = 6000;
  let s = 'exit ' + r.code + '\n' + r.stdout;
  if (r.stderr) s += '\n' + r.stderr;
  if (s.length > MAX) s = s.slice(0, MAX) + '\n...[truncated]';
  return s;
}

// ---------------------------------------------------------------------------
// Loop guards (design rule 5 — in code, never in the prompt)
// ---------------------------------------------------------------------------

const MAX_NUDGES = 6;
let nudges = 0;
let lastSig = null, lastSigRun = 0;
let lastSendTarget = null, lastSendRun = 0;
let noToolStreak = 0;
const stats = { iterations: 0, tool_calls: 0, mails_sent: 0, nudges: 0 };

function normSig(cmd) { return String(cmd).replace(/\s+/g, ' ').trim(); }

// Extract a comparable (to, topic) target from a `v2 send ...` command so a
// drifting body to the SAME target still trips the guard (the i107 lesson:
// exact-arg hashing is defeated by per-attempt content drift).
function sendTarget(cmd) {
  // The send may be piped or sequenced (`echo x | ./v2 send ...`), so accept a
  // command-position start OR a shell separator before the verb — a bare
  // ^-anchor misses piped sends entirely (both for counting and for the
  // same-target loop guard).
  const m = String(cmd).match(/(?:^|[|;&])\s*\.?\/?v2\s+send\s+(.*)$/);
  if (!m) return null;
  const rest = m[1];
  const toM = rest.match(/--to[= ]("?)([^"\s]+)\1/) || null;
  const topicM = rest.match(/--topic[= ]("?)([^"\s]+)\1/) || null;
  if (toM && topicM) return toM[2] + '/' + topicM[2];
  // First two positional tokens (quoted or bare).
  const toks = [];
  const re = /"([^"]*)"|'([^']*)'|(\S+)/g;
  let t;
  while ((t = re.exec(rest)) && toks.length < 2) toks.push(t[1] || t[2] || t[3]);
  if (toks.length >= 2) return toks[0] + '/' + toks[1];
  return null;
}

function guardResult(cmd) {
  const sig = normSig(cmd);
  lastSigRun = sig === lastSig ? lastSigRun + 1 : 1;
  lastSig = sig;
  const target = sendTarget(cmd);
  if (target) {
    lastSendRun = target === lastSendTarget ? lastSendRun + 1 : 1;
    lastSendTarget = target;
  } else {
    lastSendRun = 0; lastSendTarget = null;
  }
  if (lastSendRun >= 5 || lastSigRun >= 5) return 'loop_guard';
  if (lastSendRun >= 3 || lastSigRun >= 3) return 'nudge';
  return null;
}

const NUDGE_REPEAT = 'Loop guard: you repeated the same action. Change your next action, or finish the run with ./v2 done.';
const NUDGE_ACT = 'Loop guard: reply without acting. Use the shell tool to do the next step of the task, or finish with ./v2 done.';

// ---------------------------------------------------------------------------
// Main loop
// ---------------------------------------------------------------------------

function result(status, stopReason, extra) {
  return Object.assign({
    status,
    stop_reason: stopReason,
    agent,
    task: taskPath,
    workspace,
    iterations: stats.iterations,
    tool_calls: stats.tool_calls,
    mails_sent: stats.mails_sent,
    nudges: stats.nudges,
    elapsed_ms: Date.now() - startedAt,
    done_summary: fs.existsSync(path.join(workspace, 'DONE'))
      ? fs.readFileSync(path.join(workspace, 'DONE'), 'utf8').trim() : null,
  }, extra || {});
}

function finish(res) {
  process.stdout.write(JSON.stringify(res, null, 2) + '\n');
  process.exit(res.status === 'done' ? 0 : res.status === 'error' ? 3 : 2);
}

async function main() {
  const messages = [
    { role: 'system', content: BOOTSTRAP },
    { role: 'user', content: 'Begin.' },
  ];
  log('v2 sandbox dispatch:', agent, '->', model);
  log('bootstrap:', BOOTSTRAP);

  for (let iter = 1; iter <= maxIters; iter++) {
    if ((Date.now() - startedAt) / 60000 >= maxMinutes) {
      finish(result('stopped', 'time_limit'));
    }
    let resp;
    try {
      resp = await chat(messages, 0);
    } catch (err) {
      finish(result('error', 'api_error', { error: String(err.message).slice(0, 500) }));
    }
    stats.iterations = iter;
    const choice = (resp.choices && resp.choices[0]) || {};
    const msg = choice.message || {};
    const calls = Array.isArray(msg.tool_calls) ? msg.tool_calls : [];

    if (!calls.length) {
      // Talking instead of acting — deterministic nudge, escalating stop.
      noToolStreak++;
      messages.push({ role: 'assistant', content: String(msg.content || '').slice(0, 2000) });
      if (noToolStreak >= 3) finish(result('stopped', 'no_tool_loop'));
      messages.push({ role: 'user', content: NUDGE_ACT });
      stats.nudges++; nudges++;
      if (nudges > MAX_NUDGES) finish(result('stopped', 'loop_guard'));
      continue;
    }
    noToolStreak = 0;
    messages.push({ role: 'assistant', tool_calls: calls, content: msg.content || '' });

    for (const call of calls) {
      stats.tool_calls++;
      const fn = call.function || {};
      let command = null;
      try {
        const parsed = typeof fn.arguments === 'string' ? JSON.parse(fn.arguments) : (fn.arguments || {});
        command = typeof parsed.command === 'string' ? parsed.command : null;
      } catch (e) { /* fall through to corrective result */ }
      if (command == null) {
        // Dispatcher-owned validation: correct the model instead of crashing.
        messages.push({
          role: 'tool',
          tool_call_id: call.id,
          content: 'invalid arguments: expected JSON {"command":"..."}. Resend the call with a command string.',
        });
        continue;
      }
      log('iter', iter, 'shell:', command.slice(0, 160));
      const r = await runShell(command);
      messages.push({ role: 'tool', tool_call_id: call.id, content: toolResultText(r) });
      if (/(?:^|[|;&])\s*\.?\/?v2\s+send\b/.test(command) && r.code === 0) stats.mails_sent++;

      const guard = guardResult(command);
      if (guard === 'loop_guard') finish(result('stopped', 'loop_guard', { loop_command: normSig(command).slice(0, 200) }));
      if (guard === 'nudge') {
        messages.push({ role: 'user', content: NUDGE_REPEAT });
        stats.nudges++; nudges++;
        if (nudges > MAX_NUDGES) finish(result('stopped', 'loop_guard'));
      }
    }

    if (fs.existsSync(path.join(workspace, 'DONE'))) {
      finish(result('done', 'done'));
    }
  }
  finish(result('stopped', 'max_iters'));
}

main().catch((err) => {
  process.stdout.write(JSON.stringify(result('error', 'exception', { error: String(err && err.message || err).slice(0, 500) }), null, 2) + '\n');
  process.exit(3);
});
