const { describe, it, beforeEach, after } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { execSync } = require("node:child_process");

const REPO = path.resolve(__dirname, "..", "..");
const mf = require(path.join(REPO, "control-plane", "lib", "mail-format"));
const mt = require("../src/mail-tools");
const { executeToolCall } = require("../src/tools");

const ENV_KEYS = ["BIZAGENT_AGENT_SLUG", "BIZAGENT_HUB", "BIZAGENT_CONVERSATION_ID"];
const savedEnv = {};
for (const k of ENV_KEYS) savedEnv[k] = process.env[k];
after(() => {
  for (const k of ENV_KEYS) {
    if (savedEnv[k] === undefined) delete process.env[k];
    else process.env[k] = savedEnv[k];
  }
});

let hub;
// mailTools / productMailTools: undefined = key absent (default ON), true/false
// = explicit registry value (hub-wide opt-out / per-product opt-in-or-out).
function makeHub({ mailTools, productMailTools } = {}) {
  hub = fs.mkdtempSync(path.join(os.tmpdir(), "bizagent-mailtools-"));
  // Real send path: the hub's own scripts/ + control-plane/ (symlinks keep the
  // CLI's relative requires working while the hub root stays the temp dir).
  fs.mkdirSync(path.join(hub, "scripts"), { recursive: true });
  fs.symlinkSync(path.join(REPO, "scripts", "send-message.sh"), path.join(hub, "scripts", "send-message.sh"));
  fs.symlinkSync(path.join(REPO, "scripts", "bizagent-control-plane.js"), path.join(hub, "scripts", "bizagent-control-plane.js"));
  fs.symlinkSync(path.join(REPO, "control-plane"), path.join(hub, "control-plane"));
  fs.mkdirSync(path.join(hub, "agents", "alpha", "inbox", "archive"), { recursive: true });
  fs.mkdirSync(path.join(hub, "agents", "beta", "inbox"), { recursive: true });
  fs.mkdirSync(path.join(hub, "outbox"), { recursive: true });
  fs.mkdirSync(path.join(hub, "company"), { recursive: true });
  fs.mkdirSync(path.join(hub, ".bizagent", "uploads"), { recursive: true });
  const settings = { mail_v2: true, mail_filename_stamp: true };
  if (mailTools !== undefined) settings.mail_tools = mailTools;
  const alpha = { slug: "alpha", name: "Alpha", projects: [] };
  if (productMailTools !== undefined) alpha.mail_tools = productMailTools;
  const registry = { settings, products: [alpha, { slug: "beta", name: "Beta", projects: [] }] };
  fs.writeFileSync(path.join(hub, "registry.json"), JSON.stringify(registry));
  process.env.BIZAGENT_HUB = hub;
  process.env.BIZAGENT_AGENT_SLUG = "alpha";
  delete process.env.BIZAGENT_CONVERSATION_ID;
  mt.resetTurnState();
  return hub;
}

function writeInboxMail({ from = "hub", to = "alpha", ts, subject, body, room = false }) {
  const dir = to === "hub" ? path.join(hub, "outbox") : path.join(hub, "agents", to, "inbox");
  fs.mkdirSync(dir, { recursive: true });
  const opts = { timestampMs: ts, from, to: room ? "room" : to, stamp: true };
  if (room) { opts.roomId = "2026-12-08-room-x-abc123"; opts.roomKind = "floor-speech"; }
  return mf.writeMailFile(dir, { ...opts, subject, body }).basename;
}

beforeEach(() => {
  mt.resetTurnState();
});

describe("mailToolsEnabled gate", () => {
  it("is ON by default (settings.mail_tools absent) — operator decision 2026-12-27", () => {
    makeHub();
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "alpha" }), true);
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "beta" }), true);
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "hub" }), true);
  });

  it("hub-wide opt-out: settings.mail_tools false disables every agent (product true cannot override)", () => {
    makeHub({ mailTools: false, productMailTools: true });
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "alpha" }), false);
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "beta" }), false);
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "hub" }), false);
  });

  it("per-product opt-out: product mail_tools false disables that agent only", () => {
    makeHub({ productMailTools: false });
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "alpha" }), false);
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "beta" }), true);
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "hub" }), true);
  });

  it("explicit settings.mail_tools true still enables (legacy explicit-on registries)", () => {
    makeHub({ mailTools: true });
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "alpha" }), true);
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "hub" }), true);
  });

  it("unknown or empty slug stays off even with the default on", () => {
    makeHub();
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "ghost" }), false);
    assert.equal(mt.mailToolsEnabled({ hubRoot: hub, agentSlug: "" }), false);
  });
});

describe("inbox_read", () => {
  it("returns the OLDEST pending message, one per call; repeated calls walk the inbox", () => {
    makeHub();
    writeInboxMail({ ts: Date.parse("2026-12-11T10:00:00Z"), subject: "Second", body: "b body" });
    writeInboxMail({ ts: Date.parse("2026-12-11T09:00:00Z"), subject: "First", body: "a body" });
    const r1 = mt.inboxRead({ hubRoot: hub, agentSlug: "alpha" });
    assert.equal(r1.count, 1);
    assert.equal(r1.messages.length, 1);
    assert.equal(r1.messages[0].subject, "First");
    assert.equal(r1.messages[0].from, "hub");
    assert.match(r1.messages[0].id, /--hub--alpha$/);
    assert.ok(!r1.messages[0].id.endsWith(".md"), "id is the basename without .md");
    assert.equal(r1.more, 1);
    const r2 = mt.inboxRead({ hubRoot: hub, agentSlug: "alpha" });
    assert.equal(r2.messages[0].subject, "Second");
    assert.equal(r2.more, 0);
    // Already-returned ids are not returned again.
    const r3 = mt.inboxRead({ hubRoot: hub, agentSlug: "alpha" });
    assert.deepEqual(r3.messages, []);
    assert.equal(r3.count, 0);
    assert.equal(r3.note, "no pending mail");
  });

  it("empty inbox costs one call and says 'no pending mail'", () => {
    makeHub();
    const r = mt.inboxRead({ hubRoot: hub, agentSlug: "alpha" });
    assert.equal(r.count, 0);
    assert.equal(r.note, "no pending mail");
    assert.deepEqual(r.messages, []);
  });

  it("skips room mail (out of scope v1)", () => {
    makeHub();
    writeInboxMail({ ts: 1700000000000, subject: "Room speech", body: "hi", room: true });
    writeInboxMail({ ts: 1700000001000, subject: "Direct", body: "hi" });
    const r = mt.inboxRead({ hubRoot: hub, agentSlug: "alpha" });
    assert.equal(r.messages[0].subject, "Direct");
  });

  it("truncates bodies at 8000 chars with the mail_get marker", () => {
    makeHub();
    const long = "x".repeat(9000);
    writeInboxMail({ ts: 1700000000000, subject: "Long", body: long });
    const r = mt.inboxRead({ hubRoot: hub, agentSlug: "alpha" });
    const shown = r.messages[0].body;
    assert.ok(shown.length < 9000, "body truncated");
    assert.ok(shown.endsWith("…[truncated, use mail_get]"), "truncation marker present");
  });

  it("reads the hub inbox for the hub agent", () => {
    makeHub();
    const dir = path.join(hub, "inbox");
    fs.mkdirSync(dir, { recursive: true });
    mf.writeMailFile(dir, { timestampMs: 1700000000000, from: "alpha", to: "hub", stamp: true, subject: "To hub", body: "hello hub" });
    const r = mt.inboxRead({ hubRoot: hub, agentSlug: "hub" });
    assert.equal(r.messages[0].subject, "To hub");
    assert.equal(r.messages[0].from, "alpha");
  });
});

describe("mail_get", () => {
  it("returns the FULL body of a message inbox_read returned this turn", () => {
    makeHub();
    writeInboxMail({ ts: 1700000000000, subject: "Long", body: "y".repeat(9000) });
    const r = mt.inboxRead({ hubRoot: hub, agentSlug: "alpha" });
    const g = mt.mailGet({ id: r.messages[0].id, hubRoot: hub, agentSlug: "alpha" });
    assert.equal(g.from, "hub");
    assert.equal(g.subject, "Long");
    assert.equal(g.body, "y".repeat(9000));
  });

  it("refuses ids not returned by inbox_read this turn (no arbitrary probing)", () => {
    makeHub();
    const name = writeInboxMail({ ts: 1700000000000, subject: "S", body: "b" });
    assert.throws(
      () => mt.mailGet({ id: name, hubRoot: hub, agentSlug: "alpha" }),
      /'(.*)' was not returned by inbox_read this turn/,
    );
    assert.throws(
      () => mt.mailGet({ hubRoot: hub, agentSlug: "alpha" }),
      /mail_get requires 'id'/,
    );
    // Traversal-shaped ids are refused with the same not-returned error.
    assert.throws(
      () => mt.mailGet({ id: "../hub/secret", hubRoot: hub, agentSlug: "alpha" }),
      /was not returned by inbox_read this turn/,
    );
  });

  it("errors when the message vanished (archived mid-turn)", () => {
    makeHub();
    writeInboxMail({ ts: 1700000000000, subject: "S", body: "b" });
    const r = mt.inboxRead({ hubRoot: hub, agentSlug: "alpha" });
    fs.unlinkSync(path.join(hub, "agents", "alpha", "inbox", `${r.messages[0].id}.md`));
    assert.throws(
      () => mt.mailGet({ id: r.messages[0].id, hubRoot: hub, agentSlug: "alpha" }),
      /no longer pending/,
    );
  });
});

describe("send_message", () => {
  it("sends through the real v2 send path; the written filename round-trips", () => {
    makeHub();
    const r = mt.sendMessage({ to: "hub", subject: "Status", body: "All green.", hubRoot: hub, agentSlug: "alpha" });
    assert.equal(r.ok, true);
    const parsed = mf.parseMailFilename(`${r.id}.md`);
    assert.ok(parsed, "send_message id parses as a v2 mail filename");
    assert.equal(parsed.from, "alpha");
    assert.equal(parsed.to, "hub");
    const written = mf.readMailFile(path.join(hub, "outbox", `${r.id}.md`));
    assert.equal(written.subject, "Status");
    assert.equal(written.body, "All green.");
  });

  it("defaults the subject to the first body line, trimmed, <=72 chars", () => {
    makeHub();
    const first = "a".repeat(100) + " tail";
    const r = mt.sendMessage({ to: "hub", body: `${first}\n\nrest`, hubRoot: hub, agentSlug: "alpha" });
    assert.equal(r.subject, "a".repeat(72));
    const written = mf.readMailFile(path.join(hub, "outbox", `${r.id}.md`));
    assert.equal(written.subject, "a".repeat(72));
    assert.ok(written.body.startsWith("a".repeat(100)), "body first line sent as-is");
  });

  it("error strings match the contract", () => {
    makeHub();
    assert.throws(() => mt.sendMessage({ to: "prodcut", body: "x", hubRoot: hub, agentSlug: "alpha" }),
      /unknown recipient 'prodcut' — valid: hub, alpha, beta/);
    assert.throws(() => mt.sendMessage({ to: "hub", hubRoot: hub, agentSlug: "alpha" }),
      /send_message requires 'body'/);
    assert.throws(() => mt.sendMessage({ to: "hub", body: "   ", hubRoot: hub, agentSlug: "alpha" }),
      /'body' is empty — nothing to send/);
    assert.throws(() => mt.sendMessage({ to: "hub", body: "x", attach: "not-an-array", hubRoot: hub, agentSlug: "alpha" }),
      /'attach' must be an array/);
    assert.throws(() => mt.sendMessage({ to: "hub", body: "x", attach: ["../etc/passwd.png"], hubRoot: hub, agentSlug: "alpha" }),
      /attachment '\.\.\/etc\/passwd\.png' is outside \.bizagent\/uploads\/ and company\//);
    assert.throws(() => mt.sendMessage({ to: "hub", body: "x", attach: ["/etc/passwd.png"], hubRoot: hub, agentSlug: "alpha" }),
      /is outside \.bizagent\/uploads\/ and company\//);
    assert.throws(() => mt.sendMessage({ to: "hub", body: "x", attach: ["company/missing.png"], hubRoot: hub, agentSlug: "alpha" }),
      /attachment 'company\/missing\.png' does not exist/);
    fs.writeFileSync(path.join(hub, "company", "notes.pdf"), "pdf");
    assert.throws(() => mt.sendMessage({ to: "hub", body: "x", attach: ["company/notes.pdf"], hubRoot: hub, agentSlug: "alpha" }),
      /attachment 'company\/notes\.pdf' is not an image \(png\/jpg\/jpeg\/webp\/gif\)/);
    const nine = Array.from({ length: 9 }, (_, i) => `company/f${i}.png`);
    assert.throws(() => mt.sendMessage({ to: "hub", body: "x", attach: nine, hubRoot: hub, agentSlug: "alpha" }),
      /too many attachments \(9\) — max 8/);
  });

  it("renders the Attachments block itself; the body carries the hub-relative paths", () => {
    makeHub();
    fs.writeFileSync(path.join(hub, "company", "spec.png"), "png");
    const r = mt.sendMessage({ to: "hub", subject: "With image", body: "See attached.", attach: ["company/spec.png"], hubRoot: hub, agentSlug: "alpha" });
    const written = mf.readMailFile(path.join(hub, "outbox", `${r.id}.md`));
    assert.match(written.body, /Attachments:\n- `company\/spec\.png` \(spec\.png\)/);
  });

  it("threads the dispatcher's conversation id from the environment, never a parameter", () => {
    makeHub();
    process.env.BIZAGENT_CONVERSATION_ID = "2026-12-12-test-conv-abc";
    try {
      const r = mt.sendMessage({ to: "hub", subject: "Threaded", body: "hi", hubRoot: hub, agentSlug: "alpha" });
      assert.equal(mf.lookupMailConversationId(hub, `${r.id}.md`), "2026-12-12-test-conv-abc");
    } finally {
      delete process.env.BIZAGENT_CONVERSATION_ID;
    }
  });
});

describe("archive semantics (Option A, handled trigger)", () => {
  it("archives ids returned by inbox_read on clean exit; nothing at read time", () => {
    makeHub();
    const name = writeInboxMail({ ts: 1700000000000, subject: "Task", body: "do it" });
    mt.inboxRead({ hubRoot: hub, agentSlug: "alpha" });
    // Read is non-destructive: still pending until the turn exits cleanly.
    assert.ok(fs.existsSync(path.join(hub, "agents", "alpha", "inbox", name)), "read alone archives nothing");
    const moved = mt.archiveHandledInboxMail({ hubRoot: hub, agentSlug: "alpha" });
    assert.equal(moved, 1);
    assert.ok(!fs.existsSync(path.join(hub, "agents", "alpha", "inbox", name)), "archived out of the inbox");
    assert.ok(fs.existsSync(path.join(hub, "agents", "alpha", "inbox", "archive", name)), "present in archive");
    // Idempotent: a second clean-exit pass moves nothing.
    assert.equal(mt.archiveHandledInboxMail({ hubRoot: hub, agentSlug: "alpha" }), 0);
  });

  it("a crash / non-zero exit (no archive call) leaves mail pending", () => {
    makeHub();
    const name = writeInboxMail({ ts: 1700000000000, subject: "Task", body: "do it" });
    mt.inboxRead({ hubRoot: hub, agentSlug: "alpha" });
    // Simulate the process dying before the clean-exit hook: fresh turn state,
    // no archiveHandledInboxMail call — the file must still be pending.
    mt.resetTurnState();
    assert.ok(fs.existsSync(path.join(hub, "agents", "alpha", "inbox", name)), "crash keeps mail pending");
    const r = mt.inboxRead({ hubRoot: hub, agentSlug: "alpha" });
    assert.equal(r.messages[0].id, name.replace(/\.md$/, ""));
  });

  it("never archives anything when the mail tools are disabled", () => {
    makeHub({ mailTools: false });
    writeInboxMail({ ts: 1700000000000, subject: "Task", body: "do it" });
    assert.equal(mt.archiveHandledInboxMail({ hubRoot: hub, agentSlug: "alpha" }), 0);
  });
});

describe("tool-layer wiring", () => {
  it("executeToolCall refuses the mail tools while the hub-wide opt-out is set", async () => {
    makeHub({ mailTools: false });
    const result = await executeToolCall({
      function: { name: "inbox_read", arguments: "{}" },
    });
    assert.equal(result.success, false);
    assert.match(result.error, /mail tools are disabled/);
  });

  it("executeToolCall serves inbox_read when enabled (and helpers never get it)", async () => {
    makeHub({ mailTools: true });
    writeInboxMail({ ts: 1700000000000, subject: "Via tools", body: "hello" });
    const result = await executeToolCall({
      function: { name: "inbox_read", arguments: "{}" },
    });
    assert.equal(result.success, true);
    assert.equal(result.messages[0].subject, "Via tools");
    // Helper allowlist never includes the mail tools (they can send mail).
    const { helperToolsForKind } = require("../src/tools");
    for (const kind of ["research", "search", "summarize", "test-extract"]) {
      const names = helperToolsForKind(kind).map((t) => t.function.name);
      for (const n of mt.MAIL_TOOL_NAMES) {
        assert.ok(!names.includes(n), `helper kind ${kind} must not get ${n}`);
      }
    }
  });

  it("send_message is treated as destructive (interactive confirm)", () => {
    makeHub();
    const { DESTRUCTIVE_TOOLS } = require("../src/tools");
    assert.ok(DESTRUCTIVE_TOOLS.has("send_message"));
  });
});

describe("vision read-attach feeds from the mail tools", () => {
  it("bodiesTextForVision extracts mail bodies from tool results", () => {
    assert.equal(mt.bodiesTextForVision({ success: true, messages: [{ body: "a" }, { body: "b" }] }), "a\nb");
    assert.equal(mt.bodiesTextForVision({ success: true, body: "solo" }), "solo");
    assert.equal(mt.bodiesTextForVision({ success: false, error: "x" }), "");
    assert.equal(mt.bodiesTextForVision(null), "");
  });
});
