'use strict';

/**
 * directory_path — one tool call returns exactly one full path.
 *
 * Framework rework step 2 (docs/2026-12-08-framework-rework-plan.md §2):
 * path knowledge stops being baked into prompts or resolved through the
 * `bx.sh path` shell script; the agent asks for the path of the thing it
 * needs. The tool returns paths only — it does not verify existence (except
 * where noted) and never creates anything.
 *
 * Kind enum APPROVED by the operator 2026-12-08:
 *   inbox | outbox | archive | journal | docs | project | logs | session | root
 *
 * Security: slugs are validated against registry.json exactly like
 * `scripts/bx.sh` (valid_slug) so the tool cannot probe arbitrary paths.
 * Project paths come from the operator-controlled registry, resolved against
 * the hub root.
 */

const fs = require('fs');
const path = require('path');

const KINDS = [
  'inbox',
  'outbox',
  'archive',
  'journal',
  'docs',
  'project',
  'logs',
  'session',
  'root',
];

/** Resolve hub root: explicit arg, BIZAGENT_HUB env, else walk up for registry.json. */
function resolveHubRoot(explicit) {
  if (explicit) return path.resolve(explicit);
  if (process.env.BIZAGENT_HUB) return path.resolve(process.env.BIZAGENT_HUB);
  let dir = process.cwd();
  for (let i = 0; i < 12; i += 1) {
    if (fs.existsSync(path.join(dir, 'registry.json'))) return dir;
    const parent = path.dirname(dir);
    if (parent === dir) break;
    dir = parent;
  }
  return process.cwd();
}

function loadRegistry(hubRoot) {
  try {
    return JSON.parse(fs.readFileSync(path.join(hubRoot, 'registry.json'), 'utf8'));
  } catch (_err) {
    return {};
  }
}

function productSlugs(registry) {
  return (Array.isArray(registry.products) ? registry.products : [])
    .map((p) => String((p && p.slug) || '').trim())
    .filter(Boolean);
}

/** Same check as scripts/bx.sh valid_slug: a registry product slug, or "hub". */
function isValidSlug(registry, slug) {
  return slug === 'hub' || productSlugs(registry).includes(slug);
}

/**
 * Sanitize a conversation id exactly like the control plane's
 * safeConversationFileStem (hub-turn-safety.js) / scripts/bx.sh reply, so the
 * path we return is the file the CP actually reads and writes.
 */
function safeConversationStem(id) {
  const stem = String(id || '')
    .replace(/[^a-zA-Z0-9._-]/g, '_')
    .slice(0, 120);
  return stem || 'unknown';
}

/**
 * Resolve one path.
 *
 * opts.kind            required — one of KINDS
 * opts.slug            optional — agent slug ("hub" allowed); defaults to the
 *                      calling agent's own slug (opts.agentSlug / env), else hub
 * opts.project         required for kind=project — project name from the
 *                      registry product's projects[] list
 * opts.conversationId  required for kind=session
 * opts.hubRoot         explicit hub root (tests); else env / walk-up
 * opts.agentSlug       calling agent's slug (tests); else BIZAGENT_AGENT_SLUG
 *
 * Returns { kind, path }. Throws Error with an actionable message on bad
 * input (the tool layer surfaces it as a tool-shaped error).
 */
function directoryPath(opts = {}) {
  const hubRoot = resolveHubRoot(opts.hubRoot);
  const kind = String(opts.kind || '').trim();
  if (!kind) {
    throw new Error(
      `directory_path requires 'kind' — one of: ${KINDS.join(', ')}`,
    );
  }
  if (!KINDS.includes(kind)) {
    throw new Error(
      `unknown directory_path kind '${kind}' — valid kinds: ${KINDS.join(', ')}`,
    );
  }

  const registry = loadRegistry(hubRoot);
  const envSlug = String(
    opts.agentSlug != null ? opts.agentSlug : process.env.BIZAGENT_AGENT_SLUG || '',
  ).trim();

  // Kinds that need an agent slug validate it against the registry exactly
  // like scripts/bx.sh (valid_slug). Slug-independent kinds (docs, logs,
  // root, session) never touch the slug.
  const SLUG_KINDS = new Set(['inbox', 'outbox', 'archive', 'journal', 'project']);
  let slug = null;
  if (SLUG_KINDS.has(kind)) {
    slug = String(opts.slug || '').trim() || (envSlug || 'hub');
    if (!isValidSlug(registry, slug)) {
      throw new Error(
        `unknown slug '${slug}' (check registry.json) — valid slugs: hub, ${productSlugs(registry).join(', ')}`,
      );
    }
  }

  switch (kind) {
    case 'inbox':
      return {
        kind,
        slug,
        path: slug === 'hub' ? path.join(hubRoot, 'inbox') : path.join(hubRoot, 'agents', slug, 'inbox'),
      };
    case 'outbox': {
      // Send destination (scripts audit 2026-12-08): under the v2 mail layout
      // there is ONE hub-wide outbox and per-agent outboxes are not scanned by
      // the router — every agent's send destination is the hub outbox there.
      // Legacy keeps the per-agent outbox.
      const mailV2 = !!(registry.settings && registry.settings.mail_v2 === true);
      return {
        kind,
        slug,
        path: (slug === 'hub' || mailV2) ? path.join(hubRoot, 'outbox') : path.join(hubRoot, 'agents', slug, 'outbox'),
      };
    }
    case 'archive':
      return {
        kind,
        slug,
        path:
          slug === 'hub'
            ? path.join(hubRoot, 'inbox', 'archive')
            : path.join(hubRoot, 'agents', slug, 'inbox', 'archive'),
      };
    case 'journal':
      return {
        kind,
        slug,
        path: slug === 'hub' ? path.join(hubRoot, 'journal') : path.join(hubRoot, 'agents', slug, '.agent', 'journal'),
      };
    case 'docs':
      return { kind, path: path.join(hubRoot, 'docs') };
    case 'logs':
      return { kind, path: path.join(hubRoot, 'logs') };
    case 'root':
      return { kind, path: hubRoot };
    case 'session': {
      const cid = String(opts.conversationId || opts.conversation_id || '').trim();
      if (!cid) {
        throw new Error(
          "directory_path kind 'session' requires 'conversation_id' (the chat's conversation id)",
        );
      }
      return {
        kind,
        path: path.join(hubRoot, '.bizagent', 'sessions', `${safeConversationStem(cid)}.md`),
      };
    }
    case 'project': {
      const name = String(opts.project || '').trim();
      if (!name) {
        throw new Error(
          "directory_path kind 'project' requires 'project' (a project name from the registry's projects list)",
        );
      }
      const products = Array.isArray(registry.products) ? registry.products : [];
      const scope = slug === 'hub' ? products : products.filter((p) => p && p.slug === slug);
      const matches = [];
      for (const product of scope) {
        const projects = Array.isArray(product.projects) ? product.projects : [];
        for (const project of projects) {
          if (project && String(project.name || '').trim() === name) {
            matches.push({ product: product.slug, project });
          }
        }
      }
      if (matches.length === 0) {
        const available = [
          ...new Set(
            scope.flatMap((p) =>
              (Array.isArray(p.projects) ? p.projects : []).map((x) => String((x && x.name) || '')),
            ).filter(Boolean),
          ),
        ];
        throw new Error(
          `no project named '${name}'` +
            (slug === 'hub' ? ' in registry.json' : ` for product '${slug}'`) +
            (available.length ? ` — available: ${available.join(', ')}` : '') +
            '. Pass the owning product as `slug` if it is not your own.',
        );
      }
      // First match wins (project names are expected unique per product; a
      // hub-scope duplicate resolves to the first product listing it).
      const rel = String(matches[0].project.path || '').trim();
      if (!rel) {
        throw new Error(`project '${name}' has no path in registry.json`);
      }
      return { kind, slug: matches[0].product, path: path.resolve(hubRoot, rel) };
    }
    default:
      throw new Error(`unknown directory_path kind '${kind}'`);
  }
}

module.exports = {
  KINDS,
  directoryPath,
  resolveHubRoot,
  safeConversationStem,
  // exported for tests
  isValidSlug,
};