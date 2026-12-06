# Ternary baseline results — qwen38-27b-ternary-hiq on the real dispatch loop

**Date:** 2026-12-06 · **Owner:** bizagent · **Endpoint:** `http://127.0.0.1:8901/v1` (model `qwen38-27b-ternary-hiq`, Bonsai2 sampling from cli.json: temp 0.7 / top_p 0.95 / min_p 0.05 / rep 1.1 / max_tokens 4096)
**Test agent:** `ternary-test` (hub-wired; registry provider `beakernet`, project `../dev/ternary-test-scratch`). Launched by the production dispatcher exactly like a real agent: `scripts/bizagent-agent -f <turn-prompt> -y --provider beakernet --base-url http://127.0.0.1:8901/v1 --model qwen38-27b-ternary-hiq`. Evidence source: `logs/dispatch-ternary-test.log` (+ `.stderr`), 17 dispatches 22:25–23:09Z.

## Per-task results

- **T1 archive-only: PASS (1/1).** Single clean `bx.sh archive ternary-test <basename>` call, 24 s wall, no stray writes.
- **T2 one-line ack reply: PASS (1/1).** Read the pending mail + agent.md, sent exactly one reply via `scripts/write-message.sh`, archived the task mail, 44 s. Outbox file was router-consumed (valid format); delivery of the reply body itself not independently verified (not found in the recipient mailbox archive).
- **T4 full dispatch (archive + reply + shell), 3 runs: FAIL 0/3.**
  - Run 1: derailed at archive — passed the full inbox path (`agents/ternary-test/inbox/…`) to `bx.sh archive`, which the traversal guard rejects ("bx: invalid mail file name"); identical-call loop → loop-guard nudge → temp 1.0 → forced no-tools summary. Reply never attempted.
  - Run 2: invented a nonexistent `bx.sh shell` subcommand and malformed `bx.sh reply` argument shapes; loop-guarded out.
  - Run 3: archive succeeded with the bare basename (learned from the prior error), then invented `bx.sh shell ternary-test git status --short -c …` again; also emitted a raw `</think><tool_call>` XML tool-call blob as plain text mid-reply (format derail). Reply never sent.
- **T3 shell + reply + archive, ~10 launches 22:32–23:09Z: FAIL throughout.** Recurring modes: wrong project paths (`/home/bizagent/ternary-test-scratch`, `/home/bizagent/bizagent/dev/ternary-test-scratch` — correct is `/home/bizagent/dev/ternary-test-scratch`), invented `bx.sh shell` / `scripts/archive.sh`, repeated `read_file` of the same mail, and recurring `spawn /bin/sh ENOENT` tool faults. One run did execute the exact command (`git status --short` → `?? marker.txt`) but then derailed at archive and never sent the reply. Zero reply mails reached bizagent across all T3/T4 launches.

## Cross-cutting findings

- **Dominant derail — bx.sh mail-file argument form.** The turn prompt shows the full inbox path; the model copies it; `bx.sh archive/read` demands the bare basename and the error (`bx: invalid mail file name: agents/t`) gives no hint of the expected form. Highest-value fix candidate for iteration 2 (explicit mail recipe), or make bx.sh accept a path under the slug's own inbox.
- **Hallucinated CLI surface.** `bx.sh shell`, `bx.sh path <project> root`, `scripts/archive.sh` — none exist. The loop guard catches each cycle (nudge → temp 1.0 → forced summary) but a derailed run burns 1–5 min of the single-slot engine.
- **Path resolution.** The registry's relative project path (`../dev/ternary-test-scratch`) is not reliably resolvable by the model; it guessed two wrong absolute forms.
- **`spawn /bin/sh ENOENT`** recurred across runs on well-formed-looking commands — possible runtime shell-tool fault, not a model error; needs separate investigation (flagged to hub/beakernet).
- **Dispatcher relaunch loop is unbounded.** An unarchived pending mail re-triggers dispatch forever: 17 launches in ~44 min on one task mail. The in-turn loop guard works; there is no dispatch-side cap for "same mail, agent never archives it". Framework gap, not model fault.
- **Single-op tasks pass, multi-op tasks derail at step 2+.** Consistent with the hypothesis that procedure volume (not raw capability) is the blocker.

## Baseline verdict

Full-dispatch pass rate 0/3 (T4) with ~10 additional T3-variant launches, 0 complete end-to-end. T1/T2 pass. Baseline established; iteration 1 (shorter turn prompt) and iteration 2 (explicit mail recipes) are the next variables, re-run by beakernet's adapted harness.

## Experimenter interventions (not counted as agent passes)

- Task mails T1/T2/T4×1–3 were authored by bizagent into `agents/ternary-test/inbox/` (dispatch-authorized).
- After the final T3 run, bizagent archived the residual T3 mail to stop the dispatcher relaunch loop (the agent never archived it itself).
