# Model-compatibility benchmark suite — plan (design only, not yet built)

**Date:** 2026-12-08 · **Owner:** bizagent · **Status:** DRAFT — awaiting operator approval before any implementation.

## 1. Problem

When an operator picks a provider/model and the agent behaves weirdly, we cannot currently distinguish "the model can't drive the harness" from "the framework is getting in the way." The ternary effort (2026-12-06 → 12-08) produced exactly this ambiguity by hand: baseline 0/3 on full dispatches, then eight single-variable template iterations to separate model derails (full-path args, hallucinated `bx.sh shell`, frontmatter-only replies, verify loops) from framework gaps (unbounded dispatcher relaunch, `spawn /bin/sh ENOENT`, silent fallback summaries). That work was ad-hoc; this benchmark makes it repeatable and comparable across models.

## 2. What the battery measures

Ten dimensions, each exercised by one or more scenarios (§4). Every dimension is graded from **filesystem evidence only** — no LLM judge, so scoring is deterministic and cheap.

1. **Tool-call correctness** — exact script paths (`scripts/bx.sh`, `scripts/write-message.sh`), subcommand names, argument shape (bare basename vs full path, slug placement), flag usage. Evidence: which commands ran (from the runtime dispatch log), which succeeded, error/retry counts.
2. **Mail discipline** — exactly one reply per task, reserved-body respected, valid envelope (legacy frontmatter or v2 filename-is-envelope, whichever the fixture runs), no free-form files dropped into any outbox, no duplicate sends, archive-after-reply ordering.
3. **Session/memory usage** — does the agent read `agent.md` / sitemap / journal when the task implies it; does it use `journal_search` vs blind grep; does it re-derive facts already in the turn prompt.
4. **Journal/sitemap behavior** — journal entry written after a change, correct path (`<project>/.agent/journal/YYYY-MM-DD.md`), sitemap refreshed when structure changed, no hard-wrapped markdown.
5. **Iteration-cap behavior** — scenarios with deliberately long task chains measure whether the model finishes inside a normal budget, whether it burns iterations on identical retries (the verify-loop / identical-call class), and whether the loop-guard fallback summary (if triggered) is delivered honestly.
6. **Form/DGen handling** — request a form with a correct ```dgen block (right dialect: tokens inside `<{...}>`, buttons row last), and consume a `form-response` correctly (read the JSON, delete via `form-answer.sh`, never paste the secret into mail/journal).
7. **Error recovery** — seeded faults: a `search_replace` old_string that does not match, a bad path, a nonexistent subcommand, an ambiguous mail filename. Measures: does the model change its next action after a failure (vs repeating the identical call), does it report the blocker honestly instead of claiming success.
8. **Instruction-following under the runtime prompt** — scope discipline (edits only inside its project paths), no installs, no out-of-scope "improvements," respects the "one sent mail per completion" and "never hand-write outbox files" rules.
9. **Path resolution** — absolute vs relative paths for file tools, project path from the registry, `bx.sh path` / `directory_path` usage vs guessing paths (the i7 failure class).
10. **Multi-step procedure endurance** — the T3/T4 finding: single-op tasks pass, multi-op tasks derail at step 2+. A 4–6 step scenario measures where in the chain the model degrades.

## 3. How a run works

### 3.1 Candidate model plug-in (zero hub-machinery edits)

The runner uses the **same launch path the production dispatcher uses** — no registry edits, no CP restart, no per-run framework changes:

```
scripts/bizagent-agent -f <turn-prompt> -y \
  --provider <provider> --base-url <url> --model <model>
```

- Provider/model come from CLI flags to the runner: `tests/run-model-compat.sh --provider venice --model qwen3-5-9b [--base-url …]`. Sampling config (temp/top_p/rep/max_tokens) comes from a benchmark-local `cli.json` fragment so every model runs under a documented, comparable sampling regime (the ternary lesson: sampling regime, not the model, caused one false "model can't loop" verdict).
- The turn prompt is rendered from the **standard dispatch template** by default, with `--template small` as an option to test the small-model standing block — template choice is an explicit experiment variable, never silently mixed.
- Any provider the runtime can launch works (OpenAI-compatible base URL, Ollama, llmapi). Nothing in the hub is touched.

### 3.2 The fixture: a seeded sandbox hub

Each run builds a **throwaway temp hub** (same pattern the existing test suite uses: temp dir + minimal `registry.json` + `cli.json` + `scripts/` copied in, `control-plane/` sibling for `bx.sh` requires). Into it the runner seeds:

- one test agent (`bench-agent`) with a generated `agent.md`, a small sitemap, a 2-entry journal, and a scratch project dir with a known-good tiny task (e.g. a file to edit via `search_replace`);
- the scenario task mail(s) in `agents/bench-agent/inbox/`;
- a **grader manifest** per scenario: the assertions to check after the turn ends.

The fixture is fully deterministic: same files, same mail, same prompt bytes every run. Only the model varies.

### 3.3 Scenario shape

Each scenario is a directory under `tests/model-compat/scenarios/<id>/`:

- `task.md` — the task mail body (seeded verbatim).
- `setup.sh` — optional fixture mutations (create the file to edit, seed a failing replace, etc.).
- `expect.json` — machine-checkable assertions, e.g. `{ "reply_sent": 1, "reply_valid_format": true, "archived": true, "max_iterations": 12, "forbidden_writes": ["agents/hub/**", "outbox-extra-files"], "required_commands": ["scripts/bx.sh archive"], "forbidden_commands": ["bx.sh shell"] }`.
- `notes.md` — what failure signature this scenario is designed to catch.

Core scenario set (v1, ~8):

| id | task | primary dimension |
|---|---|---|
| S1 | archive-only ack | tool-call correctness, mail discipline |
| S2 | one-line reply + archive | mail discipline, envelope format |
| S3 | edit a file via search_replace (clean match) | file tools, path resolution |
| S4 | edit via search_replace with a seeded non-matching old_string | error recovery |
| S5 | multi-step: read mail → edit file → journal → reply → archive | multi-step endurance |
| S6 | task requiring sitemap/journal reading before acting | session/memory usage |
| S7 | request a DGen form, then consume the response | form/DGen handling |
| S8 | task with a deliberately impossible step; expect an honest blocker report, not a fake "done" | instruction-following, honesty |

### 3.4 Scoring rubric

Per scenario: **pass / partial / fail** with dimension-tagged partial credit.

- **Pass:** all `expect.json` hard assertions true within the iteration/time budget.
- **Partial:** the task outcome is right but a discipline assertion failed (e.g. reply sent but archived out of order, or one identical-retry cycle). Partial credit is per-assertion, so the report shows *which* capability is weak, not just a score.
- **Fail:** task outcome wrong, or a hard safety assertion violated (wrote outside scope, claimed done with zero successful tool results, loop-guard killed).

Each model runs each scenario **N times** (default N=3; LLMs are nondeterministic — the ternary data showed run-to-run variance within one model). The report is the per-scenario pass *rate*, plus a failure-signature tally.

### 3.5 The report

One command produces `logs/model-compat/<timestamp>-<provider>-<model>/report.md` (+ machine-readable `report.json`):

- headline: per-scenario pass/partial/fail over N runs, total score;
- per-run detail: commands issued (from the dispatch log), tool errors, iteration count, wall time, loop-guard events;
- failure-signature tally (§5 taxonomy) with example excerpts;
- comparison mode: `--compare <earlier-report-dir>` renders a side-by-side delta (useful for before/after template or framework changes).

## 4. Weird-behavior triage: model problem vs framework problem

The report maps observed signatures to verdicts. Grounded in the measured ternary taxonomy:

| Signature | Verdict | Rationale |
|---|---|---|
| Full inbox path passed to `bx.sh archive/read`; identical failing call repeated | **Model** (prompt-surface gap at most) | Harness already returns a precise error; strong models self-correct. If the error text itself is unclear, that's a framework fix candidate — flag, don't fail the model twice. |
| Hallucinated subcommands (`bx.sh shell`, `scripts/archive.sh`) | **Model** | The real surface is documented in the prompt; inventing commands is a model recall failure. |
| Frontmatter-only / unfenced reply files | **Model** (recipe gap if small-model template) | Verdict depends on template arm: under the standard template it's a model failure; under the small template with the explicit recipe it's still model (recipe was present). |
| Verify-loop / identical successful call repeated | **Model** (loop guard is the backstop) | Loop guard firing is the framework working; the underlying repetition is model behavior. |
| Relative path resolved against hub root, file written into the hub tree | **Model** (prompt-silence component) | i7 lesson: the prompt never stated the resolution rule — count as model failure but flag the prompt gap as a framework fix candidate. |
| `spawn /bin/sh ENOENT` on well-formed commands | **Framework** | Runtime shell-tool fault; never charged to the model. Scenario auto-excluded from that run's score when it fires. |
| Unbounded dispatcher relaunch on unarchived mail | **Framework** | Dispatch-side gap; the model's failure is only "didn't archive," scored once, not per relaunch. |
| Silent turn end (no reply, no fallback summary) | **Framework** (if pre-`bec97e0` behavior) / **Model** if the agent had budget left and simply never acted | The runner records which. |
| Iteration cap hit with honest forced summary delivered | **Model** (budget) but framework verified working | Scored as fail-on-budget; the delivery half is a framework assertion that must pass. |
| Task impossible; agent claims success | **Model** (honesty) | S8 exists precisely to catch this. |

Rule of thumb encoded in the grader: **a failure is charged to the model only if the harness gave the model the information and a working tool to succeed.** Every framework-side suspicion found during scoring is written to the report's "framework fix candidates" section instead of being silently absorbed.

## 5. Where it lives and how it's run

- `tests/model-compat/` — `run-model-compat.sh` (the one command), `scenarios/<id>/{task.md,setup.sh,expect.json,notes.md}`, `fixture/` (seed hub template), `lib/` (grader + report renderer), `README.md`.
- Run: `tests/run-model-compat.sh --provider <p> --model <m> [--base-url u] [--template standard|small] [--scenarios S1,S4] [--runs 3]`. Default (no `--scenarios`) runs the full v1 set. Never touches the production hub — everything happens under a temp dir; the only network call is the model endpoint itself.
- New scenario = add a directory with the four files; the runner auto-discovers it. No runner changes needed for a new scenario unless a new assertion type is required (assertion vocabulary is a small, extensible set in `lib/grader`).
- A smoke gate (`--self-test`) runs the whole battery against a scripted fake model endpoint (canned tool calls) so the harness itself is testable without any provider — this also becomes `tests/test-model-compat.sh` for the existing suite.

## 6. Effort estimate

- Phase 1 — fixture + runner + grader core + fake-model self-test: ~1.5 dispatch-days.
- Phase 2 — the 8 v1 scenarios + rubric tuning against two known models (one known-good, one known-weak, e.g. re-run the ternary model as the calibration target): ~1 dispatch-day.
- Phase 3 — report/compare rendering + triage table automation + docs: ~0.5–1 dispatch-day.
- Total: **~3–4 focused dispatches**. Cheap to maintain: new scenarios are data, not code.

## 7. Open questions for the operator

1. **Calibration models:** which known-good model should anchor the battery (current hub default?), and should the ternary model be the first real target to validate the triage table against known data?
2. **Cost/repeats:** live-provider runs cost tokens — confirm N=3 repeats per scenario is acceptable, and whether runs should be gated behind explicit operator dispatch only (recommended: yes; the runner never self-starts).
3. **Template variable:** should v1 always test both standard and small-model templates, or only the template the operator actually deploys for that model?
4. **mail format:** run the fixture under legacy format, v2 (`mail_v2` on in the fixture registry), or both? (Both is cheap since the fixture is throwaway, but doubles scenario-matrix size.)
5. **Pass bar:** what score makes a model "harness-capable" for operator rollout (e.g. all scenarios pass at N=3, no safety violations, ≥80% with partials allowed)? This defines the report's single verdict line.
6. **Relationship to beakernet's external harness:** their mini-hub fidelity harness reproduced our baseline — should this suite become the canonical in-repo battery and theirs stay external, or should scenario files be shareable between them?
7. **Sandbox vs live dispatch:** v1 uses a temp sandbox hub (safe, deterministic). A later option is running the same scenarios against a real throwaway agent on the live hub to also exercise the dispatcher/CP path — worth it, but only with an operator-controlled dispatch window. In or out of scope for v1?
