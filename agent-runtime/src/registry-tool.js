'use strict';

/**
 * registry_query — ONE read-only tool over the hub's registry.json.
 *
 * Framework direction (operator directive 2026-12-30): make the agent-facing
 * surface native tool calls. Registry lookups used to mean hand-reading
 * registry.json with read_file (path knowledge + JSON noise for small models);
 * this tool answers the three questions agents actually ask:
 *   - no args        → org + every product (slug, agent_name, status, …)
 *   - slug: "x"      → one product's record (projects included)
 *   - settings: true → the settings block (secret-shaped values redacted)
 *
 * Read-only by construction: no writes, no path probing, no absolute hub
 * paths in the result. Available to every non-helper agent (base toolset);
 * helpers do not get it (they never need routing facts).
 */

const fs = require('fs');
const path = require('path');
const { resolveHubRoot } = require('./directory-path');

/** Keys whose values are redacted from settings output (defense in depth —
 * registry settings should hold env-var REFERENCE names, never literals, but
 * the tool must not leak even a mistaken literal into a model context). */
const SECRET_KEY_RE = /(pass(word)?|secret|token|api[_-]?key|authorization|auth|credential)/i;

function redact(value, key) {
  if (Array.isArray(value)) return value.map((v) => redact(v));
  if (value && typeof value === 'object') {
    const out = {};
    for (const [k, v] of Object.entries(value)) out[k] = redact(v, k);
    return out;
  }
  if (key && SECRET_KEY_RE.test(String(key))) return '[redacted]';
  return value;
}

/** Whitelisted product fields — small, stable, model-friendly. */
function productSummary(p) {
  if (!p || typeof p !== 'object') return { slug: String(p || '') };
  const out = {};
  for (const field of ['slug', 'name', 'agent_name', 'status', 'model', 'provider']) {
    if (p[field] !== undefined) out[field] = p[field];
  }
  out.projects = (Array.isArray(p.projects) ? p.projects : []).map((pr) => ({
    name: pr && pr.name,
    path: pr && pr.path,
  }));
  return out;
}

/**
 * registry_query tool entry. Returns structured JSON (never an absolute hub
 * path). Unknown slug → success:false with the valid slug list so the model
 * can self-correct in one turn.
 */
function registryQuery(opts = {}) {
  const hubRoot = resolveHubRoot(opts.hubRoot);
  let registry;
  try {
    registry = JSON.parse(fs.readFileSync(path.join(hubRoot, 'registry.json'), 'utf8'));
  } catch (err) {
    return {
      success: false,
      error: `registry.json unreadable at the hub root: ${String(err && err.message).slice(0, 200)}`,
    };
  }
  const products = (Array.isArray(registry.products) ? registry.products : []).map(productSummary);
  const slugs = products.map((p) => p.slug).filter(Boolean);

  const slug = String((opts && opts.slug) || '').trim();
  if (slug) {
    const product = products.find((p) => p.slug === slug);
    if (!product) {
      return {
        success: false,
        error: `unknown product slug '${slug.slice(0, 80)}' — valid: ${slugs.join(', ') || '(none)'}`,
      };
    }
    const out = { success: true, product };
    if (opts.settings) out.settings = redact(registry.settings || {});
    return out;
  }

  const out = {
    success: true,
    org: registry.org || '',
    product_count: products.length,
    products,
  };
  if (opts.settings) out.settings = redact(registry.settings || {});
  return out;
}

/** Model-facing tool definition (registered alongside the static built-ins). */
const REGISTRY_TOOL = {
  type: 'function',
  function: {
    name: 'registry_query',
    description:
      'Read-only query of the hub registry: list products (slug, agent_name, status), get one product by `slug`, or read `settings` (secrets redacted). Use this instead of hand-reading registry.json.',
    parameters: {
      type: 'object',
      properties: {
        slug: {
          type: 'string',
          description: 'Optional: one product slug for its full record (projects included)',
        },
        settings: {
          type: 'boolean',
          description: 'Optional: include the settings block (secret-shaped values redacted)',
        },
      },
    },
  },
};

module.exports = {
  REGISTRY_TOOL,
  registryQuery,
  // exported for tests
  redact,
  productSummary,
};