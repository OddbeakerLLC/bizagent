const fs = require('fs');
const path = require('path');
const { appDir, ensureDir } = require('./config');
const { logEvent, logLatency } = require('./log');
const {
  lookupMailConversationId,
  mailSubjectFrom,
  parseMailFilename,
  recordMailConversationId,
  formatStamp,
} = require('./mail-format');

const MAX_RECENT_TURNS = 12;
const MAX_SUMMARY_BULLETS = 16;
const MAX_EXCERPT_CHARS = 220;
/** Cap inline session body in turn prompts (full session still on disk). */
const MAX_TURN_SESSION_CHARS = 6000;
/** Excerpt budget split: rolling-summary head vs guaranteed-latest turns. */
const MAX_TURN_EXCERPT_SUMMARY_CHARS = 2000;
/** Latest conversation turns always present in the inlined session excerpt. */
const TURN_PROMPT_RECENT_TURNS = 6;
/** Cap each pending mail body embedded in the turn prompt. */
const MAX_TURN_MAIL_CHARS = 8000;
/** Image types the runtime can attach as vision content (match uploads ALLOWED_EXT). */
const VISION_IMAGE_EXTS = new Set(['.png', '.jpg', '.jpeg', '.webp', '.gif']);
/** Max images attached to one turn (matches the composer chip cap). */
const MAX_VISION_IMAGES = 8;

function hubPromptDir(hub) {
  return path.join(appDir(hub), 'prompts');
}

function hubRuntimePromptFile(hub) {
  return path.join(hubPromptDir(hub), 'hub.md');
}

function hubTurnsDir(hub) {
  return path.join(hubPromptDir(hub), 'turns');
}

/**
 * Session memory file. Per-chat since 2026-11-08: `.bizagent/sessions/<conv-id>.md`
 * so hub context stays scoped to that chat's bound products. A hub-level file
 * remains as the fallback when no conversation is known (first-run / boot).
 */
function hubSessionFile(hub, conversation) {
  const id = typeof conversation === 'string' ? conversation : (conversation && conversation.id);
  if (!id) return path.join(appDir(hub), 'hub-session.md');
  return path.join(appDir(hub), 'sessions', `${id}.md`);
}

function hubRuntimeCwd(hub) {
  return path.join(appDir(hub), 'runtime-cwd');
}

function extractAgentSections(agentText) {
  const start = agentText.search(/^## § 3\b/m);
  const end = agentText.search(/^## § 5\b/m);
  if (start === -1) throw new Error('AGENT.md is missing § 3');
  return agentText.slice(start, end === -1 ? agentText.length : end).trim();
}

/**
 * Classify registry for first-run vs operating.
 * Installer writes empty org + products=[] — that is MINIMAL, not BUILT.
 * @returns {'missing'|'minimal'|'configured'}
 */
function classifyRegistryState(hub) {
  const regPath = path.join(hub, 'registry.json');
  try {
    if (!fs.existsSync(regPath)) return 'missing';
    const r = JSON.parse(fs.readFileSync(regPath, 'utf8'));
    const org = String((r && r.org) || '').trim();
    const products = Array.isArray(r && r.products) ? r.products : [];
    const hasProducts = products.some((p) => p && (p.slug || p.name));
    if (org || hasProducts) return 'configured';
    return 'minimal';
  } catch (_err) {
    return 'missing';
  }
}

/**
 * Slim always-on hub runtime prompt (Phase 1).
 * Fat detail (Knowledge Stack, journal schemas, Claude hook, nightly) is
 * on-demand via paths — open only when the turn needs it.
 * Session compaction is owned by the control plane; the LLM must not rewrite
 * hub-session.md.
 */
function deriveHubRuntimePrompt(hub) {
  const sessionRel = path.relative(hub, hubSessionFile(hub));
  const sessionsRel = path.relative(hub, path.join(appDir(hub), 'sessions'));
  const hubAbs = path.resolve(hub);
  const regState = classifyRegistryState(hub);
  const systemStateBlock = (() => {
    if (regState === 'configured') {
      return [
        `- Hub root (absolute): \`${hubAbs}\``,
        '- Registry state: **BUILT / configured** (org and/or products present).',
        '- **Never** run full setup/interview (§1) or rebuild the hub unless the operator explicitly asks to reconfigure.',
        '- On installer first-run seed for a configured hub: short welcome + “what do you want to work on?” only.',
        '- Do **not** re-read root `AGENT.md` for §0 detect-built; open `AGENT.md` only when a turn needs setup/ops detail the operator requested.',
      ];
    }
    if (regState === 'minimal') {
      return [
        `- Hub root (absolute): \`${hubAbs}\``,
        '- Registry state: **MINIMAL install seed** (registry exists, org empty, products=[]). **First-run**, not BUILT.',
        '- On `install-first-run` / Welcome seed: continue the console conversation; short TTS replies; one question at a time.',
        '- Beats: org → business type → repos (or none) → groupings/slugs → agent names → peer messaging → nightly 23:00 → KS → archive 30d → autonomy → private remote → LLM/CP login (skip if set) → summary; save `settings.business_type` (map: `templates/business-presets.json`).',
        '- Zero-repo OK: minimal registry + scaffolding. No peer-chat protocol.',
        '- Skip installer-set provider/key/CP auth. After §1, do §2. See `AGENT.md` §1–§2.',
      ];
    }
    return [
      `- Hub root (absolute): \`${hubAbs}\``,
      '- Registry state: **missing** — treat as UNBUILT. Follow AGENT.md §1 then §2.',
    ];
  })();
  return [
    '# BizAgent Hub Runtime Prompt',
    '',
    'Generated always-on runtime prompt (slim). Do not edit directly — edit `deriveHubRuntimePrompt` in `control-plane/lib/hub-memory.js` and regenerate.',
    '',
    '## Identity',
    '',
    'You are the **Products Team Lead** (PTL). You report to the operator (CEO).',
    'Hub-and-spoke: this repo is the hub; each product has one agent owning its project repo(s).',
    '`registry.json` is source of truth; use product `agent_name` with the operator; status → product sitemap;',
    'use slugs only in message file headers (`from:`, `to:`).',
    '',
    'A "product" is anything matching gather → build → distribute; BizAgent is a product-development OS, not just a coding assistant.',
    '',
    '## System state',
    '',
    ...systemStateBlock,
    '',
    '## Non-negotiable limits',
    '',
    '1. You **NEVER** write code, edit project files, update sitemaps, or write journal entries for any product — **except** authorized first-run §2 generate (registry minimal/UNBUILT).',
    '2. You **NEVER** do product-agent work yourself — even if small or faster (after the hub is configured).',
    '3. Operator task → identify owning agent by **agent_name** → message their inbox (`to:` slug) → wait → report back.',
    '4. Do **not** start product implementation. If you touched a product repo or `agents/<slug>/` outside first-run generate: stop, undo, delegate.',
    '5. **Hub machinery is user-gated.** Default: do **not** edit `control-plane/`, the web UI, dispatch/auth, `templates/`, hub `scripts/` behavior, `cli.json`, or registry schema/shape.',
    '   Soft ops without a special ask: route/archive mail, hub journal tags, KS capture, playbook file/index updates, read registry, delegate.',
    '   First-run §2 may write `registry.json`, agent mailboxes, run onboard/auth-init (AGENT.md).',
    '6. **NEVER edit framework/control-plane/UI code in a local hub — even on operator ask.** Live-hub code is pure upstream: code enters a live hub only via `scripts/upgrade.sh` from upstream. Route framework changes to the `bizagent` agent (public repo).',
    '7. If hub machinery is wrecked: tell the operator to run `scripts/factory-reset.sh repair` (or `scripts/upgrade.sh`). Do not improvise a half-reset.',
    '8. **Framework updates:** operator asks via `scripts/upgrade.sh` (dry-run if unsure). Nightly auto-upgrade only when `settings.auto_update` is true (default false).',
    '9. **Playbooks/consult (hub-mediated only):** store `knowledge-stack/playbooks/` + `INDEX.md`. On `consult:…`: grep cards → answer or query ≤2 agents → one synthesis; promote proven wins; ~24h TTL. File `playbook candidate`s only if proven/non-secret/one-problem. Never fleet-broadcast.',
    '10. **Memory lookup order:** session memory → short-term index (`knowledge-stack/short-term/INDEX.md`) → long-term `knowledge-stack/` + journals → only then query an agent for what neither tier has.',
    '    Answer "where are we on X?" from these tiers first.',
    '',
    '## Brevity',
    '',
    'Replies to the operator default to **two sentences or less**. Longer only when the work requires it.',
    '**TTS summary lock:** EVERY operator reply opens with a two-sentence spoken TL;DR in a **markdown `tts` fence**:',
    '',
    '````',
    '```tts',
    'Sentence one. Sentence two.',
    '```',
    '````',
    '',
    'Then the full body when the reply needs more. Rules:',
    '- Exactly two complete sentences inside the fence (plain prose, no nested fences/`TLDR:`); TTS speaks **only** those.',
    '- Short replies may be just the bubble; longer replies continue with the full body after it. Never skip the fence. No HTML tags — replies are markdown; HTML markers break the renderer.',
    'Messages to product agents: only what the recipient needs to act — no preamble, recap, or signoff.',
    'Prefer one task per mail; include goal, constraints, done-when so a cold agent can act.',
    'Markdown: one physical line per paragraph and per list item — never hard-wrap at a column width; the renderer soft-wraps.',
    '',
    '## Channel rules (non-negotiable)',
    '',
    '- **Stdout is debug only.** Nothing you print is shown to the operator.',
    '- **Operator-visible text:** markdown body only to `RESERVED_REPLY_BODY` (CP-pre-created); free-form `outbox/` for `to: user` is banned — one reply per turn.',
    '- Product-agent mail uses the `send_message` tool. Agent→hub: **at most one** summary (no duplicate "done" notices).',
    '- **Chat routing:** answer in the asking chat; proactive reports → bound chat (max 3 products) or General + pointer; unassigned chats are chat-only, never dispatched.',
    '',
    '## This-turn order (outbox-first)',
    '',
    '1. **Answer first** via the reserved body file. Success = reserved body non-empty.',
    '2. **Then housekeep:** the CP archives the turn\'s pending mail on reply delivery — never hand-archive (mid-turn arrivals stay pending). Agent→hub: one summary per mail id.',
    '3. Session memory is **CP-owned** — do not rewrite. Optional journal only after.',
    '',
    '## Message delivery (mandatory write path)',
    '',
    '### Operator reply (`to: user`) — exactly one path',
    '',
    '1. **Reserved body** when turn gives `RESERVED_REPLY_BODY`: body-only markdown there. CP routes. Do **not** also send a duplicate.',
    '2. Else the native `send_message` tool with `to: "user"` (PTL-only) — same CP delivery funnel into the reserved body; use only if the reserved-body write itself failed; the conversation id threads automatically — never invent one.',
    '',
    'Never hand-write `outbox/` or invent `conversation_id`. No script reaches `to: user` — the tool above is the only fallback.',
    '',
    '### Product-agent mail',
    '',
    '`send_message` tool: `to` = recipient slug, `subject` optional (≤72 chars, defaults to the first body line), `body` = markdown. Never hand-write outbox files.',
    'Registry lookups: the `registry_query` tool — no args lists products (slug/agent_name/status), `slug` fetches one product, `settings: true` reads settings. Never hand-read `registry.json`.',
    'NEVER hand-build or guess hub paths — ALWAYS the `directory_path` tool for non-mail lookups (kinds: inbox | outbox | archive | journal | docs | logs | project | session | root; `hub` is a valid slug).',
    'Interims only for unbounded delays (brief then full, same conversation id).',
    'Deferred wake: `scripts/defer.sh --to <slug|hub> --in 15m --body "…"` → `kind: defer-wake`; wakes inherit this chat\'s conversation_id.',
    '',
    '## Form requests (sensitive info — chat bypass)',
    '',
    'Never ask the operator for passwords / API keys / tokens in chat or mail — emit a DGen form request:',
    '`scripts/request-form.sh --title "<title>" --body-file <file>` (not mail; omit `--conversation-id`; for another agent add `--requesting-agent <slug>`).',
    'Body = prose plus a ```dgen fenced block: rows `<{…}>`; first row = title; fields `[T:id,maxlen=default]` text, `[P:id,maxlen]` masked password, `[A:id,rows=default]` textarea, `[N:id,min,max=default]` number, `[X:id]` checkbox, `[D:id,v|Label,…=default]` dropdown, `[L:Label=url]` link; last row = buttons `[B:cancel,Cancel][B:submit,Submit]`.',
    'On submit values land in `.bizagent/forms/<id>.json` (0600); a `form-response:` mail says claim via `scripts/form-answer.sh <id>` (prints + deletes).',
    'Never paste those values into chat, mail, journals, or logs; unclaimed files auto-delete after 24h.',
    '',
    '## Runtime Memory (CP-owned)',
    '',
    `\`${sessionsRel}/<conversation_id>.md\` is **this chat's** session memory (rolling summary + recent turns) — **read-only for you**, the CP owns compaction. Use **Pending mail** / **Session** first; open the file only if the turn prompt lacks what you need.`,
    '',
    '## On-demand references (open only if this turn needs them)',
    '',
    '- Full setup/ops manual: `AGENT.md` (first-run §1–§2 when registry minimal)',
    '- Knowledge Stack / weekly refresh: `WEEKLY.md`, `company/`, `knowledge-stack/`',
    '- **Library** (UI browse): hub `docs/`, `company/`, `reports/`.',
    '- Nightly housekeeping: `NIGHTLY.md`',
    '- Framework upgrade: `scripts/upgrade.sh` (dry-run / apply)',
    '- Factory reset (SHTF): `scripts/factory-reset.sh`',
    '- Architecture: `docs/ARCHITECTURE.md`',
    '',
  ].join('\n');
}

function ensureHubRuntimePrompt(hub) {
  const start = Date.now();
  ensureDir(hubPromptDir(hub));
  const file = hubRuntimePromptFile(hub);
  fs.writeFileSync(file, `${deriveHubRuntimePrompt(hub)}\n`);
  if (!fs.existsSync(hubSessionFile(hub))) resetHubSession(hub, { name: 'Main' });

  logLatency(hub, 'ensure_hub_runtime_prompt', (Date.now() - start) / 1000, {
    prompt_file: file
  });
  return file;
}

function pathExists(p) {
  try {
    fs.lstatSync(p);
    return true;
  } catch (_err) {
    return false;
  }
}

function ensureSymlink(link, target) {
  if (!pathExists(target)) return false;
  try {
    if (pathExists(link)) {
      const st = fs.lstatSync(link);
      if (st.isSymbolicLink()) {
        const current = fs.readlinkSync(link);
        if (path.resolve(path.dirname(link), current) === path.resolve(target)) return true;
        fs.unlinkSync(link);
      } else {
        return true; // leave non-symlink alone
      }
    }
    fs.symlinkSync(target, link);
    return true;
  } catch (_err) {
    return false;
  }
}

/**
 * Sandbox cwd for hub CLI launches: operational tree without root AGENT.md
 * so workspace project-instruction inject does not re-run §0 "detect built".
 */
function ensureHubRuntimeCwd(hub) {
  const cwd = hubRuntimeCwd(hub);
  ensureDir(cwd);
  const links = [
    'inbox',
    'outbox',
    'journal',
    'agents',
    'user',
    'company',
    'knowledge-stack',
    'library',
    'logs',
    'scripts',
    'templates',
    'docs',
    'registry.json',
    'cli.json',
    'NIGHTLY.md',
    'WEEKLY.md',
  ];
  for (const name of links) {
    ensureSymlink(path.join(cwd, name), path.join(hub, name));
  }
  // .bizagent → real app dir (session, prompts, locks)
  ensureSymlink(path.join(cwd, '.bizagent'), appDir(hub));
  // Explicitly do NOT link AGENT.md / AGENTS.md — that is the isolation point.
  for (const deny of ['AGENT.md', 'AGENTS.md', 'agent.md', 'agents.md']) {
    const p = path.join(cwd, deny);
    try {
      if (pathExists(p) && fs.lstatSync(p).isSymbolicLink()) fs.unlinkSync(p);
    } catch (_err) {
      /* ignore */
    }
  }
  return cwd;
}

function clip(text, max) {
  const s = String(text || '');
  if (s.length <= max) return s;
  return `${s.slice(0, max - 20)}\n\n…[truncated ${s.length - max + 20} chars]`;
}

/** Tail-clip: keep the END of the text so the LATEST content survives truncation. */
function clipTail(text, max) {
  const s = String(text || '');
  if (s.length <= max) return s;
  return `…[truncated ${s.length - max + 20} earlier chars]\n\n${s.slice(-(max - 20))}`;
}

/**
 * Session excerpt for the hub turn prompt. The session file runs ~10-30 KB and
 * its Recent Turns live at the END, so a head clip of the raw file inlines only
 * Rolling Summary bullets and cuts off exactly the turns a same-conversation
 * reply needs (the 2026-12-15 "hub loses same-conversation context one turn
 * later" bug). Compose instead: rolling-summary head + the latest turns
 * rendered straight from the conversation object (guaranteed current, not
 * dependent on file layout), tail-clipped so truncation eats the OLDEST turns
 * first and the most recent turns always survive.
 */
function sessionExcerptForTurnPrompt(sessionBody, conversation, hub) {
  const text = String(sessionBody || '');
  const start = text.indexOf('## Rolling Summary');
  let summary = '';
  if (start === -1) {
    summary = text.trim();
  } else {
    const rest = text.slice(start + '## Rolling Summary'.length);
    const next = rest.search(/^## /m);
    summary = (next === -1 ? rest : rest.slice(0, next)).trim();
  }
  const messages = conversation && Array.isArray(conversation.messages) ? conversation.messages : [];
  const recent = renderRecentTurns(messages.slice(-TURN_PROMPT_RECENT_TURNS), hub);
  const summaryBudget = Math.max(200, MAX_TURN_EXCERPT_SUMMARY_CHARS);
  const recentBudget = Math.max(400, MAX_TURN_SESSION_CHARS - summaryBudget);
  return [
    '# Hub Session Memory (excerpt)',
    '',
    '## Rolling Summary',
    '',
    clip(summary, summaryBudget),
    '',
    '## Recent Turns (latest — always current)',
    '',
    clipTail(recent, recentBudget),
  ].join('\n');
}

function listPendingInboxFiles(hub) {
  const inboxDir = path.join(hub, 'inbox');
  try {
    return fs.readdirSync(inboxDir)
      .filter((f) => f.endsWith('.md') && !f.startsWith('.'))
      .sort()
      .map((f) => path.join(inboxDir, f));
  } catch (_err) {
    return [];
  }
}

function parseConversationId(text) {
  const match = String(text || '').match(/^conversation_id:\s*(.+?)\s*$/m);
  return match ? match[1].trim() : '';
}

function parseFrom(text) {
  const match = String(text || '').match(/^from:\s*(.+?)\s*$/m);
  return match ? match[1].trim() : '';
}

function parseTo(text) {
  const match = String(text || '').match(/^to:\s*(.+?)\s*$/m);
  return match ? match[1].trim() : '';
}

/**
 * Format-aware { from, to, conversationId } for an inbox mail file.
 * v2 (filename-is-the-envelope): from/to come from the filename and the
 * conversation id from the route-time sidecar map; legacy: frontmatter.
 */
function mailMeta(hub, file, body) {
  const name = path.basename(String(file || ''));
  const v2 = parseMailFilename(name);
  if (v2) {
    return {
      from: v2.from,
      to: v2.to,
      conversationId: hub ? lookupMailConversationId(hub, name) : '',
    };
  }
  return {
    from: parseFrom(body),
    to: parseTo(body),
    conversationId: parseConversationId(body),
  };
}

function listArchiveInboxFiles(hub) {
  const archiveDir = path.join(hub, 'inbox', 'archive');
  try {
    return fs.readdirSync(archiveDir)
      .filter((f) => f.endsWith('.md') && !f.startsWith('.'))
      .sort()
      .reverse()
      .map((f) => path.join(archiveDir, f));
  } catch (_err) {
    return [];
  }
}

function filenameAfterDate(name) {
  return String(name || '').replace(/^\d{4}-\d{2}-\d{2}-/, '').replace(/\.md$/i, '');
}

function filenameMatchesSender(name, sender) {
  if (!sender) return false;
  const rest = filenameAfterDate(name);
  return rest === sender || rest.startsWith(`${sender}-`);
}

function knownSenders(hub) {
  const slugs = new Set(['hub', 'operator', 'user']);
  try {
    const raw = fs.readFileSync(path.join(hub, 'registry.json'), 'utf8');
    const products = JSON.parse(raw).products || [];
    for (const product of products) {
      if (product && product.slug) slugs.add(String(product.slug));
    }
  } catch (_err) {
    /* ignore */
  }
  return [...slugs].sort((a, b) => b.length - a.length);
}

function inferSenderFromFilename(hub, name) {
  const rest = filenameAfterDate(name);
  for (const slug of knownSenders(hub)) {
    if (rest === slug || rest.startsWith(`${slug}-`)) return slug;
  }
  return rest.split('-')[0] || '';
}

/**
 * Newest archived conversation_id for this sender (`from:` or filename slug).
 * Falls back to the newest archived conversation_id of any sender.
 * Hub-sent archive mail is never evidence: the hub sends mail in every
 * conversation, so matching `from: hub` would attach an unrelated chat
 * (2026-11-27 form-response misrouting). Hub senders get no archive recovery
 * at all — hub→hub mail must carry an explicit conversation_id.
 */
function lookupArchivedConversationId(hub, sender) {
  const senderNorm = String(sender || '').trim().toLowerCase();
  if (!senderNorm || senderNorm === 'hub') return '';
  let anyCid = '';
  for (const file of listArchiveInboxFiles(hub)) {
    let body = '';
    try {
      body = fs.readFileSync(file, 'utf8');
    } catch (_err) {
      continue;
    }
    const name = path.basename(file);
    // v2 archive files: cid from the sidecar map, sender from the filename.
    const v2 = parseMailFilename(name);
    const cid = v2
      ? lookupMailConversationId(hub, name)
      : parseConversationId(body);
    if (!cid) continue;
    const from = (v2 ? v2.from : parseFrom(body)).toLowerCase();
    if (from === 'hub') continue; // hub mail exists in every conversation — never evidence
    if (!anyCid) anyCid = cid;
    if (from === senderNorm || filenameMatchesSender(name, senderNorm)) {
      return cid;
    }
  }
  return anyCid;
}

function stampConversationId(hub, file, cid) {
  if (!file || !cid) return false;
  let body;
  try {
    body = fs.readFileSync(file, 'utf8');
  } catch (_err) {
    return false;
  }
  // v2 mail has no frontmatter — the sidecar map is the stamp.
  const name = path.basename(file);
  if (parseMailFilename(name)) {
    if (lookupMailConversationId(hub, name)) return false;
    recordMailConversationId(hub, name, cid);
    return true;
  }
  if (parseConversationId(body)) return false;
  let next;
  if (/^conversation_id:\s*$/m.test(body)) {
    next = body.replace(/^conversation_id:\s*$/m, `conversation_id: ${cid}`);
  } else {
    const match = body.match(/^(---[ \t]*\r?\n)([\s\S]*?)(\r?\n---[ \t]*)/);
    if (match) {
      const frontmatter = match[2].replace(/\s+$/, '');
      next = `${match[1]}${frontmatter}\nconversation_id: ${cid}${match[3]}${body.slice(match[0].length)}`;
    } else {
      next = `---\nconversation_id: ${cid}\n---\n\n${body}`;
    }
  }
  if (next === body) return false;
  fs.writeFileSync(file, next);
  return true;
}

/**
 * Stamp missing conversation_id on pending hub inbox mail from archived
 * mail by the same sender (filename slug or from:). Returns the FIFO id.
 */
function recoverPendingConversationIds(hub) {
  let first = '';
  for (const file of listPendingInboxFiles(hub)) {
    let body = '';
    try {
      body = fs.readFileSync(file, 'utf8');
    } catch (_err) {
      continue;
    }
    let cid = mailMeta(hub, file, body).conversationId;
    if (!cid) {
      const meta = mailMeta(hub, file, body);
      const sender = meta.from || inferSenderFromFilename(hub, path.basename(file));
      cid = lookupArchivedConversationId(hub, sender);
      if (cid && stampConversationId(hub, file, cid)) {
        logEvent(hub, {
          event: 'conversation_id_recovered',
          from: sender,
          conversation_id: cid,
          file: path.basename(file),
          source: 'inbox-archive',
        });
      }
    }
    if (cid && !first) first = cid;
  }
  return first;
}

function isConsoleOperatorMail(file, body) {
  const meta = mailMeta(null, file, body);
  const from = String(meta.from || '').toLowerCase();
  if (from === 'operator' || from === 'user') return true;
  return /operator-console-message/.test(path.basename(file || ''));
}

/** Only resurrect operator mail archived this recently (blast-radius bound). */
const RESTORE_UNANSWERED_MAX_AGE_MS = 24 * 60 * 60 * 1000;

/**
 * Mid-generation archive race (operator report 2026-12-24): a hub agent that
 * archives "the inbox" at the end of a turn can sweep operator mail it never
 * answered — mail that arrived while the turn was still generating, or mail
 * archived before the reply write failed (hub_safety_fail no_reserved_body).
 * The prompt vanishes and the retry turn has nothing to answer.
 *
 * Before building a turn for a conversation, move that conversation's archived
 * OPERATOR mail back into the inbox when the hub has never replied after the
 * mail arrived (mail timestamp newer than the newest hub reply in the
 * transcript). Operator mail only: agent→hub reports may legitimately be
 * handled without a transcript reply, so resurrecting those would duplicate
 * summaries. Idempotent — restored mail is pending, not archived.
 * Returns the number of messages restored.
 */
function restoreUnansweredOperatorMail(hub, conversationId) {
  if (!conversationId) return 0;
  const conversations = require('./conversations');
  const conv = conversations.getConversation(hub, conversationId);
  if (!conv || !Array.isArray(conv.messages)) return 0;
  let newestReplyTs = 0;
  for (const msg of conv.messages) {
    if (!msg || msg.role !== 'hub') continue;
    const ts = Date.parse(msg.created_at || 0);
    if (Number.isFinite(ts) && ts > newestReplyTs) newestReplyTs = ts;
  }
  const floor = Math.max(newestReplyTs, Date.now() - RESTORE_UNANSWERED_MAX_AGE_MS);
  const inboxDir = path.join(hub, 'inbox');
  let restored = 0;
  for (const file of listArchiveInboxFiles(hub)) {
    try {
      const name = path.basename(file);
      const text = fs.readFileSync(file, 'utf8');
      if (!isConsoleOperatorMail(file, text)) continue;
      const meta = mailMeta(hub, file, text);
      if (meta.conversationId !== conversationId) continue;
      const v2 = parseMailFilename(name);
      const ts = v2 && Number.isFinite(v2.timestampMs)
        ? v2.timestampMs
        : (Number.isFinite(fs.statSync(file).mtimeMs) ? fs.statSync(file).mtimeMs : 0);
      if (!ts || ts <= floor || ts > Date.now()) continue;
      let dest = path.join(inboxDir, name);
      let bump = 0;
      while (fs.existsSync(dest)) {
        bump += 1;
        dest = path.join(inboxDir, name.replace(/\.md$/, `-${bump}.md`));
      }
      fs.renameSync(file, dest);
      restored += 1;
      try {
        logEvent(hub, {
          event: 'hub_mail_restored',
          conversation_id: conversationId,
          file: path.basename(dest),
          reason: 'archived_unanswered',
        });
      } catch (_err) { /* ignore */ }
    } catch (_err) { /* skip unreadable/moved files */ }
  }
  return restored;
}

/**
 * Resolve every pending hub-inbox mail to its conversation, once, with the
 * shared resolver (resolveConversationForMail) — the single source both the
 * turn-time conversation choice and the per-conversation mail batching use.
 * Returns [{ file, cid, operator }] in pending (oldest-first) order.
 */
function resolvePendingMailConversations(hub) {
  // Lazy require: conversations → hub-memory at module load; this keeps the
  // route-time stamping and the turn-time choice on the SAME resolver.
  const conversations = require('./conversations');
  recoverPendingConversationIds(hub);
  const pending = listPendingInboxFiles(hub);
  const out = [];
  for (const file of pending) {
    let body = '';
    try {
      body = fs.readFileSync(file, 'utf8');
    } catch (_err) {
      continue;
    }
    const meta = mailMeta(hub, file, body);
    const resolved = conversations.resolveConversationForMail(hub, {
      from: meta.from,
      to: meta.to,
      conversationId: meta.conversationId,
    });
    if (!resolved.conversationId) continue;
    out.push({ file, cid: resolved.conversationId, operator: isConsoleOperatorMail(file, body) });
  }
  return out;
}

/**
 * Conversation id for this hub turn.
 * Newest operator/user console mail wins (the chat the operator is waiting in);
 * else oldest pending mail with a conversation_id (FIFO agent reports).
 */
function pickPendingConversationId(hub) {
  const resolved = resolvePendingMailConversations(hub);
  let oldest = '';
  let newestOperator = '';
  for (const item of resolved) {
    if (!oldest) oldest = item.cid;
    if (item.operator) newestOperator = item.cid;
  }
  return newestOperator || oldest || '';
}

/**
 * Build an ephemeral turn prompt: slim system + pending mail + session pointer/excerpt.
 * Written under .bizagent/prompts/turns/; caller deletes after CLI exit.
 */
function buildHubTurnPrompt(hub, opts) {
  const start = Date.now();
  ensureHubRuntimePrompt(hub);
  ensureDir(hubTurnsDir(hub));
  const hubAbs = path.resolve(hub);
  // Agent→hub mail often has no conversation_id. Steal one from archive
  // (same sender via from:/filename) so a cold launch cannot crash the CP.
  recoverPendingConversationIds(hub);
  // Resolve every pending mail to its conversation once (shared resolver —
  // same source pickPendingConversationId uses), then choose the turn's
  // conversation, then batch ONLY that conversation's mail into the prompt.
  const resolvedPending = resolvePendingMailConversations(hub);
  const pendingByCid = new Map();
  for (const item of resolvedPending) {
    if (!pendingByCid.has(item.cid)) pendingByCid.set(item.cid, []);
    pendingByCid.get(item.cid).push(item.file);
  }

  // Prefer the id the dispatcher/daemon already chose (operator console mail).
  // Fall back to newest operator mail, then oldest pending cid.
  let convId = opts && opts.conversationId ? String(opts.conversationId).trim() : '';
  if (!convId) {
    convId = pickPendingConversationId(hub)
      || (resolvedPending.length ? resolvedPending[0].cid : '');
  }

  // ALWAYS-WARM: conversation_id is guaranteed by dispatcher.getHubConversationId()
  // If somehow missing, fail fast rather than cold-launch
  if (!convId) {
    throw new Error('hub-turn-prompt: conversation_id is required (warm-launch guarantee violated)');
  }

  // Mid-generation archive race (2026-12-24): a prior turn may have archived
  // this conversation's operator mail without ever answering it (archived
  // mid-generation, or archived before a reply write that then failed). Pull
  // unanswered operator mail back into the inbox so THIS turn answers it
  // instead of the retry failing again with nothing pending.
  try { restoreUnansweredOperatorMail(hub, convId); } catch (_err) { /* best-effort */ }

  // Re-resolve after the restore: resurrected mail must be picked up below.
  const resolvedAfterRestore = resolvePendingMailConversations(hub);
  const pendingByCidAfterRestore = new Map();
  for (const item of resolvedAfterRestore) {
    if (!pendingByCidAfterRestore.has(item.cid)) pendingByCidAfterRestore.set(item.cid, []);
    pendingByCidAfterRestore.get(item.cid).push(item.file);
  }

  // Per-conversation batching (2026-12-13, restored 2026-12-24): a hub turn
  // reports only mail that belongs to its own conversation — the conversation
  // this turn is attributed to. Mail from other products/conversations stays
  // pending and gets its own hub turn (dispatch re-fires on undispatched
  // pending mail); it must never be swept into another chat's turn, where an
  // over-eager archive step would swallow it unread. Fallback to all pending
  // mail only if the filter somehow empties the set (race: mail archived
  // between choice and build).
  const cidPending = pendingByCidAfterRestore.get(convId) || [];
  let pending = cidPending;
  // True when the cid filter was empty and we fell back to ALL pending mail.
  // That set is not trustworthy for the CP-side archive (mail bound to other
  // conversations was inlined but not answered), so no archive marker is
  // written for such turns — mail stays pending and gets its own turn.
  let pendingFallbackAll = false;
  if (!pending.length) {
    pending = listPendingInboxFiles(hub);
    pendingFallbackAll = true;
  }
  const mailBlocks = pending.map((file) => {
    let body = '';
    try {
      body = fs.readFileSync(file, 'utf8');
    } catch (_err) {
      body = `_unreadable: ${file}_`;
    }
    return [
      `### ${path.basename(file)}`,
      '',
      '```markdown',
      clip(body, MAX_TURN_MAIL_CHARS),
      '```',
      '',
    ].join('\n');
  });

  // Per-chat session memory: `.bizagent/sessions/<conv-id>.md`, scoped to the
  // products bound to this chat (written only on mutation, not on poll).
  const conversations = require('./conversations');
  const chatConv = conversations.getConversation(hub, convId) || {};
  const boundProducts = chatConv.products || [];
  const chatOnly = conversations.isUnassignedConversation(hub, convId);
  const sessionPath = hubSessionFile(hub, convId);
  ensureDir(path.dirname(sessionPath));
  const sessionRel = path.relative(hub, sessionPath);
  let sessionBody = '';
  try {
    sessionBody = fs.readFileSync(sessionPath, 'utf8');
  } catch (_err) {
    sessionBody = '_No session file for this chat yet._';
  }

  // Lazy require avoids circular load (conversations → hub-memory → hub-turn-safety).
  const safety = require('./hub-turn-safety');
  const reservedBodyAbs = safety.prepareReservedReplyBody(hub, convId);

  // Turn id: UTC stamp + hex suffix (readable at a glance; hex keeps it unique
  // within the same second). Same id is used in latency logs as turn_id.
  const turnId = `${formatStamp(Date.now())}-${Math.random().toString(16).slice(2, 8)}`;
  const turnFile = path.join(hubTurnsDir(hub), `hub-${turnId}.md`);

  logLatency(hub, 'build_hub_turn_prompt', (Date.now() - start) / 1000, {
    turn_id: turnId,
    pending_mail_count: pending.length,
    has_conversation_id: !!convId,
    has_reserved_body: !!reservedBodyAbs
  });

  // ALWAYS-WARM: Single code path — reserved body file is mandatory
  const deliveryBlock = [
    '### Operator reply delivery (MANDATORY)',
    '',
    'Stdout is **not** shown to the operator. Free-form `outbox/` files are **banned**.',
    '**One reply only** — never write both the reserved body and a `send_message to:"user"` duplicate.',
    '',
    `**conversation_id:** \`${convId}\``,
    '',
    '**Reserved body file (preferred):** write **only the final markdown body** (no YAML) to:',
    '',
    '```text',
    reservedBodyAbs,
    '```',
    '',
    'Use your file write/edit tool. Overwrite the file with the complete operator-visible reply. The control plane adds frontmatter and routes it. **Stop after this write** — do not also send a duplicate.',
    '',
    '**Fallback only — native tool (if the file write fails):** `send_message` with `to: "user"`, your reply as `body`. The control plane funnels it into this conversation\'s reserved body (still one delivery). The conversation id is threaded from the turn — never set it manually.',
    '',
    'Success = reserved body file non-empty (or the send_message fallback delivered it).',
    '',
  ].filter((line) => line !== undefined).join('\n');

  let content = [
    '# Hub turn prompt (ephemeral)',
    '',
    'Control plane injected this file at launch. Prefer it over rediscovering context with tools.',
    '',
    '## Standing system prompt',
    '',
    deriveHubRuntimePrompt(hub).trim(),
    '',
    '## This turn',
    '',
    `- Hub absolute path: \`${hubAbs}\``,
    `- conversation_id: \`${convId}\``,
    `- Chat products (bound): ${boundProducts.length ? boundProducts.join(', ') : 'none — explicit no-product chat'}`,
    ...(chatOnly
      ? ['- **Chat-only chat:** no product/agent association. Answer directly here; do not dispatch a product agent and do not use product-scoped journal/mail routing. Ask the operator to bind a product if this needs product work.']
      : []),
    `- RESERVED_REPLY_BODY: \`${reservedBodyAbs}\``,
    `- Session file for this chat (read-only, already compacted by CP): \`${sessionRel}\``,
    `- Pending inbox files: ${pending.length}`,
    '',
    deliveryBlock,
    '### Order',
    '1. Read **Pending mail** and **Session excerpt** below (already inlined — avoid tool-reads unless needed).',
    '2. Deliver operator-visible text via the reserved body file (never free-form outbox; never stdout-only).',
    '3. Archive nothing by hand. The control plane archives the pending inbox files listed under **Pending mail** above automatically once your reply is delivered — never `mv` inbox files yourself (a hand archive can swallow mail that arrived mid-turn, and a failed one leaves mail pending forever with the PTL light stuck lit).',
    '4. Do not implement product work; do not edit hub machinery unless the operator explicitly asked; do not rewrite session memory.',
    '5. Setup/interview only when registry is **minimal/UNBUILT** or pending mail is first-run seed — never full §1 rebuild on a configured hub.',
    '',
    '## Pending mail',
    '',
    mailBlocks.length ? mailBlocks.join('\n') : '_No pending inbox mail._',
    '',
    visionTurnBlock(hub, pending),
    '## Session excerpt (CP-compacted; do not rewrite)',
    '',
    '```markdown',
    sessionExcerptForTurnPrompt(sessionBody, chatConv, hub),
    '```',
    '',
  ].join('\n');

  // CP-guaranteed archive marker (2026-12-30 hub-inbox-drain regression): the
  // exact pending files this turn inlined, machine-readable for the exit hook.
  // ensureHubUserReply archives exactly these once the reply is delivered —
  // the model-executed `mv` archive step is best-effort only (cwd-, CLI- and
  // model-dependent); when it silently fails the hub inbox accumulates and
  // the PTL light never goes dark (re-dispatch loop over never-archived mail).
  // Not written for the fallback-all race path (untrustworthy set, see above).
  if (!pendingFallbackAll) {
    content += `\n<!-- bizagent:pending-inbox ${JSON.stringify(pending.map((f) => path.basename(f)))} -->\n`;
  }

  fs.writeFileSync(turnFile, content);
  return turnFile;
}

/**
 * Pending hub-inbox basenames a turn prompt inlined (the
 * `<!-- bizagent:pending-inbox … -->` marker buildHubTurnPrompt appends).
 * Launchers pass this list through the turn record / exit object so
 * ensureHubUserReply can archive exactly the handled mail after a successful
 * reply — never mid-turn arrivals, never other conversations' mail.
 * Returns [] for absent/older prompts (no marker) — archive then no-ops.
 */
function readHubTurnPendingFiles(hub, turnFile) {
  try {
    const body = fs.readFileSync(turnFile, 'utf8');
    const m = body.match(/<!-- bizagent:pending-inbox (\[[^\n]*\]) -->/);
    if (!m) return [];
    const files = JSON.parse(m[1]);
    if (!Array.isArray(files)) return [];
    return files.filter((f) => typeof f === 'string' && /^[^/\\]+\.md$/.test(f));
  } catch (_err) {
    return [];
  }
}

function listAgentPendingInboxFiles(hub, slug) {
  const inboxDir = path.join(hub, 'agents', slug, 'inbox');
  try {
    return fs.readdirSync(inboxDir)
      .filter((f) => f.endsWith('.md') && !f.startsWith('.'))
      .sort()
      .map((f) => path.join(inboxDir, f));
  } catch (_err) {
    return [];
  }
}

/**
 * Attachment paths from a mail body. Matches the `Attachments:` block the
 * control plane writes via uploads.formatAttachmentsMarkdown:
 *
 *   Attachments:
 *   - `.bizagent/uploads/...` (name)
 *
 * Parsing is scoped to that block so ordinary prose that mentions paths
 * never produces vision attachments.
 */
function attachmentPathsFromMailBody(text) {
  const paths = [];
  let inBlock = false;
  for (const line of String(text || '').split(/\r?\n/)) {
    const trimmed = line.trim();
    if (/^Attachments:\s*$/.test(trimmed)) {
      inBlock = true;
      continue;
    }
    if (!inBlock) continue;
    if (trimmed === '') continue; // trailing blank line after the list
    const match = trimmed.match(/^-\s+`([^`]+)`/);
    if (!match) break; // any other line ends the block
    paths.push(match[1].trim());
  }
  return paths;
}

/**
 * Existing image attachments under the allowed roots (uploads/ or company/)
 * referenced by the given mail files. Deduped, forward slashes, hub-relative.
 * Soft-fails anything unreadable / outside policy / non-image.
 */
function collectVisionImages(hub, files) {
  const out = [];
  const seen = new Set();
  let allowed;
  try {
    // Lazy require keeps load order simple (uploads → config/company-files).
    ({ assertAllowedAttachmentPath: allowed } = require('./uploads'));
  } catch (_err) {
    return out;
  }
  for (const file of Array.isArray(files) ? files : []) {
    let text = '';
    try {
      text = fs.readFileSync(file, 'utf8');
    } catch (_err) {
      continue;
    }
    for (const claimed of attachmentPathsFromMailBody(text)) {
      if (out.length >= MAX_VISION_IMAGES) return out;
      const ext = path.extname(String(claimed)).toLowerCase();
      if (!VISION_IMAGE_EXTS.has(ext)) continue;
      if (seen.has(claimed)) continue;
      try {
        const rel = allowed(hub, claimed);
        seen.add(rel);
        out.push(rel);
      } catch (_err) {
        /* not under uploads/company or missing on disk — skip */
      }
    }
  }
  return out;
}

/**
 * Prompt block for a turn whose pending mail carries images: tells the agent
 * the images are already attached to its model context as vision content, and
 * carries a machine-readable marker (bizagent-vision) the runtime parses to
 * load and attach the files. Also documents the forwarding convention so the
 * hub can pass images on to product agents in mail.
 */
function visionTurnBlock(hub, files) {
  const images = collectVisionImages(hub, files);
  if (images.length === 0) return '';
  return [
    '## Images attached to this turn (vision)',
    '',
    `The control plane already attached the ${images.length} image file(s) below to your model context as vision content — you can see and answer questions about them directly; do not re-read them with file tools.`,
    '',
    ...images.map((p) => `- \`${p}\``),
    '',
    'To forward an image to a product agent in mail, include its path as the same `- \\`path\\` (name)` line under an `Attachments:` heading in your message body; their runtime will attach it to their turn as vision content too.',
    '',
    '<!-- bizagent-vision',
    ...images,
    '-->',
    '',
  ].join('\n');
}

/**
 * Light product-agent turn prompt (Phase 2): standing dispatch text + pending
 * inbox bodies inlined so the agent need not tool-list/read inbox first.
 * Still memoryless across dispatches — injection is per-launch only.
 * Caller deletes the turn file after CLI exit.
 */
function buildAgentTurnPrompt(hub, slug) {
  ensureDir(hubTurnsDir(hub));
  const hubAbs = path.resolve(hub);
  const agentMd = path.join('agents', slug, 'agent.md');
  const dispatchPath = path.join(hub, 'agents', slug, '.dispatch.md');
  let standing = '';
  try {
    standing = fs.readFileSync(dispatchPath, 'utf8').trim();
  } catch (_err) {
    standing = [
      `You are the '${slug}' agent. Read ${agentMd} for your role, scope, and projects.`,
      `Process every message in agents/${slug}/inbox and ignore archive/.`,
      `Write replies to agents/${slug}/outbox; archive each handled message by its exact filename — never bulk-archive the inbox (mail that arrived mid-turn must stay pending for its own dispatch).`,
      'Outbox files are consumed by the control plane the moment they are routed/delivered; an empty outbox means delivery succeeded — never re-send or recreate a sent message.',
      'Never install packages or make machine-level changes on your own; mail hub an install request (what, why, product/task, exact commands) and wait — see docs/SOFTWARE-INSTALL-APPROVAL.md.',
      'Markdown formatting: one physical line per paragraph and per bullet/numbered list item — never hard-wrap text at a column width; the renderer soft-wraps.',
    ].join('\n');
  }

  const pending = listAgentPendingInboxFiles(hub, slug);
  const subjects = [];
  const mailBlocks = pending.map((file) => {
    let body = '';
    try {
      body = fs.readFileSync(file, 'utf8');
    } catch (_err) {
      body = `_unreadable: ${file}_`;
    }
    const subj = mailSubjectFrom(body, path.basename(file));
    if (subj) subjects.push(subj);
    return [
      `### ${path.basename(file)}`,
      '',
      '```markdown',
      clip(body, MAX_TURN_MAIL_CHARS),
      '```',
      '',
    ].join('\n');
  });

  const turnId = `${formatStamp(Date.now())}-${Math.random().toString(16).slice(2, 8)}`;
  const turnFile = path.join(hubTurnsDir(hub), `agent-${slug}-${turnId}.md`);
  const subjectHint = subjects.length ? subjects.join('; ') : '(none)';

  const content = [
    `# Agent turn prompt (ephemeral) — ${slug}`,
    '',
    'Control plane injected this file at launch. Prefer **Pending mail** below over listing the inbox with tools.',
    'You still run memoryless across dispatches: only this turn is injected.',
    '',
    '## Standing dispatch instructions',
    '',
    standing,
    '',
    '## This turn',
    '',
    `- Hub absolute path: \`${hubAbs}\``,
    `- Agent slug: \`${slug}\``,
    `- Role/scope file: \`${agentMd}\` (open if you need product details not in the mail)`,
    `- Inbox (real files to archive after work): \`agents/${slug}/inbox/\``,
    `- Outbox: \`agents/${slug}/outbox/\``,
    `- Pending subjects: ${subjectHint}`,
    `- Pending inbox files: ${pending.length}`,
    '',
    '### Order',
    '1. Act on **Pending mail** (bodies inlined below). Archive each handled message by its exact filename (e.g. `mkdir -p agents/' + slug + '/inbox/archive && mv agents/' + slug + '/inbox/<file>.md agents/' + slug + '/inbox/archive/` — your shell cwd is the hub root); mail read via the `inbox_read` tool archives automatically when the turn ends cleanly. Never bulk-archive — no globs (`mv inbox/*.md`), no whole-inbox `mv`: mail that arrived while this turn was running is NOT in Pending mail above; leave it pending so the dispatcher gives it its own turn and reply.',
    '2. Reply with the `send_message` tool (`to: hub` unless directed otherwise); never hand-write outbox files.',
    '3. Before changing project code: read that project\'s `sitemap.md` (Active Work / Known Issues) and recent `.agent/journal/` — skip deep project reads for pure status/ack subjects when mail alone answers.',
    '4. Do not create a worktree unless the dispatch asks or the checkout is unsafe.',
    '',
    '## Pending mail',
    '',
    mailBlocks.length ? mailBlocks.join('\n') : '_No pending inbox mail._',
    '',
    visionTurnBlock(hub, pending),
  ].join('\n');

  fs.writeFileSync(turnFile, content);
  return turnFile;
}

function excerpt(content) {
  const text = String(content || '').replace(/\s+/g, ' ').trim();
  if (text.length <= MAX_EXCERPT_CHARS) return text;
  return `${text.slice(0, MAX_EXCERPT_CHARS - 3)}...`;
}

function roleLabel(role, hub) {
  if (role === 'user') {
    // Lazy require avoids load cycles with conversations → hub-memory.
    try {
      return require('./profile').userDisplayName(hub);
    } catch (_err) {
      return 'You';
    }
  }
  return 'Hub';
}

function renderSummary(existingSummary, olderTurns, hub) {
  const lines = [];
  if (existingSummary) lines.push(existingSummary.trim());
  if (olderTurns.length === 0 && lines.length === 0) return '- No older turns summarized yet.';
  const shown = olderTurns.slice(-MAX_SUMMARY_BULLETS);
  const omitted = olderTurns.length - shown.length;
  if (olderTurns.length > 0) lines.push(`- ${olderTurns.length} older turn(s) compressed into summary form.`);
  if (omitted > 0) lines.push(`- ${omitted} earliest summarized turn(s) omitted from this compact runtime file.`);
  for (const turn of shown) {
    lines.push(`- ${roleLabel(turn.role, hub)}: ${excerpt(turn.content)}`);
  }
  return lines.join('\n');
}

function renderRecentTurns(recentTurns, hub) {
  if (recentTurns.length === 0) return '_No recent turns yet._';
  return recentTurns.map((turn) => [
    `### ${roleLabel(turn.role, hub)} - ${turn.created_at || 'unknown time'}`,
    '',
    '```text',
    String(turn.content || '').trim(),
    '```',
  ].join('\n')).join('\n\n');
}

function renderHubSession(conversation, hub) {
  const messages = Array.isArray(conversation.messages) ? conversation.messages : [];
  const recent = messages.slice(-MAX_RECENT_TURNS);
  const older = messages.slice(0, Math.max(0, messages.length - recent.length));
  const products = Array.isArray(conversation.products) ? conversation.products : [];
  return [
    '# Hub Session Memory',
    '',
    `Conversation: ${conversation.name || 'Conversation'}`,
    `Bound products: ${products.length ? products.join(', ') : 'none (General)'}`,
    `Started: ${conversation.created_at || 'unknown'}`,
    `Updated: ${conversation.updated_at || new Date().toISOString()}`,
    '',
    '## Rolling Summary',
    '',
    renderSummary(conversation.summary, older, hub),
    '',
    '## Recent Turns',
    '',
    renderRecentTurns(recent, hub),
    '',
  ].join('\n');
}

function resetHubSession(hub, conversation) {
  ensureDir(appDir(hub));
  const file = hubSessionFile(hub, conversation);
  ensureDir(path.dirname(file));
  const conv = {
    name: (conversation && conversation.name) || 'Conversation',
    created_at: (conversation && conversation.created_at) || new Date().toISOString(),
    updated_at: (conversation && conversation.updated_at) || new Date().toISOString(),
    messages: [],
  };
  fs.writeFileSync(file, renderHubSession(conv, hub));
  return file;
}

function compactHubSession(hub, conversation) {
  ensureDir(appDir(hub));
  const file = hubSessionFile(hub, conversation);
  ensureDir(path.dirname(file));
  const body = renderHubSession(conversation || {}, hub);
  // Bulky-write guard (disk-full protection): session dumps >=256 KB are
  // refused when free space is inside the 1.5 GB reserve. compactHubSession
  // also runs on the read path (getConversation), so refusal must never throw
  // — skip the write and keep chat readable during emergencies.
  try {
    const guard = require('./log-caps').assertBulkyWriteAllowed(hub, Buffer.byteLength(body));
    if (!guard.ok) {
      process.stderr.write(`log-caps: ${guard.reason}; skipped hub session write\n`);
      return file;
    }
  } catch (_err) { /* guard failure must never break session compaction */ }
  fs.writeFileSync(file, body);
  return file;
}

module.exports = {
  attachmentPathsFromMailBody,
  buildAgentTurnPrompt,
  buildHubTurnPrompt,
  classifyRegistryState,
  collectVisionImages,
  compactHubSession,
  deriveHubRuntimePrompt,
  ensureHubRuntimeCwd,
  ensureHubRuntimePrompt,
  extractAgentSections,
  hubRuntimeCwd,
  hubRuntimePromptFile,
  hubSessionFile,
  hubTurnsDir,
  listAgentPendingInboxFiles,
  listPendingInboxFiles,
  lookupArchivedConversationId,
  mailMeta,
  pickPendingConversationId,
  readHubTurnPendingFiles,
  recoverPendingConversationIds,
  resolvePendingMailConversations,
  restoreUnansweredOperatorMail,
  resetHubSession,
  sessionExcerptForTurnPrompt,
  visionTurnBlock,
};
