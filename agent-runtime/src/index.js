#!/usr/bin/env node
/**
 * bizagent-agent — OpenAI-compatible tool-calling agent for BizAgent dispatch.
 *
 * Flags align with control-plane launches:
 *   -f / --prompt-file  prompt path (dispatch uses this)
 *   -p / --prompt       inline prompt
 *   -y / --yes          auto-approve destructive tools
 *   -m / --model        model id
 *   --provider          grok | chatgpt | claude | gemini | venice | ollama | …
 *   --base-url          override API base URL
 *   -k / --api-key      override API key
 */
'use strict';

const { program } = require('commander');
const crypto = require('crypto');
const fs = require('fs').promises;
const fsSync = require('fs');
const os = require('os');
const path = require('path');
const readline = require('readline');
const { spawnSync } = require('child_process');
const { createClient, chatCompletion, sanitizeMessages, isLlmApiMode } = require('./client');
const { resolveProvider, listProviders } = require('./providers');
const {
  TOOLS,
  DESTRUCTIVE_TOOLS,
  executeToolCall,
  helperToolsForKind,
  MAIL_TOOLS,
  withToolTimeout,
} = require('./tools');
const {
  archiveHandledInboxMail,
  bodiesTextForVision,
  isMailTool,
  mailToolsEnabled,
} = require('./mail-tools');
const { buildSystemPrompt } = require('./system-prompt');
const { startMcpFromHub, stopMcp, getMcpSession } = require('./mcp-client');
const { isHelperProcess } = require('./helpers');
const { buildUserContent, loadVisionBlocks, looksImageRelated, parseVisionPaths, collectAttachmentImages, MAX_IMAGES } = require('./vision');
const { collectFormSecrets, installConsoleScrubbing } = require('./secret-scrub');

// DGen form secrets must never persist in dispatch logs: tool results carrying
// form field values feed the model context (required), but the model echoes
// them in reasoning/prose and every stdout line lands in dispatch-<slug>.log.
// Install the console scrubber before any output; secrets are collected from
// tool results as they happen (see src/secret-scrub.js).
installConsoleScrubbing();

// Provider-specific reasoning field names (verified for Venice, Grok; others from provider docs)
const REASONING_FIELDS = {
  venice: ['reasoning_content'],
  grok: ['reasoning_content', 'reasoning'],
  chatgpt: ['reasoning'],
  claude: ['thinking'],
  gemini: ['reasoning'],
  openrouter: ['reasoning'],
  ollama: [],
};

function extractReasoning(msg, provider) {
  const fields = REASONING_FIELDS[provider];
  if (fields === null) return null;
  const providerFields = fields || [];
  for (const field of providerFields) {
    const content = msg[field];
    if (typeof content === 'string' && content.trim()) {
      return content;
    }
  }
  // fallback for unknown providers: check known fields
  const known = ['reasoning_content', 'reasoning', 'thinking'];
  for (const field of known) {
    const content = msg[field];
    if (typeof content === 'string' && content.trim()) {
      return content;
    }
  }
  return null;
}

function envInt(name, dflt) {
  const n = Number(process.env[name]);
  return Number.isFinite(n) ? Math.floor(n) : dflt;
}

// Iteration cap (tool-loop backstop). Default 100; operators raise it with
// BIZAGENT_AGENT_MAX_ITERATIONS. The hard ceiling keeps a runaway env value
// from disabling the backstop entirely; tune it past 120 (no code edit) with
// BIZAGENT_AGENT_MAX_ITERATIONS_CEILING (default 120). The loop guard
// (nudge/stop) remains the runaway backstop regardless of the cap.
function maxIterations() {
  return Math.min(
    Math.max(envInt("BIZAGENT_AGENT_MAX_ITERATIONS", 100), 5),
    Math.max(envInt("BIZAGENT_AGENT_MAX_ITERATIONS_CEILING", 120), 5),
  );
}
const MAX_ITERATIONS = maxIterations();

// Loop guard (2026-10-25): agents occasionally degenerate into re-issuing the
// byte-identical tool call until the iteration cap (observed 50+ identical
// greps in dispatch logs). Track consecutive identical signatures — tool name
// + stable hash of parsed args — nudge the model after N repeats, and stop the
// tool loop after M so the turn ends with a summary instead of burning all
// iterations. Thresholds are env-tunable; MAX_ITERATIONS stays as-is.
function loopGuardThresholds() {
  const clamp = (v, dflt, min, max) => {
    const n = Number(v);
    if (!Number.isFinite(n)) return dflt;
    return Math.max(min, Math.min(max, Math.floor(n)));
  };
  return {
    nudge: clamp(process.env.BIZAGENT_AGENT_LOOP_NUDGE, 3, 2, 50),
    stop: clamp(process.env.BIZAGENT_AGENT_LOOP_STOP, 5, 3, 100),
  };
}

/** Stable signature for a tool call: name + sha256 of the parsed args object. */
function toolCallSignature(name, args) {
  let canonical;
  try {
    canonical = JSON.stringify(args, Object.keys(args || {}).sort());
  } catch (_err) {
    canonical = String(args);
  }
  const hash = crypto.createHash('sha256').update(`${name}\n${canonical}`).digest('hex');
  return `${name}:${hash}`;
}

const LOOP_NUDGE_TEXT =
  'You have issued the identical tool call repeatedly in a row. The result will not change. ' +
  'Do NOT repeat it. Re-read the last tool result, pick a different approach, or if the work ' +
  'is done/blocked, stop and summarize.';

/**
 * Deterministic result-injection for repeated tool calls (2026-12-07, live
 * ternary dispatches): a weak model re-issues the identical call even after a
 * user-message nudge, burning the turn until the guard kills it. When the
 * guard fires (nudge/diagnose), the repeated call is NOT executed again — the
 * tool result slot itself carries the correction, in result position where the
 * model actually reads it. The previous identical call's result is already in
 * the conversation, so no information is lost.
 */
function loopGuardToolResult({ name, argsJson }) {
  return JSON.stringify({
    success: false,
    loop_guard: true,
    repeated_tool: name,
    repeated_args: argsJson,
    error:
      `Loop guard: this exact ${name} call was already executed and its result is above — repeating it changes nothing. ` +
      'Do NOT issue this same call again. Take a DIFFERENT next action now: act on the results you already have ' +
      '(write the file / send the reply / archive the mail), try a different approach, ' +
      'or if the work is done or blocked, stop calling tools and summarize.',
  });
}

// Stride-aware cycle detection (2026-11-30): the consecutive-identical guard
// above only catches period-1 repeats, so period-2/3 cycles (read A, read B,
// ls, repeat — Mark's production loop) slipped past it. Mirrors the engine's
// periodic-stride detection shape (_periodic_tool_loop in beakernet-engine
// serve.py): the tail of the signature sequence is periodic with period k when
// the last min_periods*k entries form k-length repeating blocks.
const LOOP_STRIDE_MAX_PERIOD = 8;
const LOOP_STRIDE_MIN_PERIODS = 3;

/**
 * Return the period k (2..maxPeriod) when the TAIL of the signature sequence
 * is periodic — the last minPeriods*k entries form k-length repeating blocks —
 * else 0. Period 1 (back-to-back identical calls) is left to the
 * consecutive-duplicate guard.
 */
function periodicToolLoop(
  sigs,
  maxPeriod = LOOP_STRIDE_MAX_PERIOD,
  minPeriods = LOOP_STRIDE_MIN_PERIODS,
) {
  const n = Array.isArray(sigs) ? sigs.length : 0;
  for (let k = 2; k <= maxPeriod; k++) {
    const span = minPeriods * k;
    if (n < span) continue;
    let periodic = true;
    for (let i = k; i < span; i++) {
      if (sigs[n - span + i] !== sigs[n - span + i - k]) {
        periodic = false;
        break;
      }
    }
    if (periodic) return k;
  }
  return 0;
}

const LOOP_STRIDE_NUDGE_TEXT =
  'Your recent tool calls repeat in a fixed cycle (the same call(s) recurring ' +
  'at a constant interval). The results will not change. Break the cycle: ' +
  're-read the last tool result, take a DIFFERENT approach, or if the work is ' +
  'done/blocked, stop calling tools and summarize.';

// Loop-guard policy (2026-12-26 hub incident): the old second-strike response
// raised the sampling temperature — that converts "stuck search" into "erratic
// wander" (the model starts doing random unrelated work at high temperature).
// Instead the second strike injects a DIAGNOSTIC HINT into the retry context
// (the tool may be failing/hanging; narrow the request or change approach) and
// the third strike still forces a no-tools summary. Temperature is never
// touched by the guard.
const LOOP_DIAGNOSE_TEXT =
  'Loop guard: the same tool-call cycle persisted after the previous warning. ' +
  'A tool may be failing, hanging, or returning the same error every time. Do ' +
  'NOT keep retrying the same calls. Diagnose instead: try a narrower path or ' +
  'a smaller request, list files before searching, use a different tool or ' +
  'approach, and if the work is blocked, stop calling tools and summarize now.';

// Mirror of the control plane's safeConversationFileStem (hub-turn-safety.js):
// conversation ids are already constrained; this only sanitizes for filenames.
function safeConversationFileStemLocal(conversationId) {
  return (
    String(conversationId || '')
      .replace(/[^a-zA-Z0-9._-]/g, '_')
      .slice(0, 120) || 'unknown'
  );
}

/**
 * Fallback-summary delivery (2026-12-08): when the loop guard (or the
 * iteration cap) ends the tool loop, the final text-only summary used to go to
 * stdout only — debug logs nobody reads — so the turn looked like a no-reply
 * failure. Deliver it through the same channel a normal reply uses:
 *   - product agents: hub mail via <hub>/scripts/write-message.sh
 *     (--to hub --from <slug>, conversation id threaded when known);
 *   - hub turns: the CP-reserved reply body (.bizagent/pending-replies/
 *     <cid>.body.md) — the file the console turn reads as the reply. Never
 *     clobber a reply the agent already wrote: only an empty/absent reserved
 *     body is filled.
 * Best-effort by design: a delivery failure must never crash the turn (the
 * stdout copy stays). Helpers never deliver (they are read-only workers).
 */
function deliverFallbackSummary(text, { loopGuard } = {}) {
  const body = String(text || '').trim();
  if (!body) return false;
  const slug = String(process.env.BIZAGENT_AGENT_SLUG || '').trim();
  const hub = process.env.BIZAGENT_HUB || process.cwd();
  const conversationId = String(process.env.BIZAGENT_CONVERSATION_ID || '').trim();
  // Interactive runs (no dispatch env) and helpers stay stdout-only.
  if (!slug || isHelperProcess()) return false;
  const subject = loopGuard
    ? 'Loop-guard fallback summary (tool loop ended)'
    : 'Iteration-cap fallback summary (tool budget exhausted)';
  try {
    if (slug === 'hub') {
      if (!conversationId) return false;
      const reservedDir = path.join(hub, '.bizagent', 'pending-replies');
      const reservedPath = path.join(
        reservedDir,
        `${safeConversationFileStemLocal(conversationId)}.body.md`,
      );
      let existing = '';
      try {
        existing = fsSync.readFileSync(reservedPath, 'utf8');
      } catch (_err) {
        /* absent -> deliver */
      }
      if (existing.trim()) {
        console.log(
          'Loop-guard fallback: reserved reply body already non-empty — summary not delivered',
        );
        return false;
      }
      fsSync.mkdirSync(reservedDir, { recursive: true });
      fsSync.writeFileSync(reservedPath, `${body}\n`);
      console.log(
        `Loop-guard fallback: summary delivered to reserved reply body (${path.basename(reservedPath)})`,
      );
      return true;
    }
    // Product agent: send hub mail through the standard send script.
    const script = path.join(hub, 'scripts', 'write-message.sh');
    if (!fsSync.existsSync(script)) {
      console.error(`Loop-guard fallback delivery failed: missing ${script}`);
      return false;
    }
    const bodyFile = path.join(
      os.tmpdir(),
      `bizagent-fallback-${process.pid}-${Date.now()}.md`,
    );
    fsSync.writeFileSync(bodyFile, body);
    const args = [
      script,
      '--to', 'hub',
      '--from', slug,
      '--subject', subject,
      '--body-file', bodyFile,
    ];
    if (conversationId) args.push('--conversation-id', conversationId);
    const res = spawnSync('bash', args, { encoding: 'utf8', timeout: 30000 });
    try {
      fsSync.unlinkSync(bodyFile);
    } catch (_err) {
      /* ignore */
    }
    if (res.error || (res.status !== 0 && res.status !== null)) {
      console.error(
        `Loop-guard fallback delivery failed: ${
          String((res.stderr || '') + (res.error ? ` ${res.error.message}` : '')).slice(0, 300)
        }`,
      );
      return false;
    }
    console.log('Loop-guard fallback: summary delivered via write-message');
    return true;
  } catch (err) {
    console.error(`Loop-guard fallback delivery error: ${err && err.message}`);
    return false;
  }
}

program
  .name('bizagent-agent')
  .description('BizAgent OpenAI-compatible coding agent runtime')
  .option('-m, --model <model>', 'Model id')
  .option('-p, --prompt <prompt>', 'Single prompt string')
  .option('-f, --prompt-file <file>', 'Path to a file containing the prompt')
  .option('-k, --api-key <key>', 'API key (else provider key env)')
  .option(
    '--provider <name>',
    `Provider: ${listProviders().join('|')} (or set BIZAGENT_AGENT_PROVIDER)`,
  )
  .option('--base-url <url>', 'OpenAI-compatible base URL override')
  .option(
    '--thinking <level>',
    'Thinking level for Ollama models: low|off (think:false) or medium|on|high (think:true). ' +
      'Routed through the Ollama native API; other providers ignore it. ' +
      'Env: BIZAGENT_AGENT_THINKING',
  )
  .option('-y, --yes', 'Auto-confirm destructive tool actions')
  .option('--helper', 'Read-only in-turn helper (no writes, mail, or nested hire)')
  .option('--list-providers', 'Print built-in providers and exit')
  .option('--list-tools', 'Print tool names and exit')
  .parse();

const opts = program.opts();

if (opts.listProviders) {
  const { PROVIDERS } = require('./providers');
  for (const [name, p] of Object.entries(PROVIDERS)) {
    console.log(
      `${name}\t${p.baseURL}\tkey=${p.keyEnv}\tdefault=${p.defaultModel}`,
    );
  }
  process.exit(0);
}

async function listToolsAndExit() {
  let mcpTools = [];
  try {
    const session = await startMcpFromHub();
    mcpTools = session.getOpenAiTools();
  } catch (err) {
    console.error(`[mcp] list-tools soft-fail: ${err.message || err}`);
  }
  for (const t of TOOLS) {
    console.log(`${t.function.name}\t${t.function.description.slice(0, 80)}`);
  }
  // Messaging tool contract: listed only when the gate is enabled (default
  // ON; opt out via mail_tools: false).
  if (!helperMode() && mailToolsEnabled()) {
    for (const t of MAIL_TOOLS) {
      console.log(`${t.function.name}\t${t.function.description.slice(0, 80)}`);
    }
  }
  for (const t of mcpTools) {
    console.log(`${t.function.name}\t${t.function.description.slice(0, 80)}`);
  }
  await stopMcp().catch(() => {});
  process.exit(0);
}

function parseToolArgs(toolCall) {
  try {
    const raw = toolCall.function.arguments || '{}';
    return typeof raw === 'string' ? JSON.parse(raw || '{}') : raw || {};
  } catch (err) {
    return { __parse_error: err.message, __raw: String(toolCall.function.arguments || '').slice(0, 500) };
  }
}

/** One-line human progress for dispatch logs (stdout → dispatch-<slug>.log). */
function toolProgressLine(name, args) {
  const a = args && typeof args === 'object' ? args : {};
  switch (name) {
    case 'read_file':
      return `→ read_file ${a.path || ''}`.trim();
    case 'write_file':
      return `→ write_file ${a.path || ''}`.trim();
    case 'search_replace':
      return `→ search_replace ${a.path || ''}`.trim();
    case 'delete_file':
      return `→ delete_file ${a.path || ''}`.trim();
    case 'list_directory':
      return `→ list_directory ${a.path || '.'}`.trim();
    case 'glob_files':
      return `→ glob_files ${a.pattern || ''}`.trim();
    case 'grep_search':
      return `→ grep_search ${JSON.stringify(a.pattern || '').slice(0, 60)}`.trim();
    case 'execute_shell_command':
      return `→ shell ${String(a.command || '').slice(0, 100)}`.trim();
    case 'fetch_url':
      return `→ fetch_url ${String(a.url || '').slice(0, 80)}`.trim();
    case 'hire_helper':
      return `→ hire_helper ${a.kind || ''}`.trim();
    default:
      if (typeof name === 'string' && name.startsWith('mcp__')) {
        return `→ ${name}`;
      }
      return `→ ${name || 'tool'}`;
  }
}

function helperMode() {
  return !!(opts.helper || isHelperProcess());
}

function activeTools() {
  if (helperMode()) {
    return helperToolsForKind(process.env.BIZAGENT_HELPER_KIND);
  }
  const session = getMcpSession();
  const mcpTools = session ? session.getOpenAiTools() : [];
  // Messaging tool contract (docs/2026-12-11-messaging-tool-contract.md):
  // inbox_read / mail_get / send_message are ON by default (operator
  // decision 2026-12-27; opt out via mail_tools: false) — offered only when
  // enabled, never to helpers.
  const mailTools = mailToolsEnabled() ? MAIL_TOOLS : [];
  const base = TOOLS.concat(mailTools);
  return mcpTools.length ? base.concat(mcpTools) : base;
}

module.exports = {
  extractReasoning,
  toolCallSignature,
  loopGuardThresholds,
  periodicToolLoop,
  maxIterations,
  deliverFallbackSummary,
  LOOP_NUDGE_TEXT,
  LOOP_STRIDE_NUDGE_TEXT,
  LOOP_DIAGNOSE_TEXT,
};

if (require.main === module) {
  if (opts.listTools) {
    listToolsAndExit().catch((err) => {
      console.error(err);
      process.exit(1);
    });
  } else {
    let resolved;
    try {
      resolved = resolveProvider({
        provider: opts.provider,
        baseURL: opts.baseUrl,
        apiKey: opts.apiKey,
        model: opts.model,
      });
    } catch (err) {
      console.error(`Error: ${err.message || err}`);
      process.exit(1);
    }

    if (!resolved.apiKey && !isLlmApiMode()) {
      console.error(
        `Error: API key required. Pass -k, set ${resolved.keyEnv}, or BIZAGENT_AGENT_API_KEY.`,
      );
      console.error(`Provider=${resolved.provider} baseURL=${resolved.baseURL}`);
      process.exit(1);
    }

    const client = createClient({
      apiKey: resolved.apiKey,
      baseURL: resolved.baseURL,
      provider: resolved.provider,
    });

    const rl = readline.createInterface({
      input: process.stdin,
      output: process.stdout,
    });

    function ask(q) {
      return new Promise((resolve) => rl.question(q, (answer) => resolve(answer)));
    }

    async function getInitialPrompt() {
      if (opts.prompt) return opts.prompt;
      if (opts.promptFile) {
        return fs.readFile(path.resolve(opts.promptFile), 'utf8');
      }
      return null;
    }

    async function confirm(toolName, args) {
      if (opts.yes) return true;
      const summary = `${toolName}: ${JSON.stringify(args).slice(0, 200)}`;
      const answer = await ask(`Allow? [y/N] ${summary} `);
      return answer.trim().toLowerCase() === 'y';
    }

    async function runAgent(userMessage, imageBlocks = []) {
      const helper = helperMode();
      const session = helper ? null : getMcpSession();
      const mcpNames = session ? session.getOpenAiTools().map((t) => t.function.name) : [];
      const messages = [
        {
          role: 'system',
          content: buildSystemPrompt({
            cwd: process.cwd(),
            mcpToolNames: mcpNames,
            helper,
          }),
        },
        { role: 'user', content: buildUserContent(userMessage, imageBlocks) },
      ];
      if (imageBlocks.length) {
        console.log(`Vision: attaching ${imageBlocks.length} image(s) to this turn`);
      }

      // Vision attachments read mid-turn (framework rework §4d replacement):
      // when the agent read_files a mail whose body carries an `Attachments:`
      // block, the runtime attaches the referenced images to the model context
      // as a user message right after the tool results. `seenVisionPaths` is
      // seeded with the turn prompt's marker paths so a re-read of already
      // attached mail never double-attaches. Kill switch:
      // BIZAGENT_AGENT_VISION_READ_ATTACH=0 disables (default on).
      const seenVisionPaths = new Set(parseVisionPaths(userMessage));
      const visionReadAttachEnabled = () =>
        !/^(0|false|off)$/i.test(String(process.env.BIZAGENT_AGENT_VISION_READ_ATTACH || '').trim());
      let midTurnVisionCount = 0;
      let midTurnVisionMsg = null;

      let iteration = 0;
      let consecutiveParseErrors = 0;
      const tools = activeTools();
      const loopGuard = loopGuardThresholds();
      let lastSignature = null;
      let identicalStreak = 0;
      // Stride-aware guard state + nudge ladder: nudge #1 repeats the warning
      // text, nudge #2 injects a diagnostic hint (a tool may be failing or
      // hanging — narrow the request or change approach; temperature is NOT
      // touched: escalation made stuck turns erratic, 2026-12-26), nudge #3
      // forces a no-tools summary turn. A repeated identical nudge
      // demonstrably fails to break temp-0.2 cycles (Mark/Sal, 2026-11-28).
      const sigHistory = [];
      let nudgeCount = 0;
      let forceSummarize = false;
      let guardNudgedThisResponse = false;

      while (iteration < MAX_ITERATIONS) {
        iteration += 1;
        guardNudgedThisResponse = false;
        let completion;
        try {
          completion = await chatCompletion(
            client,
            resolved.model,
            messages,
            tools,
            {
              thinking: String(
                opts.thinking || process.env.BIZAGENT_AGENT_THINKING || '',
              ).trim(),
            },
          );
        } catch (err) {
          // Soft-fail: provider/model can't take image content → one text-only
          // retry so the turn still completes and the operator gets told why.
          if (imageBlocks.length && iteration === 1 && looksImageRelated(err)) {
            console.error(
              `Vision: provider/model rejected the image(s) (${err.status || ''} ${(err.error && err.error.message) || err.message || err}).`.trim(),
            );
            imageBlocks = [];
            messages[1] = {
              role: 'user',
              content: `${String(userMessage)}\n\n[Control plane: the provider/model rejected the attached image(s), so this turn is text-only. If the operator asked about the image(s), tell them this model cannot view images.]`,
            };
            continue;
          }
          // Same soft-fail for images attached mid-turn from a read mail.
          if (midTurnVisionMsg && looksImageRelated(err)) {
            console.error(
              `Vision: provider/model rejected the mid-turn image(s) (${err.status || ''} ${(err.error && err.error.message) || err.message || err}).`.trim(),
            );
            midTurnVisionMsg.content =
              '[Control plane: the image attachment(s) from the file you read were dropped — this provider/model rejected image content. Answer from the text; say so if the sender asked about the images.]';
            midTurnVisionMsg = null;
            continue;
          }
          throw err;
        }
        midTurnVisionMsg = null;
        const choice = completion.choices && completion.choices[0];
        if (!choice || !choice.message) {
          console.error('Error: empty model response');
          break;
        }
        const msg = choice.message;
        const reasoning = extractReasoning(msg, resolved.provider);
        if (reasoning) {
          reasoning.split('\n').forEach((line) => {
            if (line.trim()) console.log(`Thinking: ${line.trim()}`);
          });
        }

        if (msg.content) {
          console.log(msg.content);
        }

        if (!msg.tool_calls || msg.tool_calls.length === 0) {
          if (helper && process.env.BIZAGENT_HELPER_RESULT && msg.content) {
            try {
              require('fs').writeFileSync(
                process.env.BIZAGENT_HELPER_RESULT,
                String(msg.content),
                'utf8',
              );
            } catch (_e) { /* ignore */ }
          }
          break;
        }

        messages.push(msg);

        // Vision replacement (framework rework §4d): images queued by a
        // read_file of a mail with an `Attachments:` block are attached as a
        // user message after this batch of tool results.
        let pendingVisionBlocks = null;
        for (const toolCall of msg.tool_calls) {
          const args = parseToolArgs(toolCall);
          const name = toolCall.function && toolCall.function.name;

          // Loop guard: (1) consecutive identical calls (period 1) and
          // (2) periodic stride cycles (period 2..8, engine-mirrored). Both
          // feed one nudge ladder — see sigHistory/nudgeCount above.
          const signature = toolCallSignature(name, args);
          if (signature === lastSignature) {
            identicalStreak += 1;
          } else {
            lastSignature = signature;
            identicalStreak = 1;
          }
          sigHistory.push(signature);

          let guardAction = null;
          let guardPeriod = 1;
          if (identicalStreak >= loopGuard.stop) {
            guardAction = 'stop';
          } else if (identicalStreak >= loopGuard.nudge) {
            guardAction = nudgeCount === 0 ? 'nudge' : nudgeCount === 1 ? 'diagnose' : 'stop';
          }
          if (!guardAction && !guardNudgedThisResponse) {
            const period = periodicToolLoop(sigHistory);
            if (period > 0) {
              guardAction = nudgeCount === 0 ? 'nudge' : nudgeCount === 1 ? 'diagnose' : 'stop';
              guardPeriod = period;
            }
          }

          if (guardAction === 'stop') {
            console.log(
              `Loop guard: tool-call loop persisted after ${nudgeCount} nudge(s)` +
                (guardPeriod > 1 ? ` (period-${guardPeriod} cycle)` : '') +
                ' — ending tool loop',
            );
            forceSummarize = true;
            iteration = MAX_ITERATIONS; // fall through to the final-summary path
            break;
          }
          if (guardAction === 'diagnose') {
            nudgeCount = 2;
            console.log(
              `Loop guard: cycle persisted after nudge` +
                (guardPeriod > 1 ? ` (period-${guardPeriod})` : '') +
                ' — injecting diagnostic hint for the retry',
            );
          } else if (guardAction === 'nudge') {
            nudgeCount = 1;
            console.log(
              `Loop guard: ` +
                (guardPeriod > 1
                  ? `periodic tool-call cycle detected (period ${guardPeriod})`
                  : `identical tool call repeated ${identicalStreak}x`) +
                ' — nudging model',
            );
          }

          // Deterministic interception (2026-12-07): a nudged/diagnosed call is
          // a repeat — do not execute it again. The correction rides in the
          // tool-result slot (result position beats a bare user nudge for weak
          // models); the real result of this exact call is already above.
          if (guardAction === 'nudge' || guardAction === 'diagnose') {
            messages.push({
              tool_call_id: toolCall.id,
              role: 'tool',
              content: loopGuardToolResult({
                name,
                argsJson: JSON.stringify(args).slice(0, 300),
              }),
            });
            messages.push({
              role: 'user',
              content:
                guardAction === 'diagnose'
                  ? LOOP_DIAGNOSE_TEXT
                  : guardPeriod > 1
                    ? LOOP_STRIDE_NUDGE_TEXT
                    : LOOP_NUDGE_TEXT,
            });
            guardNudgedThisResponse = true;
            continue;
          }

          if (args.__parse_error) {
            consecutiveParseErrors += 1;
            messages.push({
              tool_call_id: toolCall.id,
              role: 'tool',
              content: JSON.stringify({
                success: false,
                error: `Invalid JSON in tool arguments: ${args.__parse_error}`,
                hint: 'Retry the tool call with valid JSON arguments.',
                raw_preview: args.__raw,
              }),
            });
            if (consecutiveParseErrors >= 3) {
              console.error('Error: too many tool-argument parse failures; stopping');
              return;
            }
            continue;
          }
          consecutiveParseErrors = 0;

          if (helper) {
            const helperOk = helperToolsForKind(process.env.BIZAGENT_HELPER_KIND).some(
              (t) => t.function.name === name,
            );
            if (!helperOk) {
              messages.push({
                tool_call_id: toolCall.id,
                role: 'tool',
                content: JSON.stringify({
                  success: false,
                  error: 'Helpers are read-only and cannot write, run shell, send mail, or hire.',
                }),
              });
              continue;
            }
          }

          if (DESTRUCTIVE_TOOLS.has(name)) {
            const allowed = await confirm(name, args);
            if (!allowed) {
              messages.push({
                tool_call_id: toolCall.id,
                role: 'tool',
                content: JSON.stringify({
                  success: false,
                  error: 'User denied this action.',
                }),
              });
              continue;
            }
          }

          // Always show tool activity on stdout so dispatch-*.log is watchable even
          // when the model emits tool_calls with no assistant prose ("thinking").
          const progress = toolProgressLine(name, args);
          console.log(progress);

          let result;
          try {
            const mcp = getMcpSession();
            if (mcp && mcp.isMcpTool(name)) {
              // withToolTimeout (2026-12-26 hub incident): every tool execution
              // is hard-bounded; a hung call returns a clear timed_out error to
              // the model instead of stalling the turn after a long silence.
              result = await withToolTimeout(name, mcp.callTool(name, args));
            } else {
              result = await withToolTimeout(name, executeToolCall(toolCall));
            }
          } catch (err) {
            result = {
              success: false,
              error: err.message || String(err),
              hint: 'Fix the error or try a different approach; re-read files if paths were wrong.',
            };
          }
          // If this result carries a DGen form response, remember its field
          // values so the console scrubber can keep them out of the logs.
          collectFormSecrets(result);

          // Vision replacement (framework rework §4d): a read_file of a mail
          // with an `Attachments:` block queues the referenced images; they
          // are attached as a user message after this batch of tool results.
          // The messaging tools (inbox_read / mail_get) return mail bodies as
          // tool results, so they feed the same path — an attachment block in
          // a mail read through the contract tools attaches exactly like one
          // read through read_file.
          const visionSourceText =
            name === 'read_file'
              ? result && result.success !== false && typeof result.content === 'string'
                ? result.content
                : ''
              : isMailTool(name)
                ? bodiesTextForVision(result)
                : '';
          if (
            visionSourceText &&
            !helper &&
            visionReadAttachEnabled() &&
            midTurnVisionCount < MAX_IMAGES
          ) {
            try {
              const rels = collectAttachmentImages(visionSourceText, {
                hubRoot: process.env.BIZAGENT_HUB || process.cwd(),
                seen: seenVisionPaths,
                budget: MAX_IMAGES - midTurnVisionCount,
              });
              if (rels.length) {
                pendingVisionBlocks = loadVisionBlocks(rels);
                midTurnVisionCount += pendingVisionBlocks.length;
              }
            } catch (_err) {
              /* vision attach is best-effort — never fail the read */
            }
          }

          const ok =
            result &&
            (result.success === true ||
              (result.success !== false && !result.error));
          if (!ok) {
            const errMsg = (result && (result.error || result.message)) || 'failed';
            console.log(`  ↳ fail: ${String(errMsg).slice(0, 200)}`);
          } else if (process.env.BIZAGENT_AGENT_VERBOSE === '1') {
            console.log('  ↳ ok');
          }

          messages.push({
            tool_call_id: toolCall.id,
            role: 'tool',
            content: JSON.stringify(result),
          });
        }

        // Attach images queued by read_file this batch (after ALL tool results,
        // so the tool messages stay contiguous behind their assistant turn).
        if (pendingVisionBlocks && pendingVisionBlocks.length && !forceSummarize) {
          midTurnVisionMsg = {
            role: 'user',
            content: [
              {
                type: 'text',
                text: `[Vision] ${pendingVisionBlocks.length} image attachment(s) from the file you just read are attached to this message as image content — you can see them directly; do not re-read the image files with file tools.`,
              },
              ...pendingVisionBlocks,
            ],
          };
          messages.push(midTurnVisionMsg);
          console.log(`Vision: attaching ${pendingVisionBlocks.length} image(s) from a read file's Attachments block`);
        }

        if (iteration >= MAX_ITERATIONS) break;
      }

      if (iteration >= MAX_ITERATIONS) {
        if (forceSummarize) {
          console.error('Warning: loop guard ended the tool loop — forcing a no-tools summary');
        } else {
          console.error(
            `Warning: stopped after ${MAX_ITERATIONS} tool iterations (set BIZAGENT_AGENT_MAX_ITERATIONS / BIZAGENT_AGENT_MAX_ITERATIONS_CEILING to raise)`,
          );
        }
        // One last chance for a text summary without tools. No explicit
        // temperature: the per-provider sampling block applies (the old
        // hardcoded 0.2 kept the summary in the very regime that caused the
        // loop). The guard never touches temperature (2026-12-26 policy
        // change — escalation made stuck turns erratic).
        try {
          messages.push({
            role: 'user',
            content: forceSummarize
              ? 'Loop guard: the tool loop was ended after repeated loop-guard warnings. Stop using tools. Summarize what you completed, what is left, and any blockers. Be strictly honest: base the summary ONLY on tool results you actually observed in this conversation — if you did not see a successful tool result for a step, report that step as NOT done. Never claim work you did not observe.'
              : 'You hit the tool iteration limit. Stop using tools. Summarize what you completed, what is left, and any blockers. Be strictly honest: base the summary ONLY on tool results you actually observed in this conversation — never claim work you did not observe.',
          });
          const final = await chatCompletion(
            client,
            resolved.model,
            messages,
            undefined,
            {},
          );
          const text =
            final.choices &&
            final.choices[0] &&
            final.choices[0].message &&
            final.choices[0].message.content;
          if (text) {
            console.log(text);
            // Deliver through the normal reply channel (hub mail for product
            // agents, reserved reply body for hub turns) — stdout alone is
            // debug-only and the interlocutor would see silence.
            deliverFallbackSummary(text, { loopGuard: forceSummarize });
          }
        } catch (_err) {
          /* ignore summary failure */
        }
      }
    }

    async function interactiveLoop() {
      console.log(
        `bizagent-agent (${resolved.provider} / ${resolved.model}). Type "exit" to quit.`,
      );
      while (true) {
        const input = await ask('\n> ');
        if (input.trim().toLowerCase() === 'exit') break;
        if (!input.trim()) continue;
        await runAgent(input);
        try {
          archiveHandledInboxMail();
        } catch (_err) {
          /* best-effort */
        }
      }
    }

    (async () => {
      let mcpStarted = false;
      try {
        // MCP soft-fails internally; never blocks built-ins.
        try {
          await startMcpFromHub();
          mcpStarted = true;
        } catch (err) {
          console.error(`[mcp] startup soft-fail: ${err.message || err}`);
        }
        const initialPrompt = await getInitialPrompt();
        if (initialPrompt) {
          // Images the control plane marked in the turn prompt (vision).
          const imageBlocks = loadVisionBlocks(parseVisionPaths(initialPrompt));
          await runAgent(initialPrompt, imageBlocks);
          // Messaging tool contract, archive Option A ("handled" trigger):
          // mail ids this turn's inbox_read returned are archived on a clean
          // exit; a crash or non-zero exit leaves them pending. Best-effort.
          try {
            archiveHandledInboxMail();
          } catch (err) {
            console.error(`mail-tools: archive error: ${err && err.message}`);
          }
        } else {
          await interactiveLoop();
        }
      } catch (err) {
        // Prefer full provider body so control-plane can classify credits/auth/etc.
        const status =
          err &&
          (err.status || err.statusCode || (err.response && err.response.status));
        const body =
          (err && err.error && (err.error.message || JSON.stringify(err.error))) ||
          (err && err.message) ||
          String(err);
        const line = status ? `Error: ${status} ${body}` : `Error: ${body}`;
        console.error(line);
        // Operator-facing one-liner (also lands in dispatch-*.stderr for CP alerts).
        const lower = String(body).toLowerCase();
        if (
          /used all available credits|spending limit|purchase more credits|insufficient.?credit|payment required|usage balance exhausted/.test(
            lower,
          )
        ) {
          console.error(
            'FATAL: LLM API credits / spending limit exhausted. Top up or raise the limit at the provider console, then retry.',
          );
        } else if (
          status === 401 ||
          /invalid.?api.?key|unauthorized|authentication/.test(lower)
        ) {
          console.error(
            'FATAL: LLM API authentication failed. Check the provider API key in `.bizagent/env`.',
          );
        } else if (status === 429 || /rate.?limit|too many requests/.test(lower)) {
          console.error(
            'FATAL: LLM API rate limit. Wait and retry, or reduce concurrency.',
          );
        }
        try {
          rl.close();
        } catch (_e) {
          /* ignore */
        }
        process.exit(1);
      }
      try {
        rl.close();
      } catch (_e) {
        /* ignore */
      }
      if (mcpStarted) {
        try {
          await stopMcp();
        } catch (_e) {
          /* ignore */
        }
      }
    })();
  }
}

process.on('exit', () => {
  // Best-effort; async close may not finish on hard exit.
  const s = getMcpSession();
  if (s) {
    try {
      for (const [, entry] of s.servers) {
        try {
          entry.rpc._proc && entry.rpc._proc.kill('SIGTERM');
        } catch (_e) {
          /* ignore */
        }
      }
    } catch (_e) {
      /* ignore */
    }
  }
});
