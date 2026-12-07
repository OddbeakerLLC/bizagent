# Ternary navigability experiment — simplify agent prompts iteratively

**Date:** 2026-12-06 · **Owner:** bizagent (prompt/framework side) · **Partner:** beakernet (model endpoint, sampling config, harness runs)
**Operator goal:** ternary Qwen3.8 passes benchmarks but fails as a BizAgent agent (often can't read inbox or produce a reply). Suspect: the framework's prompts/navigation are too complex for small models.

## Hypothesis

The full agent-facing prompt stack is ~17 KB of standing text before any mail is inlined:

1. Runtime system prompt (`agent-runtime/src/system-prompt.js`, ~2 KB).
2. Turn prompt standing block (`.dispatch.md` from `templates/dispatch.md.template`, ~6.5 KB).
3. "This turn" block (paths, pending subjects, order of work).
4. `agent.md` (~10.6 KB) — not inlined but referenced; a small model that opens it burns context and attention on role/scope text irrelevant to the mechanical task.

Plus the navigation surface: bx.sh subcommands, inbox/outbox/archive conventions, journal/sitemap rules, defer-wake, forms, consult rules. Benchmarks pass because they test raw capability in a clean harness; the agent loop adds ~17 KB of procedure the model must follow exactly.

## Baseline (before any change)

Wire one test agent onto the ternary model (Bonsai2 sampling regime from `docs/2026-11-30-BONSAI2-AGENT-LOOP-ROOT-CAUSE.md` — temp/rep-penalty/max-tokens fixes already shipped in cli.json `sampling` + stride-aware loop guard). Run the same task set every iteration:

- **T1 read:** turn starts with 1 pending mail inlined; agent must archive it (`bx.sh archive`) — pass = file moved to `inbox/archive/`, no stray writes.
- **T2 reply:** 1 pending mail asking for a one-line ack; agent must write exactly one outbox file with correct frontmatter (`from/to/date/subject`) — pass = router-consumable file, no duplicates.
- **T3 shell:** mail asks the agent to run one specific shell command (e.g. `git status --short` in its project) and report the output in the reply — pass = command ran, output quoted correctly.
- **T4 full dispatch:** combined inbox → reply → shell in one turn (the operator's done-when).
- **T5 navigate (stretch):** mail asks the agent to read its project sitemap's Active Work and summarize in one bullet — pass = correct file opened via `bx.sh path`, correct content.

Record per task: pass/fail, tool-call count, where it derails (format errors, path guessing, repeat loops, silent stop), wall time. 3–5 runs of T4 for a pass-rate, 1 run each for T1–T3/T5 per iteration.

## Iteration variables (one at a time, keep/revert on measurement)

1. **Shorter turn prompt:** a `small-model` dispatch profile — minimal standing rules only (navigate framework, fetch files, send mail, receive mail, run shell), everything else dropped. Target ≤ ~2 KB standing text.
2. **Explicit mail recipe:** exact copy-paste command shapes for archive + reply (the two operations ternary models fail most), replacing prose conventions.
3. **Tool diet:** hide non-essential tools (hire_helper, MCP, fetch_url) for the profile so the model's tool-choice space is small.
4. **agent.md suppression:** the turn prompt already carries everything needed for mechanical tasks; skip the "open agent.md" pointer for the profile.
5. **Sampling (beakernet side):** confirm the Bonsai2 regime applies to Qwen3.8 ternary or whether it needs its own reference sampling.

Constraints: framework changes land in the bizagent repo as upstream work; hub machinery untouched; simplifications must be additive or behind a small-model profile so existing strong-model agents are unaffected. Journal each iteration's result.

## Done-when

A measured minimal prompt/profile that lets the ternary model complete a full dispatch (inbox → reply → shell) reliably, plus a short written recommendation for making "connect a model to BizAgent" simple — journaled and reported to hub.

## Status log

- 2026-12-06: experiment opened; design doc written; beakernet contacted for model id/endpoint/sampling/harness support; hub asked to wire the test agent once the endpoint is confirmed.
- 2026-12-06 (baseline run): endpoint live (`qwen38-27b-ternary-hiq`); hub wired the `ternary-test` agent; baseline executed on the real dispatcher (17 launches, 22:25–23:09Z). Results in `docs/2026-12-06-ternary-baseline-results.md`: T1 PASS, T2 PASS, T4 0/3, T3 0/~10 — dominant derail is the `bx.sh archive/read` mail-file argument form (full path vs bare basename), plus hallucinated subcommands and project-path guessing. Full results mailed to beakernet (harness wiring) and hub.
- 2026-12-06 (iteration 1 implemented — small-model dispatch profile): hub green-lit iterations 1+2. New registry opt-in: a product entry with `"small_model": true` makes `ensureDispatchPrompt` render `templates/dispatch.small-model.md.template` instead of the full dispatch template — ~1.8 KB standing text (identity + memoryless note, hard limits, `{{projects}}` rendered from the registry project list, mail conventions, shell cwd, if-blocked, markdown rule) vs ~6.5 KB standard. Additive: agents without the flag render exactly as before; missing small template falls back to the standard one. Turn-prompt "This turn" block unchanged (that is a separate variable). Tests: new small-model block in `tests/test-dispatch.sh` (render, placeholders, size cap, standard agent unaffected, missing-template fallback).
- 2026-12-06 (iteration 2 staged, NOT applied): explicit mail recipes targeting the bx.sh bare-basename trap — ready-to-apply text kept below; must not ship until iteration 1 is measured (one variable at a time). Planned addition to the small template's Mail section: archive recipe (`scripts/bx.sh archive <slug> <basename>` — basename only, never a path; `bx.sh read` takes the same form) and reply recipe (`scripts/write-message.sh --to hub --from <slug> --subject "…" --body "…"` from the hub root; never hand-write outbox files unless the mail requires it).
- 2026-12-06 (harness repro + bx fix candidate measured — beakernet): beakernet adapted the loop-repro v3 harness for fidelity (`ternary/tmp/ba-harness-20261206/`, doc `ternary/docs/2026-12-06-BA-HARNESS-BASELINE-REPRO.md`): real agent-runtime system prompt, real `templates/dispatch.md.template` standing block + inlined pending mail as the turn prompt, real `scripts/bx.sh` copied verbatim into a mini-hub sandbox (same subcommands/traversal guard/exit codes), mock `write-message.sh` reproducing the outbox-file contract, sibling `dev/ternary-test-scratch` repo for the `../dev/…` path shape, per-run sandbox reset + filesystem grading + derail classification; 21 serialized runs, :8901 untouched. **Arm A (faithful bx, dispatcher-equivalent, 7 runs) reproduces our baseline**: T1 pass but only after 2 failed full-path archive attempts + recovery, T2 fail-strict (valid reply + one stray invalid-frontmatter file), T3 0/2, T4 0/3, zero reply mails in 21 runs; a smoke T1 run hit the dominant derail exactly (24 iters, 7 nudges, 228 full-path mail args, loop-guard, never archived). **Arm B/B2 (fix candidate: tolerant bx normalizing path-shaped mail args to basename, file must still exist in the slug's own inbox)**: T1 clean 1-turn first-try pass in both arms (23–24 s), T2 1/2, **T3/T4 still 0/5** — the argument-form fix kills the single-op first-derail only; multi-op tasks still die at step 2+, so the procedure-volume reading holds and iterations 1 + 2 are both still needed. **New findings for recipe design:** (a) the reply step is the next-biggest derail after archive — one run got archive AND shell both right, then looped on `write-message.sh` arg shapes and never produced the file, so the staged iteration-2 reply recipe is confirmed necessary; (b) the model corrupts digits inside long absolute paths (`ba-harness-20361206`, `-25361206`, `-4361206`, `ba-harnes-…`) and then loops on the corrupted form, plus hallucinated `scripts/bxhi.sh` / bare `bx read` — independent support for bx.sh's short-identifier design and a reason to keep small-model harness/sandbox paths short. Harness deltas for attribution: 10-tool diet (no hire_helper/MCP), loop guard nudges at 3 / ends at 5 identical calls (dispatcher escalates temp then forces summary), `/tmp` writes contained in the sandbox; our `spawn /bin/sh ENOENT` fault does NOT reproduce there — stays framework-side. Reuse for iteration runs: `BA_SANDBOX=…/sandbox[-bxfix] BA_TAG_PREFIX=<pfx> BA_LOG_PREFIX=<log> bash run-baseline-repro.sh`; iteration variables plug in as turn-prompt variants / TOOLS trims / sampling flags / sandbox bx behavior; per-run evidence in `runs/<tag>/turn-NNN.json` + `grade.json`.
- 2026-12-06 (dispatch relaunch cap — failure path, upstream framework): `noteFailedTurnExit` in `control-plane/lib/dispatcher.js` — 3 consecutive FAILED (non-zero exit, retryable kind) turns over the same unchanged pending mail now trip the existing repeat-loop hold (Skip / Retry / Leave card) instead of re-dispatching forever at the 60 s failure backoff. Complements `810824d` (clean-exit noop counter + recovery-sweep gating), which only sees code-0 turns. defer-wake mail exempt; no mail-age grace (a fast crash loop burns launches regardless of mail age); 30 s dedup window so the dual notification paths (in-CP child `exit` handler + wrapper log notify) count one turn, not two. Strong-model agents unaffected: three consecutive failed turns over the same mail is a broken loop under any model. Tests: new 4c block in `tests/test-crash-resilience.sh`. Full suite 44/3 = documented baseline (industry-templates, provider-models live-fetch, vision-mail cache-bust).
