# NEVER goes public

This repository is the **public** BizAgent framework repo
(`github.com/OddbeakerLLC/bizagent`). Anyone on the internet can read every
commit, past and present. Agents and operators pushing here must keep the
following out — always, in every commit, including commit messages.

## Never commit

- **Operational hub data**: `registry.json` (real agents, providers, slugs),
  `.bizagent/` contents (conversations, sessions, prompts, env, forms,
  deferred mail, health state), `agents/` mailboxes (inbox/outbox/archive),
  `journal/`, `.agent/journal/`, `company/`, `knowledge-stack/`, `library/`,
  `user/`, `backburner.json`, `cli.json` (real provider catalog).
- **Secrets**: API keys, tokens, private keys, `.env` files, passwords —
  including "example" values that are actually real.
- **Operator-identifying details**: hostnames, server names, usernames,
  home-directory paths (e.g. `/home/<you>/...`), public IPs, SSH targets,
  personal email addresses, client/product names that aren't part of the
  public framework.
- **Operational narrative**: journal-style status logs, dispatch transcripts,
  live-run reports, incident details. Framework docs describe how the software
  works — not what a specific hub did today. If a doc reads like a journal
  entry, it belongs in the hub's `docs/` (live side), not here.

## Enforcement (three layers)

1. **`.gitignore`** — operational paths are ignored; they can't be added by
   accident with `git add -A`.
2. **`hooks/pre-push`** (activate with `git config core.hooksPath hooks`) —
   blocks pushes to the public remote whose outgoing commits contain forbidden
   operational paths (`scripts/check-forbidden-paths.sh`) or private/secret
   content (`scripts/publish-check.sh`, which scans every outgoing commit's
   tree, not just the tip).
3. **CI** (`.github/workflows/publish-check.yml`) — runs the same two scans on
   every push and pull request, so a leak is caught even when the local hook
   was never installed.

Operator-specific markers (your hostnames, usernames, IPs) live in a local,
gitignored file: `scripts/publish-check.patterns` (copy
`scripts/publish-check.patterns.example`). Never commit that file — it exists
to name the strings that must never be published.

## If something private already landed

Do **not** push a "delete" commit and consider it fixed — the content stays
reachable in history. Report it to the operator immediately; fixing it means a
history rewrite (e.g. `git filter-repo`) plus a force-push, which is an
operator-approved action only.

## For agents

- Commit only framework code, tests, templates, and framework docs.
- Before committing, ask: "would this line make sense in a fresh public clone
  installed by a stranger?" If it references *this* hub's paths, agents, mail,
  or history — it doesn't belong here.
- Write docs in the generic case ("an operational hub", `<hub-root>`), never
  with the live hub's absolute paths.
