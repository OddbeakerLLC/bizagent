# Spec: Operator Style Card — personality adaptation without fine-tuning

**Status:** Draft v2 — LOCAL-ONLY revision (2026-12-30), pending CR review
**Date:** 2026-12-29 (v1) / 2026-12-30 (v2: distillation restricted to locally hosted models)
**Author:** PTL (hub), at operator request; v2 revisions per operator decision 2026-12-30
**Related:** fine-tune transcript converter (commit `d160986`), `WEEKLY.md` refresh pattern, knowledge stack

## 1. Problem

Agents in a hub develop an implicit sense of the operator's preferences (tone, verbosity, formatting, how tasks get decomposed) but only within a session — session memory is CP-owned and compacted, so the adaptation evaporates. **Scope: PTL only.** PTL is the only agent that interacts with the operator directly; product agents talk to PTL, not to the operator, so operator-style adaptation is meaningless for them. Fine-tuning could capture this behavior in weights, but that requires a training loop, GPUs, and risks baking stale facts into the model. We want the *behavioral* half of fine-tuning — style, format, decomposition habits — captured as **context**, not weights, and applied automatically over time.

## 2. Goal

A periodic distillation job that reads recent **PTL** session transcripts and maintains a short, operator-reviewable markdown **style card** describing how the operator likes PTL to behave. The card is injected into **PTL's** runtime prompt every turn (no other agent gets one). No training, no GPUs. **In v1 the distillation pass runs exclusively against locally hosted models** (see §4.2 and §6): under that setting, nothing leaves the machine.

## 3. Non-goals

- No training loop, no LoRA, no GPU orchestration, no scheduler beyond the existing nightly/weekly pattern.
- No upload or telemetry of any kind. All processing is local **in v1** — cloud-model distillation is explicitly out of scope (§9).
- Does not replace the fine-tune JSONL converter (`d160986`); it reuses its extraction/scrubbing logic and composes with it (style card = cheap always-on layer; LoRA = later, optional).
- Does not capture *facts* — facts stay in the knowledge stack and RAG. Fine-tuned/stale facts hallucinate confidently; style does not go stale.

## 4. Design

### 4.1 The style card

One markdown file, for PTL (the hub agent) only:

```text
knowledge-stack/style-card/ptl.md
```

Contents, kept under ~500 words total (prompt-token budget):

- **Voice & tone** — how the operator opens conversations, formality level, humor tolerance.
- **Format habits** — reply length, bullets vs. prose, code-block conventions, table usage.
- **Decomposition style** — how the operator likes tasks broken down, how much status detail they want, when to ask vs. proceed.
- **Pet peeves** — things the operator has corrected ("stop hedging", "don't restate the task").
- **Exemplars** — 3–5 short verbatim snippets of replies the operator responded well to, rotated by recency. Models imitate examples more strongly than instructions; this does much of the heavy lifting.

### 4.2 Distillation job

A new script, e.g. `scripts/style-card.sh` (or a subcommand of the existing fine-tune tooling), that:

1. Reads recent **PTL** session transcripts from `.bizagent/sessions/` (the hub agent's sessions only — product-agent sessions are out of scope).
2. Reuses the converter's **secret scrubbing** (private-key blocks, `password:` assignments, long hex blobs → `[REDACTED]`) — **mandatory and unconditional**: scrubbing runs on every pass regardless of which model processes the transcript, local or (future) cloud. It is not a per-model option and cannot be disabled.
3. Sends the scrubbed exchanges to a **locally hosted model only** (v1 default-deny allowlist, below) with a distillation prompt: "Given these exchanges, update this style card. Output only the changed card as a diff."
4. **Logs the distillation pass** (auditable): each run appends a line to a local audit log (e.g. `logs/style-card-distill.jsonl`) recording timestamp, the model identifier that performed the pass (provider + model name, e.g. `ollama:llama3.1:8b`), the session date range consumed, and whether the run produced a proposed diff. This holds even though the model is local, so any later review can answer "which model saw which transcripts."
5. Writes the proposed card as a **diff**, not a silent overwrite (see §4.4).

**Model allowlist (default-deny).** Distillation may target only locally hosted models — e.g. Ollama endpoints on the local machine. The allowlist is empty by default; a run with no allowed model configured refuses with a clear error. Cloud providers (OpenAI, Anthropic, Google, xAI, OpenRouter) and **Venice private models are explicitly excluded in v1** — the operator wants to think through the cloud data-flow/trust question before any third-party model is allowed to see transcripts. There is no setting that re-enables them in v1; see §9 for the future path.

Modes:

- `--dry-run` — report what would change, write nothing.
- Default — produce a proposed diff for review.
- `--apply` — apply a reviewed diff (used by the review gate, §4.4).

### 4.3 Injection

The runtime-prompt builder (control-plane prompt derivation) appends the card, if present and non-empty, to **PTL's runtime prompt only** (product agents' prompts are unchanged), under a clearly-labeled section (e.g. `## Operator style (learned)`), placed after the standing system prompt and before on-demand references. Budget guard: if the card exceeds ~500 words, the injector truncates with a warning rather than silently bloating every turn.

### 4.4 Review gate (drift mitigation)

The distiller can overfit to a bad week and amplify it. Therefore:

- Proposed changes land as a diff the operator approves — same pattern as playbook promotion. Never silent self-rewrite.
- A `form-request` or a pending-review mail to the operator presents the diff; on approval the card is updated and the change is journaled.
- Exemplars rotate by recency with a hard cap (5), so old bad examples age out.

### 4.5 Preference rules

Explicit corrections are the highest-signal input. When the operator corrects an agent ("shorter", "always show the diff first"), the agent (or the distiller scanning for correction patterns) appends a one-line rule to the card's **Pet peeves / rules** section. One explicit correction outweighs a hundred inferred ones; rules are additive and only removed by operator review.

### 4.6 Schedule

Slot into the existing nightly/weekly housekeeping pattern (`NIGHTLY.md` / `WEEKLY.md`) as another distillation pass — no new scheduler. Default: weekly, gated by a settings flag.

## 5. Settings

```json
"style_card": {
  "enabled": false,            // default off; opt-in per hub
  "max_words": 500,
  "max_exemplars": 5,
  "review_required": true,     // diffs require operator approval before apply
  "allowed_models": [],        // default-deny; local models only, e.g. ["ollama:llama3.1:8b"]. Cloud/Venice entries are rejected at parse time in v1.
  "audit_log": "logs/style-card-distill.jsonl"
}
```

## 6. Security & privacy

- Secret scrubbing from the fine-tune converter is reused verbatim and is **always on** for this path — mandatory for every distillation pass, regardless of model, with no override.
- **Model restriction:** v1 runs distillation only against locally hosted models from the default-deny allowlist (§4.2). No cloud provider and no Venice private model may process transcripts in v1.
- **Auditability:** every distillation pass is logged with the model that performed it (§4.2 step 4), so the set of models that have seen transcripts is always reconstructible.
- **Honest privacy claim:** "nothing leaves the machine" is true **only under the v1 local-only setting** — transcripts go to a locally hosted model and nowhere else. It is a property of the configuration, not of the feature: if cloud-model support is ever enabled (§9), transcript content necessarily leaves the machine to that provider, and the privacy claim must be restated accordingly. This spec does not claim privacy for any configuration it does not ship.
- Output files mode `0600` under `knowledge-stack/style-card/`.
- The card itself is operator-readable markdown — reviewable by construction.

## 7. Acceptance criteria

1. With `style_card.enabled: false` (default), behavior is byte-identical to today.
2. With it enabled, a weekly run produces a proposed diff; nothing changes without approval.
3. An approved card appears in the next turn's **PTL** runtime prompt under the labeled section, within the word budget; product-agent prompts are byte-identical with the feature on or off.
4. Secrets in source transcripts never appear in the card (scrubbing verified by test); scrubbing runs on every pass regardless of configured model.
5. `--dry-run` writes nothing.
6. Card content contains style/behavior only — the distillation prompt explicitly forbids capturing task facts, and a test asserts factual sentences are rejected.
7. **Allowlist enforcement:** with `allowed_models` empty (default), a distillation run refuses and changes nothing; a run naming a cloud or Venice model is rejected at config parse; only locally hosted models on the allowlist can execute.
8. **Audit log:** every executed pass appends a record containing timestamp, model identifier, session range, and outcome; a test asserts the record exists and names the model.

## 8. Open questions for the implementer

- Which locally hosted model to default to (size/quality trade-off on the hub machine); the allowlist makes this an operator choice rather than a code decision.
- Whether exemplars are stored inline in the card or as separate rotated files referenced by the card.

## 9. Extension point: cloud-model support (DEFERRED — do not implement)

**Status: deferred by operator decision 2026-12-30. Nothing in this section is implemented in v1.**

A future revision may allow distillation against cloud models, with **Venice private models as an explicit operator opt-in** (Venice's private-inference posture is the reason it would be considered first). Before that happens, the operator wants to think through the cloud data-flow/trust question: what transcript content would reach the provider, what the provider's retention/privacy posture is, whether scrubbing alone is a sufficient boundary, and how the honest privacy claim (§6) must be restated. When revisited, this section is where the design lands: an opt-in `allowed_models` entry format for cloud providers, a per-provider trust note the operator must acknowledge, an updated §6 privacy statement, and new acceptance criteria — gated behind an explicit operator action, never a silent settings change. Until then, the parser rejects any non-local allowlist entry (§4.2, criterion 7).
