# Messaging tool contract — inbox_read / mail_get / send_message

- **Date:** 2026-12-11 (drafted) · **Implemented 2026-12-12** (all decisions resolved; see "Resolved decisions")
- **Status:** ADOPTED — implemented as built-in agent-runtime tools; **the mail path, full stop** (operator decision 2026-12-27, corrected same day: the tools REPLACE the shell-script mail path — there is no opt-in/opt-out switch and no dual-path fallback)
- **Supersedes for the agent surface:** `scripts/send-message.sh`, `bx.sh read|archive`, `directory_path` kind `inbox`/`outbox`/`archive` (superseded only once templates flip at rework step 3; the scripts keep working for humans and tests)
- **Related:** `docs/2026-12-08-framework-rework-plan.md` (§3, §4 revised by this doc; §10 step 2.5)
- **Implementation:** `agent-runtime/src/mail-tools.js`, registered in `agent-runtime/src/tools.js`; turn-exit archive hook in `agent-runtime/src/index.js`

## Guiding principle

Receiving and sending a message is a **tool call with no environment knowledge**. No paths, no filenames, no listing, no concatenation, no format. A turn that receives one message and replies costs **two calls** (`inbox_read` + `send_message`), and neither is a path lookup.

`directory_path` stays for journal, docs, project, logs, session, root. It is the wrong primitive for mail and is removed from the mail flow (its mail kinds remain as backward-compatible aliases until step 5 retires them).

## Tool surface

Three tools, registered as built-ins alongside `read_file` and `journal_search` (`agent-runtime/src/mail-tools.js`, exported as `MAIL_TOOLS` and appended by `activeTools()` for every non-helper agent — they are the mail path, no switch; helpers never get them).

### `inbox_read`

```json
{}
```

- **No parameters.** Returns the **OLDEST** pending message for the calling agent, **one message per call** — no bulk pass (operator decision 2026-12-12; bulk only if a future need justifies it). Repeated calls walk the inbox: ids already returned this turn are not returned again.
- Non-destructive (see **Archive semantics**).
- Room mail is out of scope for v1: `to: room` files are never returned; they are handled by the room protocol.
- Return shape (JSON): `{ "success": true, "count": 1, "more": <pending-left>, "messages": [ { "id", "from", "subject", "body" } ], "note": "…" }`.
- `id` is the mail basename without `.md`. Unique by construction; no new id scheme.
- `body` truncated at **8,000 chars**; truncation appends `\n…[truncated, use mail_get]`.
- Empty inbox returns `{ "count": 0, "more": 0, "messages": [] }` **and** a text note `no pending mail` — do not rely on an empty array alone.
- `from` is always present so the agent can weigh peer trust.
- No tool result contains an absolute hub path.

### `mail_get`

```json
{ "id": "2026-12-12T065219Z--hub--alpha" }
```

- Returns the **full** body of one message already returned by `inbox_read` **this turn**, plus `from` and `subject`.
- Errors if the id was not returned by `inbox_read` this turn (no arbitrary probing): `'<id>' was not returned by inbox_read this turn`.
- One message, no batching.

### `send_message`

```json
{ "to": "hub", "body": "…", "subject": "optional", "attach": ["company/specs/x.png"] }
```

- `to` required. Single slug, validated against `registry.json` (`hub` plus product slugs). No multi-recipient.
- `body` required, non-empty.
- `subject` optional. **Default: first line of body, trimmed, ≤72 chars.** If supplied, the first line of the body is still sent as-is.
- `attach` optional, array, max 8. Paths are hub-relative; must resolve under `.bizagent/uploads/` or `company/`; extension must be png/jpg/jpeg/webp/gif; `..` and absolute paths rejected. The tool renders the `Attachments:` block itself (`Attachments:` + `- \`path\` (name)` lines — the exact shape the CP and the runtime's read-triggered vision attach parse).
- Returns `{ "ok": true, "id": "<basename-without-.md>", "to", "subject" }`.
- Writes through the **existing v2 send path** (`scripts/send-message.sh` → `writeOutboxMessage` → `writeMailFile`), so dedupe, recipient validation, and the conversation-id sidecar all still apply. The conversation id (when the dispatcher set one) is threaded from `BIZAGENT_CONVERSATION_ID` — never a model parameter. The 15-minute body-staleness guard is a body-FILE rule; this tool passes the body inline, so it does not apply. The script keeps working for humans.
- Vision: a mail body returned by `inbox_read`/`mail_get` feeds the same read-triggered attachment path as `read_file` (§4e of the rework plan) — an `Attachments:` block in a mail read through the tools attaches exactly like one read through `read_file`.

## Error strings

Actionable, and always enumerate valid values. Errors return the normal tool-error shape, never throw past the tool layer.

| Condition | Message |
|---|---|
| Unknown recipient | `unknown recipient 'prodcut' — valid: hub, alpha, beta` |
| Missing body | `send_message requires 'body'` |
| Empty body | `'body' is empty — nothing to send` |
| Bad attach path | `attachment 'x/y.png' is outside .bizagent/uploads/ and company/` |
| Missing attach file | `attachment 'company/specs/x.png' does not exist` |
| Non-image attach | `attachment 'notes.pdf' is not an image (png/jpg/jpeg/webp/gif)` |
| Attach over cap | `too many attachments (9) — max 8` |
| Unknown mail id | `'<id>' was not returned by inbox_read this turn` |

## Archive semantics — RESOLVED: Option A, "handled" trigger

**Option A — non-destructive read, runtime acks on clean exit**, with the hub refinement that the ack/archive trigger is **"handled", not "read"**: `inbox_read` changes nothing; the runtime records every id it returned during the turn and archives them (inbox → `inbox/archive/`) when the turn exits cleanly (exit 0). A crash or non-zero exit leaves the mail pending — the at-least-once guarantee in `ARCHITECTURE.md` is preserved. No agent-side archive call exists.

Tradeoff (a turn that reads 5 and handles 2 archives all 5 on success) is mitigated by the one-message-per-call decision: the agent reads only what it will handle, and `inbox_read` never re-returns an id within the same turn.

## Exclusions (write these down or they accrete)

- No `path` parameter anywhere.
- No `from` parameter — the runtime knows the slug from `BIZAGENT_AGENT_SLUG`.
- No `conversation_id` on the agent surface (threaded from the environment).
- No filename, no format, no frontmatter, no fences in the agent's hands.
- No `kind` (forms, deferrals) — those are separate channels.
- No listing step, no glob, no archive call.
- Rooms out of scope v1.

## Security

- Recipient and slug validation identical to the router (`[A-Za-z0-9_-]+`, registry membership).
- `inbox_read` reads only the calling agent's own inbox; hub reads `inbox/`. No cross-agent reads without a `slug` param (out of scope v1).
- Attachment paths resolved and containment-checked before the block is rendered; `..` and absolute paths rejected.
- Sender spoofing posture unchanged — `from` is env-derived, not caller-supplied.
- Tool returns no absolute hub path, so nothing in the model context reveals the filesystem layout.

## Resolved decisions (2026-12-12 hub dispatch)

- Archive semantics: **A**, refined — trigger is "handled" (clean turn exit), not "read".
- `inbox_read` returns **one message per call** (operator decision; the draft's `limit`/default-5/clamp-20 questions are moot).
- Body truncation limit: **8,000 chars** with the `…[truncated, use mail_get]` marker.
- `mail_get` ships **in v1** (it serves truncation).
- Re-reading already-archived mail in the same conversation: not supported v1 — a stuck turn re-reads only what is still pending; the dispatcher's failed-turn machinery handles stuck turns.

## Acceptance criteria

1. Receive one message and reply in **≤3 tool calls**, zero of them a path lookup (by design: 2).
2. `inbox_read` on an empty inbox costs one call and produces a clear "no pending mail" result.
3. A malformed attachment path produces an error naming the valid roots, and the turn continues.
4. No prompt or template in the agent path contains a literal inbox/outbox path after adoption (step 3 of the rework plan — pending, not this task).
5. `tests/test-crash-resilience.sh` covers: kill mid-turn after `inbox_read` → mail still pending (Option A).
6. Call-count regression: the receive-and-reply happy path is 2 calls by construction (one-message-per-call); asserted structurally by the tool signatures, not by a model fixture.
7. Small-model dispatch template converges: after adoption (step 3), `dispatch.small-model.md.template` differs from the standard template only in length-sensitive wording, not in mail mechanics.

## Test requirements (implemented)

- Unit: `agent-runtime/test/mail-tools.test.js` — return shape, ordering, one-per-call walk, truncation marker, `mail_get` scope check, every error string above, gate matrix, helper exclusion, archive semantics.
- Integration: `tests/test-mail-v2.sh` Part 5 — real write through `writeMailFile` → `inbox_read` → `send_message`, asserting the v2 filename round-trips (`parseMailFilename` on the tool's own output), plus the contract error strings and the archive/crash blocks.
- Regression: `tests/test-crash-resilience.sh` §6 (crash leaves mail pending; clean exit archives); `tests/test-agent-runtime.sh` static wiring block; `tests/test-vision-mail.sh` stays green (the vision read-attach path is untouched and now also fed by the mail tools).

## Rollout

**Operator decision 2026-12-27 (corrected same day): the mail tools REPLACE the shell-script mail path — no opt-in, no opt-out, no switch.** The earlier rollout framing (small-model profile first, then a default-ON flip with a `mail_tools` opt-out) was an agent-side staging decision, not an operator requirement; the `mailToolsEnabled` gate and the `registry.settings.mail_tools` / per-product `mail_tools` flags are removed entirely. The tools are offered to every non-helper agent and refuse nothing; helpers never get them (helper allowlist, not a rollout gate); `send_message` stays in DESTRUCTIVE_TOOLS (interactive confirm). The shell-script mail path (`send-message.sh`, `write-message.sh`, `bx.sh read|archive`) is REPLACED for agent use: the scripts remain as infrastructure (the tools' send path writes through `send-message.sh` → `writeOutboxMessage` → `writeMailFile`, and operators may still use them directly) but agents no longer use them as a mail interface — retiring them from the dispatch/agent templates is step 3 of the rework plan.

## Non-goals

- Replacing the router, quarantine, dedupe, or conversation threading.
- Multi-recipient send.
- Room mail.
- Changing the on-disk format — this contract is a layer above v2, not a revision of it.
- Human-facing CLI changes; `send-message.sh` keeps its current flags for operators and tests.
