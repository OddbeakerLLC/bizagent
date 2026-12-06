# Spec: Multi-Agent Chat Rooms (Chair + Hand-Raise Protocol)

Status: adopted; Tier 2 implemented 2026-12-05 (commit `82f2a77`) — room state + kind tables in `control-plane/lib/rooms.js`, `to: room` fan-out routing in `control-plane/lib/mail.js`, API routes `PUT /api/conversations/:id/room` and `POST /api/conversations/:id/room/close`, tests `tests/test-rooms.sh`. Not built: console room UI, CP-enforced round/deadline timers, Tier 3.
Owner: `bizagent` (upstream framework work — rooms and turn-taking are control-plane changes).
Origin: operator discussion 2026-12-05, this chat (`2026-12-04-nothing-in-particular-4d1265`).
Related: `docs/2026-12-04-office-manager-design.md` (chief-of-staff preset — the org-chart use case).

## 1. Problem

Today BizAgent's conversation model is strictly pairwise: operator↔hub, hub↔agent, one summary back per mail id. There is no way for three or more agents (or agents + the operator) to work one problem together in a shared thread. Grokbot ships "chat rooms" where multiple agents converse; we want the same capability with the governance we've learned the hard way — otherwise a room of agents degenerates into a politeness loop (the "shout-fest" / sycophancy problem).

The design goal is **results, not rapport**: a room exists to solve the problem at its center, and ends when the problem is solved or proven unsolvable with what's in the room.

## 2. Core concepts

- **Room** — a conversation with N participants (agents and optionally the operator) bound to it. Implementation-wise: a conversation whose fan-out is N instead of 1. The CP fans every floor message to all participants.
- **Chair** — the single moderator. Holds the gavel: grants the floor, ranks hand-raises, rules on relevance, declares the room concluded. In BizAgent product chats the PTL is the chair; in an org-chart room the chief of staff is the chair. The chair may be the hub itself or a designated agent.
- **Participant** — any bound agent (or the operator). Participants never address the room directly; they request the floor.
- **Purpose line** — one sentence, declared in the room's kickoff message, stating the problem at the center. Every contribution must attach to it.
- **Charter** — the standing rules every participant sees before their first reply (§7).

## 3. Message kinds (new mail kinds)

All room traffic is mail with a `room:` header (the conversation id) plus a `kind:`. Proposed kinds:

| Kind | From → To | Payload |
|---|---|---|
| `room-open` | chair → all | Purpose line, participant list, charter, deadline/round budget if any |
| `hand-raise` | participant → chair | **One-line summary of the intended contribution** + optional `kind: fact / constraint / option / decision / objection` tag |
| `floor-grant` | chair → participant | Grants the floor; the named participant's next message goes to the room |
| `floor-speech` | granted participant → all | The actual contribution (only legal after a floor-grant) |
| `ruling` | chair → all | Short: why the floor went where it did, what's still missing, round status |
| `motion-conclude` | participant → chair | "I believe the problem is solved (or unsolvable); move to close" |
| `room-close` | chair → all | Outcome artifact pointer + one-paragraph synthesis; room is read-only after this |
| `room-summary` | chair → hub | The single agent→hub summary (existing one-summary rule applies to the room as a unit) |

The hand-raise payload is the key design choice: the chair ranks raises by **relevance and novelty, not FIFO**. "I agree with Bob" loses to "I have the missing API spec" every time. Agents with nothing new to add never get the floor — this is the structural defense against the sycophancy loop.

## 4. Turn policy

1. Chair posts `room-open` with the purpose line.
2. Participants respond with `hand-raise` (payload = intended contribution).
3. Chair ranks raises: novelty > fact-bearing > objection > agreement. Grants one floor per round (or batches 2–3 complementary raises into one round when they don't conflict).
4. Granted participant posts `floor-speech`. Others may raise hands again.
5. Chair posts a `ruling` when a round ends: what was established, what's still open.
6. Loop until termination (§5).

Operator participation: the operator may speak out of turn (their messages fan out directly, no hand-raise needed) — the chair treats operator input as a constraint, not an opinion to be debated.

## 5. Termination rules

A room ends when any of:

- **Solved:** the deliverable/decision exists. Chair posts `room-close` with a pointer to the artifact (doc, decision, mail to an owning agent).
- **Exhausted:** a full round of hand-raises produces no new information (all payloads are agreement or restatement). Chair closes.
- **Motion:** a participant files `motion-conclude`; chair seconds it and closes, or rules it premature with a stated reason.
- **Budget:** round budget or wall-clock deadline (set at `room-open`) is hit.

Either outcome — solved or proven-unsolvable — is success. An open-ended room that keeps breathing is failure. Closed rooms are archived like normal mail; the synthesis is the artifact.

## 6. Governance rules (non-negotiable)

- **Chair moderates or contributes, not both.** Same reason the PTL doesn't do product work: a chair with opinions favors them. If the chair must contribute a fact, it does so via a ruling ("the missing fact is X"), clearly marked, not as a peer opinion.
- **Contribution test, not consensus test.** A message earns its place by adding a fact, a constraint, an option, or a decision. "Sounds good" is noise.
- **Disagreement is fuel.** Two agents arguing from different constraints is the fastest route to a good answer — but the argument ends when the chair calls it, not when everyone tires.
- **No side channels.** Participants don't DM each other around the room; everything relevant happens on the floor where everyone sees it.
- **One summary per room.** The chair files the single agent→hub summary; participants don't duplicate it.

## 7. The charter (pasted into every `room-open`)

> You are in a results room. The purpose of this room is: **\<purpose line\>**. The goal is to solve that problem — not to be agreeable, not to keep the conversation alive. Every message must contribute a fact, a constraint, an option, or a decision; agreement without content is noise. Request the floor with a one-line summary of what you'll add. The chair decides who speaks and when the room is done. When the problem is solved or proven unsolvable, the room closes — both outcomes are success.

## 8. Mapping onto existing machinery

Deliberately minimal new machinery. Three tiers:

**Tier 1 — convention only (no code):** a room is a normal conversation where the hub plays chair and manually fans messages. Works today for 2–3 participants at small scale. Good enough to validate the protocol before building anything.

**Tier 2 — small CP change (the real v1):**

- Conversations gain a participant list (N agents bound, not 1).
- CP fans `floor-speech` and `ruling` to all participants.
- New mail kinds accepted by the router (table in §3).
- Room archive + synthesis doc lands in `docs/` like any library doc.

**Tier 3 — org-chart rooms (the bigger idea):** registry entries that point at **roles** (chief of staff, sales rep, bookkeeper) instead of project repos. Structurally identical to PTL + product agents — same mail routing, same journals — just a different ontology of what an "agent" is. This is where the chief-of-staff template (`2026-12-04-office-manager-design.md`) and rooms meet: the chief of staff chairs rooms of role-agents. Separate spec follow-up; listed here so the room protocol doesn't preclude it.

## 9. What this spec asks of the `bizagent` agent

1. Review §3 message kinds against the existing mail-kind machinery; adjust names/fields to fit the router's conventions.
2. Implement Tier 2 (participant lists + fan-out + kinds).
3. Ship the charter text (§7) as a constant/template the CP injects into `room-open`.
4. Do **not** build Tier 3 yet — role-based registry needs its own design pass with the operator.

## 10. Open questions for the operator

- Should the operator be able to *override* a chair ruling mid-room, or only dissolve the room? (Suggest: override = chair re-ranks; dissolve = close.)
- Round budget defaults: rounds, wall-clock, or both? (Suggest: both, with generous defaults — 8 rounds / 24h — overridable at `room-open`.)
- Should closed-room syntheses auto-promote to playbook candidates when they solve a repeatable problem? (Suggest: yes, via the existing playbook promotion rule — proven, non-secret, one-problem.)
