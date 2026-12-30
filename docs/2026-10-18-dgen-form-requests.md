# DGen Form Requests — Sensitive Input That Bypasses Chat

Date: 2026-10-18
Status: live (control-plane + console)

## What it is

Agents (hub or product) can request sensitive information from the operator —
API keys, passwords, tokens — through a modal dialog in the console. The
submitted values **never enter the chat history**, session memory, or logs.

The dialect is DGen (the operator's markup language for modal dialogs), using
the Jobe-device dialect as the base (`~/dev/jobeai/docs/DGEN-FORMS-SPEC.md`)
plus one new field type: `[P:]` masked password.

## Flow

1. **Agent emits a form request** — `scripts/request-form.sh` with a ` ```dgen ` fenced block (forms are not mail; under legacy non-v2 settings the script falls back to the old outbox path internally):
   ```bash
   scripts/request-form.sh --from <slug> --title "<title>" \
     --body-file /tmp/form.md
   ```
2. **Router intercepts it** (`lib/mail.js` → `lib/forms.js`): the markup is parsed server-side and appended to the originating conversation as a `kind: form-request` card. The outbox file is consumed — it never becomes mail, and the browser never sees raw DGen.
3. **Operator fills the modal** — the console card's "Provide information" button opens a modal built from the parsed form JSON.
4. **Submit** — the browser POSTs `/api/forms/submit`; the server writes the values once to `.bizagent/forms/<form_id>.json` (mode 0600, dir 0700) and drops a **secret-free pointer mail** into the requesting agent's inbox (which also wakes the agent via normal dispatch). The pointer mail is threaded to the conversation the form was submitted from (`conversation_id` is passed through on submit), and when the form request carries `--requesting-agent <slug>` (`scripts/request-form.sh`), the response routes to that agent's inbox instead of the sender's.
5. **Agent claims it** — `scripts/form-answer.sh <form_id>` prints the JSON and deletes the file in one step (claim-once). The chat shows only a neutral "Form submitted." marker.

## Non-persistence guarantees

- Values live **only** in the 0600 response file.
- Deleted on claim (`form-answer.sh` / `rm`), or auto-deleted after **24h** (`form-sweep` in nightly.sh, and on every submit).
- The submit endpoint logs only `form_id`, agent, button — never field names or values.
- The pointer mail and the conversation card contain no secrets.

## DGen quick reference (BizAgent dialect)

```
<{Form Title}>
<{Description line.}>
<{Label:}{[T:id,maxlen=default]}>          text
<{Label:}{[P:id,maxlen]}>                  masked password (BizAgent extension)
<{Label:}{[A:id,rows=default]}>            textarea
<{Label:}{[N:id,min,max=default]}>         number
<{[X:id] Inline label}>                    checkbox
<{Label:}{[D:id,v|Label,v2|Label2=default]}>  dropdown (id|label supported)
<{Label:}{[L:Label=url]}>                  link (display only)
<{[B:cancel,Cancel][B:submit,Submit]}>     footer buttons
```

Parser is deliberately lenient (LLM-mangle tolerant): bad rows/fields are
skipped; it throws only when there are no usable input fields.

## Agent awareness

- Product agents: "Sensitive input" section in the shared dispatch prompt (`templates/dispatch.md.template`, regenerated into `agents/<slug>/.dispatch.md`).
- Hub: "Form requests" section in the generated hub runtime prompt (`control-plane/lib/hub-memory.js` → `.bizagent/prompts/hub.md`).

## Hub form requests

The hub emits the same message with `--to user --from hub --kind form-request`
and **without** `--conversation-id` (so it is not funneled into the reserved
reply body); the router stamps it into the originating conversation.

## Files touched

- `control-plane/lib/forms.js` (new) — parser + ephemeral response store
- `control-plane/lib/mail.js` — form-request interception in `routeOutboxes`, `kind:` header support
- `control-plane/lib/conversations.js` — `appendMessage` carries form metadata
- `control-plane/server.js` — `POST /api/forms/submit`
- `control-plane/public/{index.html,app.js,styles.css}` — card + modal UI
- `scripts/bizagent-control-plane.js` — `--kind` flag, `form-answer`, `form-sweep`
- `scripts/form-answer.sh` (new), `scripts/nightly.sh` — claim + sweep
- `templates/dispatch.md.template`, `control-plane/lib/hub-memory.js` — agent awareness

## Log redaction (framework-side, 2026-12-20)

`form-answer.sh` must print the values (the agent needs them to act), and the model inevitably echoes them in reasoning/prose — which used to land verbatim in `logs/dispatch-<slug>.log`. The runtime now closes this: `agent-runtime/src/secret-scrub.js` collects field values from any tool result carrying a form-response shape and scrubs them from every `console.log/error/warn` line before it reaches the dispatch log. Values still reach the model context; they just never persist in logs. If a secret must be handled before this fix is deployed, or one leaks another way, purge it from existing logs with `scripts/scrub-secret.sh` (reads values from stdin to keep them out of argv; same-inode rewrite, so scrubbing an actively-appended dispatch log is safe; handles `.gz` rotation too). Even after a log purge, rotate any credential that was leaked — partial fragments can survive truncation.
