# Framework rework: feature-by-feature plan (current vs. new)

- **Date:** 2026-12-08
- **Author:** bizagent (Agent BA), per hub dispatch
- **Status:** APPROVED — operator decisions locked 2026-12-08 (hub mail); rollout step 1 implemented behind `registry.settings.mail_v2` (see §10). Step 2 (`directory_path` tool) and the §4d vision-attachment replacement implemented 2026-12-08. Step 2.5 (messaging tool contract, §2.5) implemented 2026-12-12 behind `registry.settings.mail_tools`. Steps 3–5 pending.
- **Source spec:** operator-approved four-point rework (verbatim intent relayed by hub mail 2026-12-08).
- **Guiding principle (operator):** to an agent, BizAgent should feel like a handful of tool calls — framework navigation trivial and automated. Scripts only where unavoidable (sending); everything else a tool call.

## Prior art already in the repo

`sandbox/protocol-v2/` (spike, 2026-12-07, public `7322b64`) already prototypes most of this machine layer sandbox-side: `v2` mail verbs with **filename-is-the-envelope** (`<epoch-ms>--<from>--<to>--<topic>.md`), body = subject line + blank line + plain content, **no YAML**, `send` writing directly into the recipient's inbox, and `read` auto-archiving. This plan is essentially the productionization of that mail layer against the live control plane — the sandbox stays sandbox; nothing in it is imported wholesale.

## Summary table

| # | Feature | Today in one line | New in one line |
|---|---------|-------------------|-----------------|
| 1 | Message format | `YYYY-MM-DD-from-subjectslug.md` + YAML frontmatter (from/to/date/subject/kind/room/conversation_id) | `<timestamp>-<from>-<to>.md`; body = subject line + body only; no frontmatter |
| 2 | Path discovery | `scripts/bx.sh path …` via shell + literal paths baked into prompts | `directory_path` tool call returns exactly one full path |
| 3 | Sending | `write-message.sh` writes sender's own outbox; CP router delivers | One send script: sender, recipient, subject+body → writes the file; nothing else |
| 4 | Inbox reading | CP inlines full pending-mail bodies into the ephemeral turn prompt | System prompt names the inbox path; agent reads it directly; read mail = instructions |

---

## 1. Simpler message format (filename is the envelope)

### (a) How it works today

- **Filename:** `YYYY-MM-DD-{from}-{subject-slug}.md`, built in `writeOutboxMessage()` (`control-plane/lib/mail.js`) from the host-local date (`lib/local-time.js`) and `subjectSlug()` (lowercased, non-alphanumerics → `-`, 48-char cap). Collisions get a `-<hex6>` suffix via `writeContentUnique()`.
- **Body:** YAML frontmatter between `---` fences — `from`, `to`, `date`, `subject`, plus optional `kind` (`defer-wake`, `form-request`), `room`, `requesting_agent`, `conversation_id` — then the free-form body after the second fence.
- **Frontmatter is load-bearing across the CP:** `mail.js routeOutboxes()` routes on `to:` and quarantines missing/multi/invalid recipients; `conversations.js` parses from/to/conversation_id and stamps threading ids; `forms.js` parses `kind: form-request` outbox mail into console modal cards; `rooms.js` routes `to: room` by `kind:`; `dispatcher.js` and `hub-memory.js` extract `subject:` for "Pending subjects" hints and defer-wake handling; the console renders mail and archive listings from these fields; `hasIdenticalMessage()` dedupes on from/to + normalized body.

### (b) What changes

- Filename becomes `<timestamp>-<from>-<to>.md`. Routing falls out of the name; chronological ordering falls out of the timestamp (today the date-only filename sorts only within a day and depends on subject slugs that can collide or reorder).
- Body becomes exactly: subject line, blank line, message body. No `---` fences, no other metadata.
- All frontmatter parsing in the mail path is replaced by filename parsing (one parser, one place) + first-line subject read.

### (c) What stays the same

- Mail is still a plain `.md` file in an inbox/outbox directory; archive is still `inbox/archive/`; quarantine semantics unchanged.
- The router's poll model, recipient validation (`[A-Za-z0-9_-]+` single slug), and unknown-recipient WARN stay.
- Journal/sitemap/docs formats are untouched — this is mail only.

### (d) Migration / compat — operator decisions LOCKED 2026-12-08

- **Lost metadata channels (RESOLVED).** No `kind:` frontmatter and no defer-wake message kind: deferred mail lives in `.bizagent/deferred/` with the future send timestamp (UTC stamp, see the timestamp decision below) in the filename; the CP poller moves due files into the right inbox. Form requests are not messages at all — they are files in `.bizagent/form-requests/` turned into console cards by their own poller; the mail path never sees them. Room mail keeps its metadata in the filename (`<ts>--<from>--room--<roomId>--<roomKind>.md`). `requesting_agent` moves onto the form-request file as a header line.
- **Conversation threading (RESOLVED — implementation resolution).** Route-time resolution (`resolveConversationForMail` heuristics) plus a small sidecar map (`.bizagent/mail-cids.json`, keyed by mail basename) records explicit ids known to writers; CP consumers read the sidecar. Agents never see it.
- **Timestamp format (RESOLVED 2026-12-08; REVISED 2026-12-11, operator decision).** Human-readable UTC stamp `YYYY-MM-DDTHHMMSSZ` (e.g. `2026-12-11T214653Z`) — fixed width so lexicographic filename sort is chronological, `Z` makes UTC unambiguous, no `--` inside the stamp so the field separator stays parseable. Originally plain Unix epoch-ms; switched so filenames read at a glance without a conversion step. Collisions bump the timestamp by 1 s under the stamp (1 ms under epoch-ms; no random suffix — the filename stays fully parseable). **Emission is flag-gated** (`settings.mail_filename_stamp`, default off = epoch-ms): with `mail_v2` already live, stamp-emitting code synced before the CP restart would make CLI-spawned writers produce filenames the running pre-restart parser quarantines, so stamps switch on together with the operator's CP-restart window. The parser accepts BOTH timestamp forms unconditionally, so flipping the flag never orphans in-flight mail; once the flag is on, boot runs `migrateEpochMailFilenames` over outbox/inboxes/deferred/form-requests (archive and quarantine stay as written). The same stamp format is used for form-request filenames (same flag) and turn-file ids (`agent-<slug>-<stamp>-<hex>.md`, CP-internal — switches at the restart, both id forms accepted by the PID-light slug parser).
- **Subject disappears from the filename.** Accepted per spec (subject is the first body line); console listings read the first body line.
- **In-flight mail (RESOLVED).** Cutover assumes all mailboxes are empty — no in-flight mail, so the dual-format/legacy-parser window is DROPPED from the migration. Under v2, legacy-format files are unparseable and quarantined; archive history stays legacy-format forever (read-only).

## 2. `directory_path` tool call

### (a) How it works today

- There is **no path tool**. Path knowledge reaches agents three ways: (1) the turn prompt prints the hub absolute path and the agent's inbox/outbox paths literally; (2) `templates/dispatch.md.template` and `templates/agent.md.template` bake in literal relative paths (`agents/{{slug}}/inbox`, `scripts/write-message.sh`, …); (3) `scripts/bx.sh path <slug> inbox|outbox|archive|journal|docs|root` — a shell script invoked through `execute_shell_command` — resolves paths from the hub root so agents never hand-build them. `bx.sh` exists precisely because small models derail on long-path typo loops (2026-12-06 fleet front-door effort, public `37d14fd`/`60fd9aa`).
- The agent runtime (`agent-runtime/src/tools.js`) registers 11 static built-in tools; the runtime process runs with cwd = hub root, and file tools require absolute paths (iteration-7 lesson: relative paths resolve against the hub root and have written into the hub tree).

### (b) What changes

- New built-in tool `directory_path` in `agent-runtime/src/tools.js`: a few simple parameters (kind of thing — inbox, outbox, archive, dev/project directory, journal, docs, log file, session file, hub root; plus slug where relevant) returning **exactly one thing: the full path**. No prose, no listing — navigation becomes a tool call.
- Implementation is small: the same resolution table `bx.sh path` already uses, moved into the runtime (hub root known from the runtime's launch context/cwd), plus the additional kinds the spec asks for (dev directory, log file) which `bx.sh` does not serve today — those need a defined mapping (project roots from the agent's registry project list; log files under `logs/`).
- Prompt text stops baking in literal paths wherever a tool call can produce them.

### (c) What stays the same

- The other 10 built-ins, MCP tool plumbing, helper gating, and tool-result caps are untouched.
- `bx.sh` remains for its non-path verbs (read/archive/reply/session) until those are replaced on their own; its `path` subcommand can remain as a backward-compatible alias.

### (d) Migration / compat

- Purely additive: old prompts keep working while new templates teach the tool. No CP restart dependency beyond the runtime being launched fresh per dispatch (it already is).
- **Kind list APPROVED as written (2026-12-08).** v1 enum: `inbox`, `outbox`, `archive`, `journal`, `docs`, `project` (dev directory, requires project name), `logs`, `session` (requires conversation id), `root`.
- Security note: the tool must validate slug/kind against the registry exactly like `bx.sh` (`valid_slug`) so it cannot be used to probe arbitrary paths; it returns paths, it does not verify or create anything.

## 2.5 Messaging tool contract (inbox_read / mail_get / send_message)

**Status: IMPLEMENTED (2026-12-12).** The operator-approved messaging tool contract is canonically documented in `docs/2026-12-11-messaging-tool-contract.md` (draft at `.bizagent/uploads/hub/2026-08-14-bizagent-78cf12/20261210144959-c785-convo.md`, decisions resolved there). Summary:

- Three built-in agent-runtime tools in `agent-runtime/src/mail-tools.js`, registered via `tools.js` (`MAIL_TOOLS`) and offered by `activeTools()` only when enabled: `inbox_read` (OLDEST pending message, ONE per call — operator decision, no bulk pass; empty inbox → `no pending mail` note), `mail_get` (full body of an id returned by `inbox_read` this turn; serves the 8,000-char truncation), `send_message` (subject+body to one registry-validated slug, optional ≤8 image attachments under `.bizagent/uploads/`/`company/` with the `Attachments:` block rendered by the tool; writes through the existing v2 send path `scripts/send-message.sh` → `writeOutboxMessage` → `writeMailFile`, conversation id threaded from the environment).
- Archive semantics: **Option A with the "handled" trigger** — `inbox_read` is non-destructive; the runtime records every id it returned and archives them (inbox → `inbox/archive/`) on a clean turn exit (`agent-runtime/src/index.js` hook after `runAgent`); crash / non-zero exit leaves mail pending. No agent-side archive call.
- Rollout gate: none since 2026-12-27 — the tools ARE the mail path (operator decision; the `mail_tools` switch described here originally was removed, see `docs/2026-12-11-messaging-tool-contract.md` §Rollout). Helpers never get them; `send_message` is in DESTRUCTIVE_TOOLS (interactive confirm).
- Vision: mail bodies returned by `inbox_read`/`mail_get` feed the same read-triggered attachment path as `read_file` (§4e) — `test-vision-mail.sh` stays green.
- No path knowledge, no scripts in the agent-facing surface for these operations; `directory_path` mail kinds and `bx.sh read|archive` remain as backward-compatible aliases until step 5.
- Tests: `agent-runtime/test/mail-tools.test.js` (23 units), `tests/test-mail-v2.sh` Part 5 (real-script round-trip + error strings + archive), `tests/test-crash-resilience.sh` §6 (crash leaves mail pending), `tests/test-agent-runtime.sh` wiring block.

## 3. Sending is a script, not a write

### (a) How it works today

- Agents send by running `scripts/write-message.sh --to <slug> --from <slug> --subject … --body …|--body-file F` (wraps `bizagent-control-plane.js write-message` → `writeOutboxMessage()`), which writes a frontmatter mail into the **sender's own outbox**. The CP router then polls all outboxes and delivers to the recipient's inbox. Hand-written outbox files are also permitted today if they match the format exactly.
- The CP itself is a mail writer too: `dispatcher.js` (dispatch mail, defer-wake, notifications), `hub-turn-safety.js` (finalizing the reserved operator-reply body), `server.js` (operator console mail). The hub→user reply path funnels through a reserved body file (`.bizagent/pending-replies/<cid>.body.md`) to guarantee one delivery per turn.
- Guards already in `writeOutboxMessage`: slug validation, single-recipient validation, subject required, body dedupe, reserved-body funnel.

### (b) What changes

- One send script with three parameters — sender slug, recipient slug, message (subject + body only). It computes the destination, generates the timestamped filename per feature 1, writes the file, and does nothing else (no conversation-id logic, no funneling, no flags).
- Hand-writing outbox files becomes obsolete/unsupported: the filename format and subject-line body are generated by the script, removing the whole "frontmatter-only file / wrong fences" failure class from the ternary work.
- `write-message.sh` is replaced (or reduced to a thin alias) by the new script; the CP-internal writers migrate to the same filename generator so CP-written mail and agent-written mail are format-identical.

### (c) What stays the same

- The router still does delivery-time work that a dumb writer cannot: recipient validation/quarantine, dedupe, conversation stamping, form-request capture, room fan-out, user-inbox delivery recording, completion notices — **unless** the operator chooses direct-to-inbox (next bullet).
- The reserved-body funnel for hub→user console replies stays (it is a hub-turn mechanism, not agent mail).

### (d) Migration / compat — operator decisions LOCKED 2026-12-08

- **Send destination (RESOLVED — framing superseded).** There is ONE hub-wide outbox for the entire hub (no per-agent outboxes); the filename carries from/to and the send script just writes there. The sender-outbox-vs-direct-to-inbox framing is superseded: the router keeps doing delivery-time work (validation/quarantine, dedupe, conversation stamping, room fan-out, completion notices) exactly as today, only the writer and format change.
- **Spoofing surface.** Unchanged from today: the send script trusts the caller's sender slug (as `write-message.sh --from` does); the router still sees, validates, and logs every message.
- **In-flight mail:** none — cutover assumes empty mailboxes (see §1d).
- **Body-file staleness rule (RESOLVED — kept).** The 15-minute refusal carries over to the new send script (shared-host /tmp cross-conversation leak class); `--allow-stale-body-file` and `BIZAGENT_BODY_FILE_MAX_AGE_SECS` keep their semantics.

## 4. Agents read their own inbox (no injection)

### (a) How it works today

- The dispatcher builds an **ephemeral turn prompt** per launch (`buildAgentTurnPrompt` in `control-plane/lib/hub-memory.js`; hub variant `buildHubTurnPrompt`): standing dispatch text (from `agents/<slug>/.dispatch.md`, regenerated from `templates/dispatch.md.template` on every launch by `ensureDispatchPrompt`) + a "This turn" block + **every pending inbox mail body inlined** in fenced blocks (clipped at `MAX_TURN_MAIL_CHARS`) + a vision block that attaches image attachments as model vision content. The file is passed to the CLI via its prompt flag and deleted on exit. The hub turn prompt additionally inlines the CP-compacted session excerpt and the reserved-reply delivery block.
- Agents are explicitly told to prefer the inlined "Pending mail" over tool-reading the inbox; `bx.sh read/archive` (with no-filename single-mail forms, tolerant substring matching) is the fallback path.
- **This inlining is deliberate and recent:** the entire ternary navigability effort (iterations 1–8, 2026-12-06/07/08) exists because small models derail on self-serve inbox reading — the baseline arm scored ~1/8 with the dominant derail class being exactly the read/archive step. Inlining + no-filename recipes is what got live runs passing.

### (b) What changes

- The turn prompt shrinks to: standing text + "your inbox is at `<path>`" (or a `directory_path` call result). No mail bodies injected. The agent lists/reads its inbox itself — with the new format that is one `directory_path` call plus reads of small, uniform files — and treats what it reads as the prompt to execute.
- The dispatcher stops clipping/attaching mail content at prompt-build time; `MAX_TURN_MAIL_CHARS` clipping moves from prompt-build to nothing (files are read whole) or to the read tooling.
- Prompt-size budget changes character: the 2,500-byte small-model standing cap currently fights to fit recipes for mail handling; with self-serve reading the standing text shrinks but per-turn token use grows slightly (tool calls + file reads instead of one inlined block).

### (c) What stays the same

- Memoryless-across-dispatches: still true; only the inbox is the memory.
- Archive-after-handling, one-completion-mail rules, loop guards, and the dispatcher's launch/hold/quarantine machinery are unchanged.
- The hub keeps its session-excerpt and reserved-body machinery (hub turns are a different shape; the spec targets agent inbox reading).

### (d) Migration / compat — operator decisions LOCKED 2026-12-08

- **Injection removal (RESOLVED — option a).** Remove injection for ALL agents and accept the measured small-model regression. No small-model carve-out, no one-call read tool.
- **Vision attachments (RESOLVED — deal breaker, gated).** Vision attachments are a deal breaker: design and implement a replacement (runtime-side attachment when reading a mail with an `Attachments:` block, or an attachment-returning read tool) and DO NOT ship injection removal until the replacement works. `tests/test-vision-mail.sh` must stay green in the new world. This gates rollout step 4.
- **"Treated as a prompt to be executed"** is already true today (inlined mail is model context); self-serve reading does not change the prompt-injection surface between agents, but it should be stated in templates so agents keep applying judgment to peer mail.
- **Existing agents' prompts:** `.dispatch.md` regenerates from the template on every launch, so the standing text flips automatically; `agents/*/agent.md` files update only when regenerated from `templates/agent.md.template` (apply-template flow) — batch-refresh at cutover.

### (e) Vision-attachment replacement — DESIGNED + IMPLEMENTED 2026-12-08 (runtime-side, read-triggered)

**Chosen mechanism: runtime-side attachment when reading a mail with an `Attachments:` block** (the plan's first option — simplest reliable; no new tool, no read-tool API change). The injection path (§4a vision block + `<!-- bizagent-vision -->` marker) stays exactly as-is until step 4 flips; the new path is additive and both coexist harmlessly (a shared seen-set prevents double-attaching the same image when an agent re-reads mail that was already inlined).

**How it works (implemented in `agent-runtime/src/vision.js` + `src/index.js`):**

- When the agent's `read_file` tool returns a file whose text contains an `Attachments:` block, the runtime parses the block with `attachmentPathsFromText` — a byte-for-byte mirror of the control-plane parser (`hub-memory.attachmentPathsFromMailBody`), so only `- \`path\` (name)` lines inside that block count; prose that mentions a path never attaches anything.
- `collectAttachmentImages` filters the claimed paths with the same policy as the CP's `collectVisionImages`/`assertAllowedAttachmentPath`: image extension only (png/jpg/jpeg/webp/gif), path must resolve inside the hub root and under an allowed root (`.bizagent/uploads/` or `company/`), file must exist on disk; `..`/absolute/escaping paths are silently skipped. Results are hub-relative forward-slash paths, deduped against a per-turn seen-set (seeded with the turn prompt's marker paths) and capped at 8 images per turn (same cap as the CP-side turn block).
- The matched images are loaded with the existing `loadVisionBlocks` (base64 `image_url` data-URL blocks) and attached as ONE user message pushed right after that batch of tool results — text note ("N image attachment(s) from the file you just read are attached…") + image blocks. Tool messages stay contiguous behind their assistant turn; the user-message-with-images shape is the same one every provider already accepts for the initial prompt, so provider compatibility is unchanged.
- Provider rejection soft-fail mirrors the existing initial-image behavior: if the request right after a mid-turn attach fails with an image-related error (`looksImageRelated`), the vision message is replaced in place with a text note and the request retried once — the turn completes text-only and the model is told to say it cannot view images.
- Kill switch: `BIZAGENT_AGENT_VISION_READ_ATTACH=0` disables the read-triggered path (default on). Helpers never attach (their results are text returned to the hiring agent).

**How an agent RECEIVES a vision attachment in the new format:** the sender (operator console or another agent) puts the image path in the mail body under `Attachments:` as `- \`hub-relative-path\` (name)` — unchanged convention, same as today. After step 4 the agent reads the mail with `read_file`; the runtime sees the block and attaches the images to the model context automatically. The agent does nothing special — it answers about the image it can already see. (Today, with injection still on, the images arrive attached at turn start via the marker; re-reading the mail attaches nothing new.)

**How an agent SENDS a vision attachment in the new format:** unchanged from today's convention — include the image's hub-relative path as a `- \`path\` (name)` line under an `Attachments:` heading in the message body. The recipient's runtime (or the CP injection path pre-cutover) attaches it. No filename/format dependency: the `Attachments:` block lives in the body, which is identical in legacy and v2 formats.

**Tests:** `agent-runtime/test/vision.test.js` covers the parser (block scoping, prose immunity, block termination) and collector (safe roots, missing/non-image/traversal skips, seen-set dedupe, budget + MAX_IMAGES cap); `tests/test-vision-mail.sh` gained a `vision-read-attach` block exercising the runtime module against a temp hub with the exact CP attachment-body shape, plus wiring greps — and its stale pre-existing cache-bust assertion (hardcoded `v=20260928-drawer-underline`, long superseded; documented baseline failure) was replaced with the real invariant (styles.css/app.js carry a `v=` cache-bust), making the gate genuinely green for the first time in weeks.

## 5. Cross-cutting: control-plane dispatch & rendering

### (a) Today
`dispatcher.js` owns launch decisions off `pendingMail()`, builds turn prompts, spawns the CLI with the prompt file, deletes it on exit, holds/quarantines on repeated failures; `mail.js` routes; `conversations.js` threads mail into console chats and renders mail for the operator (frontmatter-derived from/to/subject/date); `server.js` serves inbox/outbox state to the console.

### (b) Changes
Filename parser replaces frontmatter parsing in mail.js/conversations.js/dispatcher.js/hub-memory.js (one shared module); console mail rendering reads subject from the first body line and date from the filename timestamp; "Pending subjects" hint derives from reading first lines (cheap) or is dropped.

### (c) Stays
Launch/hold/loop-guard/quarantine logic, conversation threading heuristics, the console UI structure, registry/cli.json.

### (d) Migration
Server-side files → **CP restart required** at cutover (production — schedule with the operator; coordinate with the hub, the operator schedules that window). No dual-format window: cutover assumes empty mailboxes (§1d). The console's archive browsers keep rendering legacy archive files via the retained legacy parser (archive is read-only history).

## 6. Cross-cutting: scripts (write-message.sh, bx.sh, defer.sh, form-answer.sh)

### (a) Today
`write-message.sh` (frontmatter writer, 15-min body-file guard, reserved-body funnel), `bx.sh` (inbox/read/archive/reply/session/path front door), `defer.sh` (writes `kind: defer-wake` mail), `form-answer.sh` (claims `.bizagent/forms/<id>.json`, writes `form-response:` mail).

### (b) Changes
`write-message.sh` → replaced by the new send script (§3); `bx.sh path` → superseded by the `directory_path` tool (kept as alias); `bx.sh read/archive` → simplified or retired once agents read inboxes directly (feature 4) — archive may become part of a read flow or stay as the one remaining script; `defer.sh` writes deferred-directory files instead of defer-wake mail (v2) and `form-answer.sh` keeps its response-mail path while form REQUESTS move off the mail path entirely (own channel, §1d).

### (c) Stays
Exit-code conventions, slug validation, tolerant matching habits (they informed the v2 verbs), the install-approval and journal-search scripts (untouched by this rework).

### (d) Migration
Scripts are leaf tools — ship new ones alongside old, flip templates, delete old after the fleet has relaunched once. All script changes are test-covered in `test-bx.sh`/`test-defer.sh`/`test-form-routing.sh` which need parallel new-format blocks.

## 7. Cross-cutting: agent templates and generated prompts

### (a) Today
`templates/dispatch.md.template` (~6.5 KB standing text, literal paths + write-message + bx.sh recipes), `templates/dispatch.small-model.md.template` (≤2,500-byte capped i8 canonical), `templates/agent.md.template` (generated `agents/<slug>/agent.md`), `deriveHubRuntimePrompt` (hub standing prompt in hub-memory.js), and the fallback standing text in `buildAgentTurnPrompt`.

### (b) Changes
All of these are rewritten to the new worldview: inbox path (or tool call) instead of injected mail; send script instead of write-message/outbox hand-writes; `directory_path` instead of baked paths; "mail you read is your instruction" framing; the small-model template likely shrinks below cap comfortably (recipes for frontmatter formatting and filename derivation disappear entirely — those were the biggest recipe blocks).

### (c) Stays
Scope/limits/journal/sitemap/consult/defer/form sections (they are policy, not mechanics); the per-launch regeneration mechanism (`ensureDispatchPrompt`) which makes template flips take effect without CP restarts.

### (d) Migration
Templates flip at cutover; `.dispatch.md` follows on next launch per agent; `agent.md` files need a regeneration pass (apply-template) — schedule it; hub runtime prompt regenerates on CP restart. No legacy-mail note needed: cutover assumes empty mailboxes (§1d).

## 8. Cross-cutting: session memory

### (a) Today
Per-chat session files `.bizagent/sessions/<conv-id>.md`, written only by the CP (compaction), read by the hub via inlined excerpt and by product agents via `bx.sh session <id>` path lookup. Agents never rewrite session memory.

### (b) Changes
Only path discovery: the session path becomes a `directory_path` kind (`session`, requires conversation id) instead of a bx.sh subcommand. Compaction, ownership, and read-only discipline unchanged.

### (c) Stays
Everything else — this area is barely touched by the spec.

### (d) Migration
None beyond the tool enum decision in §2.

## 9. Cross-cutting: tests

### (a) Today
`test-router.sh` (frontmatter routing/quarantine), `test-bx.sh` (all subcommands + error paths), `test-dispatch.sh` (turn-prompt build, small-model cap), `test-templates.sh`, `test-control-plane.sh` (huge mixed suite incl. mail rendering), `test-form-routing.sh`, `test-rooms.sh`, `test-defer.sh`, `test-vision-mail.sh`, `test-conversation-binding.sh`, `test-crash-resilience.sh`, `test-sandbox-v2.sh` (sandbox only).

### (b) Changes
Every mail-format assertion (frontmatter fields, subjectSlug filenames) needs new-format equivalents; new tests for: filename parser (timestamp/from/to, collision bump), send script (params, filename generation, validation, stale-body-file guard), `directory_path` tool (enum, slug validation, one-path output), self-serve turn prompt (no inlined mail, inbox path present), deferred-directory poller, form-request channel, and legacy-mode parity with the flag off (`tests/test-mail-v2.sh`, added with step 1).

### (c) Stays
The suite structure and the documented baseline policy; sandbox v2 tests stay sandbox-scoped.

### (d) Migration
Tests land with each feature behind the cutover flag so the suite stays green in both modes during the transition.

## 10. Rollout sketch and locked decisions

**Operator decisions — ALL LOCKED 2026-12-08 (hub mail relaying the operator's answers):**
- §1: No defer-wake message kind — deferred mail lives in a `deferred/` directory, the filename carries the future send timestamp, the CP poller moves due files into the right inbox. One hub-wide outbox for the entire hub (no per-agent outboxes); the filename carries from/to and the send script just writes there. Form requests are not messages — no form-request kind; forms are separated from the mail path entirely while staying working. Filenames use the human-readable UTC stamp (revised from epoch-ms 2026-12-11). Cutover assumes all mailboxes are empty: no in-flight mail, so the dual-format/legacy-parser window is dropped from the migration sections.
- §2: The proposed kind enum is approved as written: `inbox`, `outbox`, `archive`, `journal`, `docs`, `project`, `logs`, `session`, `root`.
- §3: The single hub-wide outbox supersedes the sender-outbox-vs-direct-to-inbox framing. The 15-minute body-file staleness guard is kept in the new send script.
- §4: Remove injection for ALL agents and accept the measured small-model regression (option a). Vision attachments are a deal breaker — a replacement (runtime-side attachment when reading a mail with an Attachments block, or an attachment-returning read tool) must be designed, implemented, and verified (`test-vision-mail.sh` green) BEFORE injection removal ships.
- Operational: CP restart window for the server-side cutover — coordinate with the hub; the operator schedules that window.

**Suggested sequencing (each step independently revertible):**
1. Filename/format module + new send script + single hub-wide outbox + deferred directory, behind a settings flag (`registry.settings.mail_v2`); CP-internal writers migrate. **Status: IMPLEMENTED (2026-12-08)** — `control-plane/lib/mail-format.js`, v2 branches in `mail.js`/`conversations.js`/`forms.js`/`hub-memory.js`/`hub-turn-safety.js`/`dispatcher.js`, `scripts/send-message.sh` + `scripts/request-form.sh`, `defer.sh` v2 poller backend; `tests/test-mail-v2.sh` green; full suite green with the flag off (46/3 = documented baseline). Not yet enabled on the live hub — activation is a CP-restart-window decision.
2. `directory_path` tool (feature 2) — additive, ships anytime. **Status: IMPLEMENTED (2026-12-08)** — `agent-runtime/src/directory-path.js` + registration in `agent-runtime/src/tools.js`; operator-approved kind enum (`inbox|outbox|archive|journal|docs|project|logs|session|root`), slug validated against registry.json like `bx.sh valid_slug`, `project` resolved from the registry projects list (own product by default), `session` sanitized like `safeConversationFileStem`; returns one path, verifies/creates nothing. Tests: `agent-runtime/test/directory-path.test.js` + registration checks in `tests/test-agent-runtime.sh`. Additive — no flag needed (the plan gates nothing on it); templates adopt it at step 3.
2.5. Messaging tool contract (inbox_read / mail_get / send_message) — the tool layer steps 3–5 adopt. **Status: IMPLEMENTED (2026-12-12)** — see §2.5 and `docs/2026-12-11-messaging-tool-contract.md`; originally behind `registry.settings.mail_tools`, now the mail path with no switch (operator decision 2026-12-27 — see the contract doc §Rollout). Additive — no template or injection change in this step.
3. Templates/prompts flip to the new script + tool (features 2+3 adoption).
4. Inbox self-serve (feature 4, option a) — LAST, gated on the vision-attachment replacement (§4d); injection removal does not ship until that replacement works and `test-vision-mail.sh` is green. **Gate status: the replacement is DESIGNED + IMPLEMENTED (§4e) and `tests/test-vision-mail.sh` is green (its stale pre-existing cache-bust assertion fixed) — step 4 itself remains pending, scheduled separately with the operator.**
5. Drain/retire: remove the legacy parser branches, retire `write-message.sh`/`bx.sh path` (empty-mailbox cutover; archive stays legacy read-only).
