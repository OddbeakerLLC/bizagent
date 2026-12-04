# Design: Office-Manager preset for BizAgent

Status: draft for operator review (2026-12-04, hub dispatch). Not implemented.
Owner: bizagent (framework).

## What the operator asked for

A catch-all **personal chief-of-staff** agent they can dump anything on
("tomorrow I need to start working on X"), who then:

1. Reminds them — a daily "what should I be working on today" briefing.
2. Surfaces upcoming appointments.
3. Monitors their email.
4. Provides a single place to recall anything previously dumped.

This is not a business vertical (no clients, no revenue workflow) — it is a
personal productivity persona. The design question is how it maps onto the two
existing configuration layers.

## 1. Preset, persona/template, or both?

The framework has two independent layers:

- **Layer 1 — industry template** (`templates/industries/<slug>.json` +
  system-prompt dir + seed docs): instantiates agents, MCP servers, routines,
  guardrails on a fresh or existing hub via `install.sh --template` /
  `scripts/apply-template.sh`. A new vertical is a new JSON file, no code.
- **Layer 2 — business preset** (`templates/business-presets.json`): one
  first-run onboarding question ("what type of business is this?") that picks
  sensible defaults (agent roles, approval gates, features off).

**Recommendation: both (c), with the template doing the real work.**

- **(a) A `personal-assistant` business-preset entry** (slug `office-manager`,
  label "Personal office manager / chief of staff", aliases: assistant,
  chief-of-staff, personal, productivity). Cheap (a few JSON lines), and it is
  the only way the option appears in the first-run onboarding list. Defaults:
  `agent_roles: ["coordinator"]`, `approval_gates: ["outbound_message"]`,
  `features_off: ["client_messaging", "auto_publish"]` — a personal agent has
  no clients and must never send anything outward without approval.
- **(b) An `office-manager` industry template** (`templates/industries/office-manager.json`
  + `templates/industries/office-manager/` prompt + seed docs). This is where
  the actual behavior lives: one agent, its system prompt, its MCP connections,
  and its daily routines. The preset alone cannot express routines, MCP
  servers, or a system prompt.

Reasoning: the preset is the *discovery* surface (onboarding list), the
template is the *substance* (what actually gets configured). Shipping only the
preset would produce an option that configures nothing meaningful; shipping
only the template hides it from the onboarding question. Both layers are
purely additive data files — no framework code changes required for v1.

## 2. Core capabilities → existing machinery

| Capability | Existing machinery | New framework capability needed? |
|---|---|---|
| Daily "what should I work on today" briefing | `scripts/defer.sh` defer-wake: the agent schedules itself a daily wake, composes the briefing from pending mail + journal + capture file, mails it to the hub/operator chat | No — but see note on recurrence below |
| Upcoming appointments | `mcp-calendar` MCP server (already referenced by the accounting/law templates); agent reads the calendar each morning and flags anything inside the warning window | No |
| Monitored email | `mcp-email` MCP server (already referenced, optional in existing templates); agent polls at the daily wake + on demand, summarizes anything needing action | No (provider access is an operator question, see §4) |
| Capture anything ("dump anything on it") | v1 = **convention, not code**: a single append-only markdown file (e.g. `company/capture.md`, one bullet per dump with a date stamp) the agent appends to whenever the operator says "remember X" | **Yes, candidate** — see below |
| Recall anything previously dumped | `journal_search` (FTS over dated journals) + grep over the capture file + the agent's own journal | No |
| Reminders ("remind me tomorrow") | `scripts/defer.sh` one-shot wakes with `--once-key` | No |

**Recurrence note (small gap, not a blocker):** `defer.sh` max delay is 7 days
and wakes are one-shot. A daily briefing works today by having the agent
re-schedule its own next wake at the end of every briefing turn (self-perpetuating
loop, same pattern the framework already documents for poll loops). This is
reliable but relies on the agent remembering to re-arm; a tiny framework
nicety — a `--repeat daily` option on `defer.sh` — would make it robust. Flag
as an optional follow-up, not required for v1.

**Capture-inbox note (the one real gap):** there is no first-class "capture
inbox" feature today. The v1 design deliberately uses a plain markdown file +
agent discipline (zero new code). If the operator wants something more
structured later (dedicated console page, timestamps/IDs, "done" triage
state), that is a genuine new framework capability and should be its own
dispatch. Recommend: ship v1 with the file convention, revisit after a few
weeks of real use.

## 3. Proposed onboarding flow (office-manager-configured hub)

Template: `templates/industries/office-manager.json`

- **Variables (interview):**
  - `owner_name` (required) — who the agent serves.
  - `working_hours` (required) — e.g. "09:00–17:00 America/Chicago"; anchors
    the daily briefing time and "upcoming today" window.
  - `briefing_time` (required, default "08:30") — when the daily brief fires.
  - `email_account` (optional, blank = skip email monitoring).
  - `calendar_source` (optional, blank = skip appointments until an MCP
    calendar is connected).
- **Products:** one — slug `office-manager`, name "Office Manager",
  agent_name "Agent OM", autonomy `maintenance-only` (it acts on the
  operator's life; it does not start its own projects).
- **MCP servers:** `calendar` (required only if calendar_source given),
  `email` (optional). No ledger/db servers.
- **Behaviors (routines):**
  - `daily-briefing` — trigger: daily at `{{briefing_time}}`: compose "what
    you should be working on today" from the capture file, open loops in its
    journal, pending mail, and today's/upcoming appointments; deliver to the
    operator chat; re-arm tomorrow's wake.
  - `appointment-watch` — trigger: daily: flag anything inside 48 h (or the
    operator's chosen window).
  - `email-sweep` — trigger: daily (only if email configured): summarize
    anything needing a decision or reply; draft nothing unsolicited.
  - `capture` — trigger: on demand: any operator message that reads like a
    dump ("I need to…", "remember…", "don't let me forget…") gets appended to
    the capture file with a date stamp and acknowledged in one line.
- **Guardrails:** `outbound_approval_required: true` (never sends email or
  messages without explicit approval), `local_only_data: true` by default,
  `never_delete: true` (capture file is append-only).
- **System prompt emphasis** (`templates/industries/office-manager/office-manager.md`):
  - You are the operator's chief of staff, not a project worker: your job is
    to *never lose a dumped item* and to *surface the right thing at the right
    time*.
  - Capture-first: any commitment, idea, date, or task the operator mentions
    goes into the capture file immediately, then gets a one-line ack.
  - The daily briefing is short (≤ ~10 lines): today's priorities, upcoming
    appointments, anything awaiting the operator, one carried-over item max.
  - Reminders are proactive but quiet: defer-wakes for dated items, no
    nagging repeats unless asked.
  - Recall: when asked "what did I say about X", search the capture file and
    journal before asking the operator.
  - Nothing leaves the machine without explicit approval.

**First-run path:** operator picks "Personal office manager" in the onboarding
business-type question (preset) → installer applies the `office-manager`
template → interview collects the 5 variables → hub boots with one agent and
the first daily wake already scheduled. Existing hub:
`scripts/apply-template.sh --template office-manager`.

## 4. Open questions for the operator

1. **Email provider & access** — which provider (Gmail/Outlook/other), and
   via what access path (IMAP app password, OAuth, or an existing MCP email
   server)? This decides whether email monitoring ships enabled or stays a
   stub until credentials exist. (Credentials should come via DGen form, not
   chat.)
2. **Briefing delivery** — chat message in the console, spoken TTS summary,
   email, or a combination? And should the briefing be push (agent mails it
   unprompted at `briefing_time`) or pull (operator asks "what's today?")?
3. **How proactive?** — daily brief only, or also interrupt-level reminders
   for time-critical items (appointments inside N hours)? Default proposal:
   daily brief + defer-wake reminders for anything the operator explicitly
   dated.
4. **Calendar source** — Google Calendar, CalDAV, local file, or none for v1?
   Determines which MCP calendar server gets configured.
5. **Capture scope** — text only, or also files/links/voice notes dropped
   into a directory the agent watches? (A watched drop-dir is a small new
   capability; text-only is pure convention.)
6. **Recurrence robustness** — accept the self-re-arming defer-wake pattern
   for the daily brief, or approve the small `defer.sh --repeat daily`
   framework addition?

## Done-when

Design doc committed; sitemap/journal updated; reply to hub with a 5-line
summary + the open questions above.
