const { describe, it } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const rt = require("../src/registry-tool");
const { executeToolCall } = require("../src/tools");

function makeHub(registry) {
  const hub = fs.mkdtempSync(path.join(os.tmpdir(), "bizagent-registry-"));
  fs.writeFileSync(path.join(hub, "registry.json"), JSON.stringify(registry));
  return hub;
}

const REGISTRY = {
  org: "Example Co",
  settings: {
    nightly_time: "23:00",
    auto_update: false,
    mcp: { enabled: false, servers: [{ name: "x", headers: { Authorization: "SHOULD_NOT_LEAK" } }] },
    hub_agent: { provider: "venice", api_key_literal: "leak-me" },
  },
  products: [
    { slug: "alpha", name: "Alpha", agent_name: "Agent A", status: "active", projects: [{ name: "alpha-web", path: "../alpha-web" }] },
    { slug: "beta", name: "Beta", agent_name: "Agent B", projects: [] },
  ],
};

describe("registry_query", () => {
  it("with no args lists org + every product (slug/agent_name/status)", () => {
    const hub = makeHub(REGISTRY);
    const r = rt.registryQuery({ hubRoot: hub });
    assert.equal(r.success, true);
    assert.equal(r.org, "Example Co");
    assert.equal(r.product_count, 2);
    assert.deepEqual(r.products.map((p) => p.slug), ["alpha", "beta"]);
    assert.equal(r.products[0].agent_name, "Agent A");
    assert.equal(r.products[0].status, "active");
    assert.deepEqual(r.products[0].projects, [{ name: "alpha-web", path: "../alpha-web" }]);
  });

  it("slug fetches one product; unknown slug fails with the valid list", () => {
    const hub = makeHub(REGISTRY);
    const r = rt.registryQuery({ hubRoot: hub, slug: "beta" });
    assert.equal(r.success, true);
    assert.equal(r.product.slug, "beta");
    assert.equal(r.product.agent_name, "Agent B");
    const bad = rt.registryQuery({ hubRoot: hub, slug: "nope" });
    assert.equal(bad.success, false);
    assert.match(bad.error, /unknown product slug 'nope' — valid: alpha, beta/);
  });

  it("settings: true returns settings with secret-shaped values redacted", () => {
    const hub = makeHub(REGISTRY);
    const r = rt.registryQuery({ hubRoot: hub, settings: true });
    assert.equal(r.success, true);
    assert.equal(r.settings.nightly_time, "23:00");
    assert.equal(r.settings.hub_agent.api_key_literal, "[redacted]");
    assert.equal(r.settings.mcp.servers[0].headers.Authorization, "[redacted]");
    // Non-secret fields pass through untouched.
    assert.equal(r.settings.hub_agent.provider, "venice");
  });

  it("unreadable/missing registry fails with an actionable error", () => {
    const hub = fs.mkdtempSync(path.join(os.tmpdir(), "bizagent-registry-empty-"));
    const r = rt.registryQuery({ hubRoot: hub });
    assert.equal(r.success, false);
    assert.match(r.error, /registry\.json unreadable/);
  });

  it("is wired as a base tool and executes through executeToolCall", async () => {
    const hub = makeHub(REGISTRY);
    const { TOOLS, HELPER_TOOLS } = require("../src/tools");
    assert.ok(TOOLS.some((t) => t.function.name === "registry_query"), "registered in the base toolset");
    assert.ok(!HELPER_TOOLS.some((t) => t.function.name === "registry_query"), "helpers do not get it");
    const savedHub = process.env.BIZAGENT_HUB;
    process.env.BIZAGENT_HUB = hub;
    try {
      const result = await executeToolCall({
        function: { name: "registry_query", arguments: JSON.stringify({ slug: "alpha" }) },
      });
      assert.equal(result.success, true);
      assert.equal(result.product.slug, "alpha");
    } finally {
      if (savedHub === undefined) delete process.env.BIZAGENT_HUB;
      else process.env.BIZAGENT_HUB = savedHub;
    }
  });

  it("never leaks an absolute hub path in a successful result", () => {
    const hub = makeHub(REGISTRY);
    const r = rt.registryQuery({ hubRoot: hub, settings: true });
    assert.ok(!JSON.stringify(r).includes(hub), "no absolute hub path in the result");
  });
});
