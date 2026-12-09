# Clean-install guide: directory tour + agent tool reference

This page is written for someone looking at a **fresh BizAgent install**. Part 1 walks every top-level directory and says who owns it (the **control plane** = generated/routing machinery, the **agent** = mailboxes/journals/project work, the **operator** = configuration and secrets). Part 2 itemizes every tool an agent can call in a turn, verified against the runtime (`agent-runtime/src/tools.js`) and the `scripts/` tree — not from memory.

## Part 1 — Directory structure tour

A fresh install is a single hub directory (cloned from this repo) plus per-product project repos added later. After `bash install/install.sh` the hub root looks like this:

- `agent-runtime/` — the `bizagent-agent` runtime: an OpenAI-compatible tool-calling loop (`src/tools.js` defines the built-in tools, `src/client.js` the LLM client, `src/mcp-client.js` optional MCP). Framework code; agents never edit it. Owner: framework/operator.
- `agents/<slug>/` — one directory per product agent (created when a product is registered). Contains the agent's standing constitution `agent.md`, the generated launch prompt `.dispatch.md` (rendered from `templates/dispatch.md.template` on every launch), the mailboxes `inbox/` (+ `inbox/archive/`, `inbox/quarantine/`) and `outbox/`, the per-project journal `.agent/journal/`, and the runtime lock `.lock`. Owner: the agent owns mail + journal; the control plane owns `.dispatch.md` and `.lock`. (With `settings.mail_v2` on, the per-agent `outbox/` is replaced by a single hub-wide `outbox/` — see the `write-message.sh` entry in Part 2.)
- `company/` — the operator's company-level knowledge inputs (vision docs, product ideas, commercial notes). Agents read it; only the operator (or a hub dispatch) writes it. Owner: operator.
- `control-plane/` — the Node server (`server.js` + `lib/`): web UI, mail router, dispatcher, health, sessions, forms. Framework code; agents never edit it. Owner: framework/operator.
- `docs/` — architecture and planning documents (`ARCHITECTURE.md`, feature specs, operator guides like this one). Owner: framework + agents (docs passes).
- `hooks/` — git hooks shipped with the repo (e.g. `pre-push`). Owner: framework.
- `inbox/` and `outbox/` — the **hub's own mailbox**. The hub is itself an agent (the Products Team Lead), so it gets the same inbox/outbox/archive layout at the hub root. Owner: hub agent; the control plane routes files between mailboxes.
- `user/inbox/` — browser-visible replies. Only the hub root `outbox/` may address `user`; the server relays those files into web conversations and archives them. Owner: control plane.
- `install/` — the installer (`install.sh`) and systemd unit templates (control plane, llmapi). Run once by the operator. Owner: operator (invokes), framework (provides).
- `journal/` — the **hub's own journal** (`.agent/journal/` equivalent for the hub agent). Product agents' journals live in their project repos, not here. Owner: hub agent.
- `knowledge-stack/` — the published knowledge base: `00-company-*.md` company docs, per-product `<slug>-<file>.md` snapshots (overviews, sitemaps, design docs), `playbooks/` (proven cross-agent procedures, hub-owned), and `MANIFEST.md`. Curated by the hub from agent contributions. Owner: hub.
- `library/` — operator-facing plans and specs surfaced in the web UI Library tab (agents write plans/specs here on hub dispatch). Owner: agents on dispatch; UI served by the control plane.
- `logs/` — runtime logs (control plane, llmapi, dispatch captures). Written by services; safe to rotate/prune. Owner: control plane.
- `scripts/` — operational scripts: control-plane lifecycle, mail (`write-message.sh`, `bx.sh`), deferrals (`defer.sh`), forms (`form-answer.sh`), journal search, install approval, nightly/weekly, upgrade/factory-reset. Owner: framework; agents invoke them.
- `templates/` — generation templates: `agent.md.template`, `dispatch.md.template` (+ the small-model variant), `NIGHTLY.md`, `WEEKLY.md`, industry presets. Owner: framework.
- `tests/` — the integration test suite (`run-tests.sh` + per-area `test-*.sh`). Owner: framework.
- `.bizagent/` — **runtime state, gitignored**. Notable children: `env` (secrets/env vars, mode 600), `auth.json` (console login), `sessions/<conv-id>.md` (per-conversation session memory) and `hub-session.md` (hub chat memory, compacted by the control plane — agents must not rewrite it), `conversations/` (UI chat history JSON), `prompts/` (`hub.md` always-on prompt + `turns/` ephemeral turn prompts), `defer/` (scheduled wakes), `forms/` (DGen form responses, claim-once), `helper-slots/` (live helper pool), `pending-replies/` (reserved operator-reply bodies), `quarantine/` (invalid mail), `journal-fts.sqlite` (journal search index, safe to delete), `install-allowlist.json` (operator pre-approved installs), pidfiles/heartbeat/`.bak` state copies. Owner: control plane (agents touch only their own slots/forms via the documented scripts).
- Root files — `registry.json` (source of truth: products, providers, settings; operator-owned), `cli.json` (LLM provider endpoints/keys; operator-owned, seeded from `cli.json.example`), `AGENT.md` (the hub setup/operations manual), `llmapi.js` (local LLM proxy service), `sitemap.md` (hub repo map), `README.md`, `LICENSE`.

Ownership in one line: the **operator** owns configuration and secrets (`registry.json`, `cli.json`, `.bizagent/env`, `company/`), the **control plane** owns generated state and routing (`.bizagent/`, `.dispatch.md`, mail movement), and **agents** own their mailboxes, journals, sitemaps, and the project repos they are assigned.

## Part 2 — Agent tool-call reference

Every agent turn (hub and product agents alike) runs the same runtime with the same built-in tools. Tools are defined in `agent-runtime/src/tools.js`; results are JSON and capped (~100 KB per tool result; larger results are truncated with a preview).

### Built-in tools (always available)

- `list_directory` — list files and subdirectories in a directory, non-recursive (`.git` and `node_modules` filtered, max 500 entries). Params: `path` (string, default `"."`).
- `glob_files` — find files matching a glob pattern (`**` and `*` supported; prefers `rg --files`, falls back to `find`; max 200 results). Params: `pattern` (string, required), `root` (string, default `"."`).
- `grep_search` — search file contents for a regex or fixed string (ripgrep if available, else `grep -R`; max 50 matching lines). Params: `pattern` (string, required), `path` (string, default `"."`), `glob` (string, optional file filter), `case_insensitive` (boolean), `fixed_string` (boolean).
- `read_file` — read a UTF-8 file, optionally sliced by line (output capped at ~120 K chars). Params: `path` (string, required), `offset` (number, 1-based start line, optional), `limit` (number, max lines, optional). If the returned text contains an `Attachments:` block, any image paths listed there that pass the control plane's attachment policy (image extension, inside the hub, under `.bizagent/uploads/` or `company/`, existing on disk) are attached to the conversation as images automatically (max 8 per turn, deduplicated against the turn prompt's inlined attachments; disable with `BIZAGENT_AGENT_VISION_READ_ATTACH=0`).
- `write_file` — create or overwrite a file; creates parent directories. Params: `path` (string, required), `content` (string, required).
- `search_replace` — edit a file by replacing an exact string; fails unless `old_string` occurs exactly once (or `replace_all` is set). Params: `path`, `old_string`, `new_string` (strings, required), `replace_all` (boolean, default false).
- `delete_file` — delete a file. Params: `path` (string, required).
- `execute_shell_command` — run a shell command (for tests, git status/diff, builds, and the `scripts/` helpers below); non-zero exits still return stdout/stderr. Params: `command` (string, required), `timeout` (number, ms; default 60000, clamped 1000–300000), `cwd` (string, optional working directory).
- `fetch_url` — HTTP GET a public URL and return the text body (capped at ~100 K chars). Params: `url` (string, required).
- `directory_path` — resolve ONE full hub path per call from short identifiers, so agents never hand-build or guess absolute paths. Params: `kind` (string, required — `inbox` | `outbox` | `archive` | `journal` | `docs` | `project` | `logs` | `session` | `root`), `slug` (string, optional — defaults to the calling agent; `hub` is valid), `project` (string, required only for `kind: project` — a name from the registry projects list), `conversation_id` (string, required only for `kind: session`). Slugs are validated against `registry.json`; the tool returns the path only and verifies/creates nothing. `scripts/bx.sh path` is the shell equivalent.
- `journal_search` — keyword full-text search over dated journal files (SQLite FTS5 with a ripgrep fallback; index at `.bizagent/journal-fts.sqlite`). Use it for "what did we decide/learn about X?" instead of grepping. Params: `query` (string, required), `product_slug` (string, optional — hub scope only), `since` / `until` (strings, `YYYY-MM-DD` bounds, optional), `limit` (number, default 8, clamped 1–20). **Scope is fail-closed:** product agents search only their own product's journals; the hub searches all products.
- `hire_helper` — hire a cheap in-turn helper for bounded read-only work; the helper runs as an unnamed short-lived agent and returns one text result the parent reviews. Helpers cannot write, mail, or hire. Params: `kind` (string, required — `research` | `search` | `summarize` | `test-extract`), `justification` (string, required — one sentence why this is cheaper than doing it yourself), `prompt` (string, required — the exact task), `done_when` (string, required — the helper's finish condition). Pool config lives in `registry.json` → `settings.helpers` (default pool 10, wall cap 120 s, 1 concurrent helper per agent, default model Venice `qwen3-5-9b`); helpers get only the read-only tools (`list_directory`, `glob_files`, `grep_search`, `read_file`, `fetch_url`) plus `execute_shell_command` for the `test-extract` kind. If the pool is full the tool errors and the parent does the work itself.

### Optional MCP tools (context-dependent)

When `registry.json` → `settings.mcp.enabled` is true, each configured server's tools are connected at launch and appear in the same function-call loop as `mcp__<server>__<tool>`. They exist only for that turn (connected at launch, torn down at exit) and only when the setting is on — default is off. See `docs/MCP-ONBOARD.md` and the MCP section of `docs/ARCHITECTURE.md`.

### Script-based capabilities (invoked via `execute_shell_command`)

These are plain scripts, not model-visible tools, but they are the sanctioned way agents do anything beyond file editing:

- `scripts/bx.sh` — the mail/path front door; agents pass short identifiers, never absolute paths. Subcommands: `inbox <slug>` (list pending mail), `read <slug> [mail-file]`, `archive <slug> [mail-file]` (mail-file may be an exact name or a unique substring; with no filename it acts on the single pending mail), `reply <conversation-id> (--body TEXT | --body-file PATH [--force])` (writes the reserved operator-reply body), `session <conversation-id>` (prints that chat's session-memory path), `path <slug> inbox|outbox|archive|journal|docs|root` (prints a resolved path; `hub` is a valid slug). Exit codes: 0 ok, 1 usage, 2 unknown slug, 3 missing file.
- `scripts/write-message.sh` — write a correctly named outbox mail with YAML frontmatter: `--to <slug|user> --from <slug> --subject "..."` plus `--body TEXT` or `--body-file PATH` (a body file older than ~15 minutes is refused — `/tmp` is shared across agents; optional `--conversation-id`). Writes to `agents/<from>/outbox/`, or the hub root `outbox/` when `--from hub`. When `registry.json` → `settings.mail_v2` is on, mail switches to the filename-is-the-envelope format (`<epoch-ms>--<from>--<to>.md`, no frontmatter) routed through a single hub-wide outbox, and `scripts/send-message.sh` is the send front door (`scripts/request-form.sh` for form requests); with the flag off (the default) behavior is exactly as described here.
- `scripts/defer.sh` — schedule a one-shot deferred wake mail: `--to <slug|hub> --from <slug|hub> --in <duration> --subject ... --body ...` with optional `--once-key KEY` (poll loops replace rather than stack), `--id`, `--conversation-id`; also `--cancel <defer_id>`, `--list [--to slug]`, `--reconcile`. Min delay 1 m, max 7 d. See `docs/DEFERRED-WAKE.md`.
- `scripts/form-answer.sh <form-id>` — claim a submitted DGen form response: prints the response JSON and deletes the file in the same step so sensitive values do not outlive use; unclaimed files are auto-deleted after 24 hours. Requests are made with `write-message.sh --kind form-request` and a ` ```dgen ` fenced block (see `docs/2026-10-18-dgen-form-requests.md`).
- `scripts/journal-search.sh` — CLI form of `journal_search` for humans and tests: `--query "..." [--product slug] [--since ...] [--until ...] [--limit N] [--json]`.
- `scripts/install-approval.js` — software-install gate: `check --hub <hub> --command "<cmd>" [--slug s]` (exit 0 = allowlisted in `.bizagent/install-allowlist.json`, 1 = denied), `log --status requested|approved|denied|deferred|installed --command ...` (appends to `logs/install-audit.jsonl`), plus `init` and `show`. Agents never install software on their own; denied or unlisted commands mean "mail hub an install request".
- `scripts/chat.sh` — operator-facing SSH path into the same messaging system (pick a conversation, talk to the hub from a terminal). Not an agent tool; listed for completeness.

### Session memory and context files

- Per-conversation session memory lives at `.bizagent/sessions/<conversation-id>.md` (find the path with `bx.sh session <conversation-id>`); the hub chat uses `.bizagent/hub-session.md`. The **control plane compacts these files** — agents read them for context but must never rewrite them.
- Each launch also receives an ephemeral turn prompt under `.bizagent/prompts/turns/` (pending inbox bodies inlined) on top of the standing prompt (`agents/<slug>/.dispatch.md`, or `.bizagent/prompts/hub.md` for the hub).

### Hub vs product agent differences

- The **built-in tool set is identical** for hub and product agents; there is no per-agent tool allowlist for built-ins.
- `journal_search` scope differs: product agents are fail-closed to their own product's journals; the hub (or any caller without a product slug) searches everything.
- Mail addressing differs: product agents report to `hub` (or allowed peers); only the hub root `outbox/` may address `user`.
- `hire_helper` is available to any agent when `settings.helpers.enabled` is true in `registry.json` (example default: off); helpers themselves get the reduced read-only set described above.
- MCP tools appear for every agent equally when `settings.mcp` is enabled — no per-agent allowlists in the current slice.
