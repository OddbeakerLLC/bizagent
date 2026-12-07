# Protocol v2 sandbox (spike)

Sandbox implementation of the protocol-v2 machine layer spec
(`docs/2026-12-07-protocol-v2-spec.md`). **Sandbox only** — nothing here touches
the live control plane. Beakernet wires its 8-task harness against this
directory to run the decision-gate batch against the ternary 27B endpoint.

## What is here

- `dispatch.js` — the sandbox dispatcher. Owns the loop in code: one-line
  bootstrap, shell-tool execution, dispatcher-owned retries/validation,
  iteration caps, wall-clock cap, and loop-guards (exact-repeat and
  same-send-target detection with deterministic nudges).
- `v2` — the scripted mail verbs. Three verbs, tolerant arguments, no flags to
  get wrong, no YAML. Copied into the workspace root on every launch so the
  agent runs it as `./v2 <verb>`.
- `tasks/`, `modules/` — example task file composing include modules by path
  reference (task files are subroutines; the agent reads only what it needs).

## Design-rule mapping (spec → implementation)

1. Bootstrap is one line — the dispatcher's system message is exactly
   `Read <task-file> and do what it says.` plus a one-word `Begin.` user turn.
2. Task files are includes — see `tasks/example-task.md` + `modules/*.md`.
3. All mail I/O is scripted — `./v2 send|read|done`; arguments are validated
   and corrected (paths → basenames, flag-or-positional both accepted, garbled
   filenames fuzzy-matched) instead of failing.
4. The filename is the envelope — `<epoch-ms>--<from>--<to>--<topic>.md`;
   body = subject line, blank line, plain content; no YAML headers. `send`
   writes directly into the recipient's inbox (routing IS the filename).
5. The dispatcher owns the loop — retries (transient API errors, 3 retries
   with exponential backoff), argument-JSON validation with corrective tool
   results, loop-guards, `--max-iters` (default 40), `--max-minutes` (default
   30), per-command timeout (default 120 s). The prompt contains no procedural
   rule the dispatcher can enforce.
6. Nothing to figure out — the only interface is the three verbs; `read`
   auto-archives (no archive step to derail on).

## Running a dispatch

```bash
node sandbox/protocol-v2/dispatch.js \
  --task /abs/path/task.md \
  --agent alpha \
  --base-url http://127.0.0.1:8901 \
  --model qwen38-27b-ternary-hiq \
  --workspace /tmp/v2run-alpha \
  --seed-mail /abs/path/seed-message.md
```

- `--base-url` — OpenAI-compatible root; `/v1/chat/completions` is appended
  automatically (with or without a trailing `/v1`).
- `--api-key-env ENVVAR` — optional; reads the key from that env var
  (default env `BIZAGENT_V2_API_KEY`); no Authorization header when unset.
- Sampling defaults to the verified ternary regime (temperature 0.7,
  max_tokens 4096); override with `--temperature` / `--max-tokens`, and pass
  nonstandard keys (e.g. `min_p`, `repetition_penalty`) as one JSON object via
  `--extra-body '{"min_p":0.05,"repetition_penalty":1.1}'`.
- `--seed-mail` (repeatable) copies a file into the agent's inbox before the
  run; or just copy files into `<workspace>/agents/<slug>/inbox/` yourself.

Result: stdout is exactly one JSON object —
`{status, stop_reason, agent, task, workspace, iterations, tool_calls,
mails_sent, nudges, elapsed_ms, done_summary[, error][, loop_command]}`.
`status` is `done` (exit 0), `stopped` (exit 2: `loop_guard`, `no_tool_loop`,
`max_iters`, `time_limit`), or `error` (exit 3). Progress goes to stderr.

## Workspace layout

```
<workspace>/
  v2                    the verbs script (fresh copy each run)
  DONE                  written by ./v2 done; ends the run
  agents/<slug>/inbox/  incoming mail (envelope filenames)
  agents/<slug>/read/   auto-archived after ./v2 read
  work/                 task scratch/output
```

## Task-file authoring

A task file is a short instruction sheet that `cat`s the include modules it
needs (see `tasks/example-task.md`). Keep modules tiny (`modules/mail.md` is
the whole mail interface). Keep paths short — long absolute paths were the
digit-corruption derail in the ternary harness.

## Harness integration notes (beakernet)

- One dispatch = one task run; launch the dispatcher per task with the same
  sampling regime as the i3 baseline batch and parse the result JSON.
- Grade the mail the same way as the live system: envelope filename shape
  (`<epoch-ms>--<from>--<to>--<topic>.md`), subject-first body, no YAML.
- The mock-model end-to-end test (`tests/test-sandbox-v2.sh`) demonstrates the
  full loop (read → work → send → done) and the guard/retry paths without a
  GPU; point the same commands at the beakernet endpoint for the real batch.
