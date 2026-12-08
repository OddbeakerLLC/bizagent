# Framework rework: feature-by-feature plan (current vs. new)

- **Date:** 2026-12-08
- **Author:** bizagent (Agent BA), per hub dispatch
- **Status:** PLAN ONLY — no implementation has started. Nothing here ships until the operator approves the plan.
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

### (d) Migration / compat — and operator decisions needed

- **Lost metadata channels (decision required).** Today's optional frontmatter carries four things the new format has no home for: `kind:` (defer-wake vs form-request vs plain), `room:` + room kind (multi-agent chat rooms, Tier 2), `requesting_agent:` (form attribution/routing), and `conversation_id:` (chat threading for agent→hub completions and hub→user delivery). Options: encode kind in a filename segment, use reserved subject prefixes (`form-request: …` already exists as a convention), or keep an optional minimal frontmatter during/after transition. Rooms and forms **break silently** if this is not decided — this is the largest hidden cost of feature 1.
- **Conversation threading (decision required).** `resolveConversationForMail` already has sender-based heuristics (archive recovery, product binding) that can work from the filename's sender slug, but explicit `conversation_id` is more reliable for hub→user replies and completion notices. Decide: rely on heuristics, or add a sanctioned subject/body convention.
- **Timestamp format (decision required).** Epoch-ms (v2 style, trivially sortable, opaque to humans) vs `YYYY-MM-DD-HHMMSS` (human-readable, still sortable, same-day collisions need the existing suffix). Either works; the collision suffix must remain parseable (strip a trailing `-[hex]` segment before splitting fields).
- **Subject disappears from the filename.** Outbox/inbox listings and the turn prompt's "Pending subjects" hint lose at-a-glance subjects until the file is read. Acceptable per spec (subject is the first body line); console listing pages may want to show the first body line instead.
- **In-flight mail.** At cutover there will be old-format files in inboxes/outboxes and archive. The router needs a dual-format window (parse filename-envelope mail; fall back to frontmatter parsing for legacy files) until drained; archive history stays legacy-format forever (read-only, no parser changes needed if we keep the legacy branch in one function).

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
- **Kind list needs operator sign-off** (the spec says "what kind of thing: inbox, outbox, dev directory, log file, etc." — the exact enum is unspecified). Proposed v1 enum: `inbox`, `outbox`, `archive`, `journal`, `docs`, `project` (dev directory, requires project name), `logs`, `session` (requires conversation id), `root`.
- Security note: the tool must validate slug/kind against the registry exactly like `bx.sh` (`valid_slug`) so it cannot be used to probe arbitrary paths; it returns paths, it does not verify or create anything.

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

### (d) Migration / compat — and operator decisions needed

- **"Computes the recipient's outbox" is ambiguous (decision required).** Read literally, the spec's script writes to the *recipient's* side — which in the v2 spike means **directly into the recipient's inbox** ("routing IS the filename"). That removes the router from the agent-mail path entirely and with it: conversation_id stamping/threading, form-request capture, room fan-out, dedupe, unknown-recipient quarantine, and agent-completion notices — all currently router-side. The alternative reading (script writes the sender's outbox, router delivers as today) keeps all of those and changes only the format/writer. **Recommendation:** sender-outbox + router (option B) for v1, with direct-to-inbox as a later step once the router's services have explicit new homes. Operator call.
- **Spoofing surface.** The script trusts the caller's sender slug (as `write-message.sh --from` does today). With direct-to-inbox there is no router left to validate/audit the sender; with sender-outbox the router still sees and logs every message. Another point for option B.
- **In-flight mail:** during the dual-format window the old and new scripts can coexist; agents' prompts switch to the new script via templates (regenerated per launch).
- **Body-file staleness rule** (15-minute refusal, shared-/tmp safety) should carry over to the new script — it exists because of a real cross-conversation leak class.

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

### (d) Migration / compat — and operator decisions needed

- **Conflict with the small-model investment (decision required — the big one).** Removing injection reverses the mitigation for the measured small-model failure classes (T3/T4: never reading the inbox, looping on read/archive). Options: (a) remove injection for all agents and accept/measure the regression; (b) keep injection only for `small_model: true` registry entries and self-serve for strong models; (c) remove injection but make reading a single trivial tool call (e.g. a `read_inbox` tool that returns all pending messages, or `bx.sh read`-style one-shot) so the derail surface stays near zero. The spec says "no more injecting" flatly, but the operator should make this call with the ternary data in view.
- **Vision attachments break.** Images reach the model because the CP scans pending mail at prompt-build time and attaches them as vision content (`visionTurnBlock` + `<!-- bizagent-vision -->` marker). With no injection there is no prompt-build scan. Needs a replacement (runtime-side attachment when the agent reads a mail with an `Attachments:` block, or a tool that returns attachments) or an accepted gap.
- **"Treated as a prompt to be executed"** is already true today (inlined mail is model context); self-serve reading does not change the prompt-injection surface between agents, but it should be stated in templates so agents keep applying judgment to peer mail.
- **Existing agents' prompts:** `.dispatch.md` regenerates from the template on every launch, so the standing text flips automatically; `agents/*/agent.md` files update only when regenerated from `templates/agent.md.template` (apply-template flow) — old copies keep describing injection until then, which is harmless but should be batch-refreshed at cutover.

## 5. Cross-cutting: control-plane dispatch & rendering

### (a) Today
`dispatcher.js` owns launch decisions off `pendingMail()`, builds turn prompts, spawns the CLI with the prompt file, deletes it on exit, holds/quarantines on repeated failures; `mail.js` routes; `conversations.js` threads mail into console chats and renders mail for the operator (frontmatter-derived from/to/subject/date); `server.js` serves inbox/outbox state to the console.

### (b) Changes
Filename parser replaces frontmatter parsing in mail.js/conversations.js/dispatcher.js/hub-memory.js (one shared module); console mail rendering reads subject from the first body line and date from the filename timestamp; "Pending subjects" hint derives from reading first lines (cheap) or is dropped.

### (c) Stays
Launch/hold/loop-guard/quarantine logic, conversation threading heuristics, the console UI structure, registry/cli.json.

### (d) Migration
Server-side files → **CP restart required** at cutover (production — schedule with the operator). Dual-format parsing window as in §1. The console's archive browsers keep rendering legacy archive files via the retained legacy parser.

## 6. Cross-cutting: scripts (write-message.sh, bx.sh, defer.sh, form-answer.sh)

### (a) Today
`write-message.sh` (frontmatter writer, 15-min body-file guard, reserved-body funnel), `bx.sh` (inbox/read/archive/reply/session/path front door), `defer.sh` (writes `kind: defer-wake` mail), `form-answer.sh` (claims `.bizagent/forms/<id>.json`, writes `form-response:` mail).

### (b) Changes
`write-message.sh` → replaced by the new three-parameter send script (§3); `bx.sh path` → superseded by the `directory_path` tool (kept as alias); `bx.sh read/archive` → simplified or retired once agents read inboxes directly (feature 4) — archive may become part of a read flow or stay as the one remaining script; `defer.sh` and `form-answer.sh` must emit the new format (their `kind:`/routing metadata needs the §1 decision outcome).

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
Templates flip at cutover; `.dispatch.md` follows on next launch per agent; `agent.md` files need a regeneration pass (apply-template) — schedule it; hub runtime prompt regenerates on CP restart. Old-format mail still in inboxes at flip time is read by agents expecting the new format — the dual-format window should include a one-line "legacy mail may have a frontmatter header; ignore it" note in templates, or inboxes should be drained before flip.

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
Every mail-format assertion (frontmatter fields, subjectSlug filenames) needs new-format equivalents; new tests for: filename parser (timestamp/from/to, collision suffix), send script (three params, filename generation, validation), `directory_path` tool (enum, slug validation, one-path output), self-serve turn prompt (no inlined mail, inbox path present), dual-format router window, and migration of legacy in-flight mail.

### (c) Stays
The suite structure and the documented baseline policy; sandbox v2 tests stay sandbox-scoped.

### (d) Migration
Tests land with each feature behind the cutover flag so the suite stays green in both modes during the transition.

## 10. Rollout sketch and open decisions

**Suggested sequencing (each step independently revertible):**
1. Filename/format module + dual-format router + new send script (features 1+3, option B) behind a settings flag; CP-internal writers migrate.
2. `directory_path` tool (feature 2) — additive, ships anytime.
3. Templates/prompts flip to the new script + tool (features 2+3 adoption).
4. Inbox self-serve (feature 4) — last, gated on the operator's small-model decision; possibly small_model agents keep injection.
5. Drain legacy mail, remove the legacy parser branch, retire `write-message.sh`/`bx.sh path`.

**Operator decisions required before implementation:**
- §1: homes for `kind` / `room` / `requesting_agent` / `conversation_id` once frontmatter is gone (filename segments vs subject prefixes vs transition-only frontmatter).
- §1: timestamp format (epoch-ms vs human-readable) and collision-suffix encoding.
- §3: send destination — sender-outbox + router (recommended) vs direct-to-recipient-inbox (v2-style, loses router services).
- §4: injection removal vs small-model carve-out vs one-call read tool, given the ternary i1–i8 data.
- §2: final `directory_path` kind enum.
- Operational: CP restart window for the server-side cutover; agent.md regeneration pass; legacy inbox drain timing.
