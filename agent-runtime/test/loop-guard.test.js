const { describe, it } = require("node:test");
const assert = require("node:assert/strict");
const {
  toolCallSignature,
  loopGuardThresholds,
  loopEscalationTemperature,
  periodicToolLoop,
  maxIterations,
  LOOP_NUDGE_TEXT,
  LOOP_STRIDE_NUDGE_TEXT,
  LOOP_ESCALATE_TEXT,
} = require("../src/index");

describe("toolCallSignature", () => {
  it("is stable for identical name + args regardless of key order", () => {
    const a = toolCallSignature("grep_search", { pattern: "x", path: "y" });
    const b = toolCallSignature("grep_search", { path: "y", pattern: "x" });
    assert.equal(a, b);
  });

  it("differs when args differ", () => {
    const a = toolCallSignature("grep_search", { pattern: "x" });
    const b = toolCallSignature("grep_search", { pattern: "y" });
    assert.notEqual(a, b);
  });

  it("differs when tool name differs", () => {
    const a = toolCallSignature("grep_search", { pattern: "x" });
    const b = toolCallSignature("read_file", { pattern: "x" });
    assert.notEqual(a, b);
  });

  it("handles unparseable / non-object args without throwing", () => {
    assert.doesNotThrow(() => toolCallSignature("t", null));
    assert.doesNotThrow(() => toolCallSignature("t", "raw"));
    assert.notEqual(toolCallSignature("t", null), toolCallSignature("t", "raw"));
  });
});

describe("loopGuardThresholds", () => {
  it("defaults to nudge=3 stop=5", () => {
    const savedNudge = process.env.BIZAGENT_AGENT_LOOP_NUDGE;
    const savedStop = process.env.BIZAGENT_AGENT_LOOP_STOP;
    delete process.env.BIZAGENT_AGENT_LOOP_NUDGE;
    delete process.env.BIZAGENT_AGENT_LOOP_STOP;
    try {
      assert.deepEqual(loopGuardThresholds(), { nudge: 3, stop: 5 });
    } finally {
      if (savedNudge != null) process.env.BIZAGENT_AGENT_LOOP_NUDGE = savedNudge;
      if (savedStop != null) process.env.BIZAGENT_AGENT_LOOP_STOP = savedStop;
    }
  });

  it("honors env overrides and clamps to sane bounds", () => {
    const savedNudge = process.env.BIZAGENT_AGENT_LOOP_NUDGE;
    const savedStop = process.env.BIZAGENT_AGENT_LOOP_STOP;
    try {
      process.env.BIZAGENT_AGENT_LOOP_NUDGE = "2";
      process.env.BIZAGENT_AGENT_LOOP_STOP = "7";
      assert.deepEqual(loopGuardThresholds(), { nudge: 2, stop: 7 });
      process.env.BIZAGENT_AGENT_LOOP_NUDGE = "bogus";
      process.env.BIZAGENT_AGENT_LOOP_STOP = "-4";
      assert.deepEqual(loopGuardThresholds(), { nudge: 3, stop: 3 });
    } finally {
      if (savedNudge != null) process.env.BIZAGENT_AGENT_LOOP_NUDGE = savedNudge;
      else delete process.env.BIZAGENT_AGENT_LOOP_NUDGE;
      if (savedStop != null) process.env.BIZAGENT_AGENT_LOOP_STOP = savedStop;
      else delete process.env.BIZAGENT_AGENT_LOOP_STOP;
    }
  });
});

describe("maxIterations (iteration cap + env-configurable ceiling)", () => {
  const KEYS = ["BIZAGENT_AGENT_MAX_ITERATIONS", "BIZAGENT_AGENT_MAX_ITERATIONS_CEILING"];
  const saved = Object.fromEntries(KEYS.map((k) => [k, process.env[k]]));
  const restore = () => {
    for (const k of KEYS) {
      if (saved[k] != null) process.env[k] = saved[k];
      else delete process.env[k];
    }
  };

  it("defaults to 100 with the default 120 ceiling", () => {
    try {
      for (const k of KEYS) delete process.env[k];
      assert.equal(maxIterations(), 100);
    } finally {
      restore();
    }
  });

  it("honors BIZAGENT_AGENT_MAX_ITERATIONS up to the ceiling", () => {
    try {
      process.env.BIZAGENT_AGENT_MAX_ITERATIONS = "200";
      delete process.env.BIZAGENT_AGENT_MAX_ITERATIONS_CEILING;
      assert.equal(maxIterations(), 120, "200 is silently truncated at the default 120 ceiling");
      process.env.BIZAGENT_AGENT_MAX_ITERATIONS_CEILING = "200";
      assert.equal(maxIterations(), 200, "ceiling env raises the clamp without code edits");
    } finally {
      restore();
    }
  });

  it("keeps the floor (5) and tolerates garbage env values", () => {
    try {
      process.env.BIZAGENT_AGENT_MAX_ITERATIONS = "2";
      delete process.env.BIZAGENT_AGENT_MAX_ITERATIONS_CEILING;
      assert.equal(maxIterations(), 5);
      process.env.BIZAGENT_AGENT_MAX_ITERATIONS = "bogus";
      assert.equal(maxIterations(), 100);
      process.env.BIZAGENT_AGENT_MAX_ITERATIONS_CEILING = "bogus";
      assert.equal(maxIterations(), 100);
      process.env.BIZAGENT_AGENT_MAX_ITERATIONS = "300";
      process.env.BIZAGENT_AGENT_MAX_ITERATIONS_CEILING = "not-a-number";
      assert.equal(maxIterations(), 120, "garbage ceiling falls back to the 120 default");
    } finally {
      restore();
    }
  });
});

describe("LOOP_NUDGE_TEXT", () => {
  it("tells the model to stop repeating and change approach", () => {
    assert.match(LOOP_NUDGE_TEXT, /Do NOT repeat it/);
    assert.match(LOOP_NUDGE_TEXT, /different approach/);
  });
});

describe("periodicToolLoop (stride-aware guard)", () => {
  const sig = (name, arg) => toolCallSignature(name, { arg });

  it("detects Mark's production period-3 cycle (read A, read B, ls, repeat)", () => {
    const a = sig("read_file", "journal-27");
    const b = sig("read_file", "journal-26");
    const c = sig("list_directory", ".");
    // Two full blocks = 6 entries is not yet min_periods(3) * 3 = 9.
    assert.equal(periodicToolLoop([a, b, c, a, b, c]), 0);
    assert.equal(periodicToolLoop([a, b, c, a, b, c, a, b]), 0);
    // Third block completes the engine-shaped detection.
    assert.equal(periodicToolLoop([a, b, c, a, b, c, a, b, c]), 3);
    // Still detected (and still period 3) as the cycle continues.
    assert.equal(periodicToolLoop([a, b, c, a, b, c, a, b, c, a, b, c]), 3);
  });

  it("detects period-2 cycles", () => {
    const a = sig("read_file", "a");
    const b = sig("execute_shell_command", "ls");
    assert.equal(periodicToolLoop([a, b, a, b]), 0);
    assert.equal(periodicToolLoop([a, b, a, b, a, b]), 2);
  });

  it("returns 0 for varied (non-periodic) sequences", () => {
    const sigs = [];
    for (let i = 0; i < 30; i++) sigs.push(sig("read_file", `file-${i}`));
    assert.equal(periodicToolLoop(sigs), 0);
  });

  it("returns 0 for short sequences", () => {
    const a = sig("read_file", "a");
    const b = sig("read_file", "b");
    assert.equal(periodicToolLoop([]), 0);
    assert.equal(periodicToolLoop([a]), 0);
    assert.equal(periodicToolLoop([a, b, a]), 0);
  });

  it("handles a back-to-back identical tail (period-1 territory) without crashing", () => {
    const a = sig("grep_search", "x");
    // Pure repetition also satisfies the k=2 check; the consecutive guard owns
    // this case, the stride check just must not misreport a larger period.
    const p = periodicToolLoop([a, a, a, a, a, a]);
    assert.ok(p === 2 || p === 0, `unexpected period ${p}`);
  });

  it("honors custom maxPeriod/minPeriods", () => {
    const a = sig("read_file", "a");
    const b = sig("read_file", "b");
    const c = sig("read_file", "c");
    assert.equal(periodicToolLoop([a, b, c, a, b, c], 8, 2), 3);
    assert.equal(periodicToolLoop([a, b, c, a, b, c], 2, 3), 0); // period 3 > maxPeriod 2
  });

  it("does not mutate or throw on non-array input", () => {
    assert.equal(periodicToolLoop(null), 0);
    assert.equal(periodicToolLoop(undefined), 0);
  });
});

describe("loop escalation", () => {
  it("escalation temperature defaults to 1.0 and honors env", () => {
    const saved = process.env.BIZAGENT_AGENT_LOOP_ESCALATION_TEMP;
    try {
      delete process.env.BIZAGENT_AGENT_LOOP_ESCALATION_TEMP;
      assert.equal(loopEscalationTemperature(), 1.0);
      process.env.BIZAGENT_AGENT_LOOP_ESCALATION_TEMP = "0.9";
      assert.equal(loopEscalationTemperature(), 0.9);
      process.env.BIZAGENT_AGENT_LOOP_ESCALATION_TEMP = "bogus";
      assert.equal(loopEscalationTemperature(), 1.0);
    } finally {
      if (saved != null) process.env.BIZAGENT_AGENT_LOOP_ESCALATION_TEMP = saved;
      else delete process.env.BIZAGENT_AGENT_LOOP_ESCALATION_TEMP;
    }
  });

  it("stride nudge and escalation texts describe the cycle and the raise", () => {
    assert.match(LOOP_STRIDE_NUDGE_TEXT, /fixed cycle/);
    assert.match(LOOP_STRIDE_NUDGE_TEXT, /summarize/);
    assert.match(LOOP_ESCALATE_TEXT, /temperature has been raised/);
    assert.match(LOOP_ESCALATE_TEXT, /summarize now/);
  });
});
