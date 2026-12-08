const { describe, it } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { directoryPath, KINDS, safeConversationStem, isValidSlug } = require("../src/directory-path");

function withTempHub(fn) {
  const hub = fs.mkdtempSync(path.join(os.tmpdir(), "bizagent-dirpath-"));
  try {
    fs.writeFileSync(
      path.join(hub, "registry.json"),
      JSON.stringify({
        products: [
          {
            slug: "widgets",
            name: "Widgets",
            projects: [
              { name: "widgets-web", path: "../widgets-web" },
              { name: "widgets-api", path: "../widgets-api" },
            ],
          },
          { slug: "gizmos", name: "Gizmos", projects: [] },
        ],
      }),
    );
    fs.mkdirSync(path.join(hub, "agents", "widgets", "inbox", "archive"), { recursive: true });
    fs.mkdirSync(path.join(hub, "agents", "widgets", "outbox"), { recursive: true });
    fs.mkdirSync(path.join(hub, "agents", "widgets", ".agent", "journal"), { recursive: true });
    fs.mkdirSync(path.join(hub, "inbox", "archive"), { recursive: true });
    fs.mkdirSync(path.join(hub, "outbox"), { recursive: true });
    fs.mkdirSync(path.join(hub, "journal"), { recursive: true });
    fs.mkdirSync(path.join(hub, "docs"), { recursive: true });
    fs.mkdirSync(path.join(hub, "logs"), { recursive: true });
    fs.mkdirSync(path.join(hub, ".bizagent", "sessions"), { recursive: true });
    return fn(hub);
  } finally {
    fs.rmSync(hub, { recursive: true, force: true });
  }
}

describe("directoryPath kinds", () => {
  it("resolves agent mail/journal paths from the slug", () => {
    withTempHub((hub) => {
      assert.equal(directoryPath({ kind: "inbox", slug: "widgets", hubRoot: hub }).path, path.join(hub, "agents", "widgets", "inbox"));
      assert.equal(directoryPath({ kind: "outbox", slug: "widgets", hubRoot: hub }).path, path.join(hub, "agents", "widgets", "outbox"));
      assert.equal(directoryPath({ kind: "archive", slug: "widgets", hubRoot: hub }).path, path.join(hub, "agents", "widgets", "inbox", "archive"));
      assert.equal(directoryPath({ kind: "journal", slug: "widgets", hubRoot: hub }).path, path.join(hub, "agents", "widgets", ".agent", "journal"));
    });
  });

  it("resolves hub-level paths (hub mailboxes live at the hub root)", () => {
    withTempHub((hub) => {
      assert.equal(directoryPath({ kind: "inbox", slug: "hub", hubRoot: hub }).path, path.join(hub, "inbox"));
      assert.equal(directoryPath({ kind: "outbox", slug: "hub", hubRoot: hub }).path, path.join(hub, "outbox"));
      assert.equal(directoryPath({ kind: "archive", slug: "hub", hubRoot: hub }).path, path.join(hub, "inbox", "archive"));
      assert.equal(directoryPath({ kind: "journal", slug: "hub", hubRoot: hub }).path, path.join(hub, "journal"));
      assert.equal(directoryPath({ kind: "docs", hubRoot: hub }).path, path.join(hub, "docs"));
      assert.equal(directoryPath({ kind: "logs", hubRoot: hub }).path, path.join(hub, "logs"));
      assert.equal(directoryPath({ kind: "root", hubRoot: hub }).path, hub);
    });
  });

  it("defaults the slug to the calling agent (env), never another agent", () => {
    withTempHub((hub) => {
      const r = directoryPath({ kind: "inbox", hubRoot: hub, agentSlug: "widgets" });
      assert.equal(r.path, path.join(hub, "agents", "widgets", "inbox"));
      // No env and no slug → hub-level paths.
      assert.equal(directoryPath({ kind: "inbox", hubRoot: hub, agentSlug: "" }).path, path.join(hub, "inbox"));
    });
  });

  it("resolves a project path from the registry (own product by default)", () => {
    withTempHub((hub) => {
      const r = directoryPath({ kind: "project", project: "widgets-web", hubRoot: hub, agentSlug: "widgets" });
      assert.equal(r.path, path.resolve(hub, "../widgets-web"));
      assert.equal(r.slug, "widgets");
      // Hub scope may target another product's project via slug.
      const r2 = directoryPath({ kind: "project", project: "widgets-api", slug: "widgets", hubRoot: hub, agentSlug: "hub" });
      assert.equal(r2.path, path.resolve(hub, "../widgets-api"));
    });
  });

  it("resolves a session path with CP-safe conversation-id sanitization", () => {
    withTempHub((hub) => {
      const r = directoryPath({ kind: "session", conversation_id: "2026-12-08-some-chat-abc123", hubRoot: hub });
      assert.equal(r.path, path.join(hub, ".bizagent", "sessions", "2026-12-08-some-chat-abc123.md"));
      const r2 = directoryPath({ kind: "session", conversation_id: "bad/id with spaces!", hubRoot: hub });
      assert.equal(r2.path, path.join(hub, ".bizagent", "sessions", "bad_id_with_spaces_.md"));
    });
  });
});

describe("directoryPath errors", () => {
  it("rejects missing/unknown kinds with the valid list", () => {
    withTempHub((hub) => {
      assert.throws(() => directoryPath({ hubRoot: hub }), /requires 'kind'/);
      assert.throws(() => directoryPath({ kind: "banana", hubRoot: hub }), /unknown directory_path kind/);
    });
  });

  it("rejects unknown slugs (registry-validated, like bx.sh)", () => {
    withTempHub((hub) => {
      assert.throws(() => directoryPath({ kind: "inbox", slug: "nope", hubRoot: hub }), /unknown slug/);
    });
  });

  it("requires project / conversation_id for their kinds", () => {
    withTempHub((hub) => {
      assert.throws(() => directoryPath({ kind: "project", hubRoot: hub, agentSlug: "hub" }), /requires 'project'/);
      assert.throws(() => directoryPath({ kind: "project", project: "missing", hubRoot: hub, agentSlug: "hub" }), /no project named/);
      assert.throws(() => directoryPath({ kind: "session", hubRoot: hub }), /requires 'conversation_id'/);
    });
  });

  it("does not leak another product's project list to that product's agent", () => {
    withTempHub((hub) => {
      // gizmos has no projects; its agent cannot resolve widgets-web without
      // explicitly naming the owning slug.
      assert.throws(
        () => directoryPath({ kind: "project", project: "widgets-web", hubRoot: hub, agentSlug: "gizmos" }),
        /no project named 'widgets-web' for product 'gizmos'/,
      );
    });
  });
});

describe("helpers", () => {
  it("kind list matches the operator-approved enum", () => {
    assert.deepEqual(KINDS, [
      "inbox",
      "outbox",
      "archive",
      "journal",
      "docs",
      "project",
      "logs",
      "session",
      "root",
    ]);
  });

  it("safeConversationStem mirrors safeConversationFileStem", () => {
    assert.equal(safeConversationStem("a/b:c*d"), "a_b_c_d");
    assert.equal(safeConversationStem(""), "unknown");
    assert.equal(safeConversationStem("x".repeat(200)).length, 120);
  });

  it("isValidSlug accepts registry products and hub only", () => {
    withTempHub((hub) => {
      const registry = JSON.parse(fs.readFileSync(path.join(hub, "registry.json"), "utf8"));
      assert.equal(isValidSlug(registry, "widgets"), true);
      assert.equal(isValidSlug(registry, "hub"), true);
      assert.equal(isValidSlug(registry, "nope"), false);
    });
  });
});