const { describe, it } = require("node:test");
const assert = require("node:assert/strict");
const {
  MIN_REDACT_LENGTH,
  collectFormSecrets,
  extractFieldsBlocks,
  installConsoleScrubbing,
  looksLikeFormResponse,
  scrubSecrets,
} = require("../src/secret-scrub");

const FORM_JSON = [
  "{",
  '  "form_id": "859eb5529e79",',
  '  "agent": "synthetic-mining",',
  '  "button": "submit",',
  '  "fields": {',
  '    "api_key": "smk_9bf72315f8ef_AwyEI-RPKE1DMLHSAyx2cJeXL7OxR5uA",',
  '    "note": "test delegated key"',
  "  },",
  '  "submitted_at": "2026-12-20T05:41:54.000Z"',
  "}",
].join("\n");

describe("looksLikeFormResponse", () => {
  it("matches text carrying form_id + fields", () => {
    assert.equal(looksLikeFormResponse(FORM_JSON), true);
  });
  it("ignores ordinary tool output", () => {
    assert.equal(looksLikeFormResponse("total 24\n-rw-r--r-- file.txt"), false);
    assert.equal(looksLikeFormResponse('{"form_id": "x"}'), false);
  });
});

describe("extractFieldsBlocks", () => {
  it("extracts a pretty-printed fields object", () => {
    const blocks = extractFieldsBlocks(FORM_JSON);
    assert.equal(blocks.length, 1);
    const parsed = JSON.parse(blocks[0]);
    assert.equal(parsed.api_key, "smk_9bf72315f8ef_AwyEI-RPKE1DMLHSAyx2cJeXL7OxR5uA");
  });
  it("is string-aware: braces inside values do not derail matching", () => {
    const tricky = '{"form_id":"a","fields":{"k":"va{l}ue"}}';
    const blocks = extractFieldsBlocks(tricky);
    assert.equal(blocks.length, 1);
    assert.equal(JSON.parse(blocks[0]).k, "va{l}ue");
  });
});

describe("collectFormSecrets + scrubSecrets", () => {
  it("redacts field values echoed in later output (shell tool result shape)", () => {
    collectFormSecrets({
      success: true,
      command: "scripts/form-answer.sh 859eb5529e79",
      stdout: FORM_JSON,
      stderr: "",
    });
    const thinking = 'Thinking: The form response contains a key: smk_9bf72315f8ef_AwyEI-RPKE1DMLHSAyx2cJeXL7OxR5uA and a note.';
    const scrubbed = scrubSecrets(thinking);
    assert.equal(scrubbed.includes("smk_9bf72315f8ef"), false);
    assert.match(scrubbed, /\[REDACTED\]/);
    // Non-secret context survives.
    assert.match(scrubbed, /The form response contains a key/);
  });

  it("collects from read_file-style results (content string)", () => {
    collectFormSecrets({ success: true, content: '{"form_id":"b","fields":{"token":"tok_abcdef123456"}}' });
    assert.equal(scrubSecrets("token=tok_abcdef123456"), "token=[REDACTED]");
  });

  it("ignores results without a form shape", () => {
    const before = scrubSecrets("nothing collected yet");
    collectFormSecrets({ success: true, stdout: "just some output" });
    assert.equal(scrubSecrets("nothing collected yet"), before);
  });

  it("does not redact values shorter than the floor", () => {
    collectFormSecrets({ success: true, stdout: '{"form_id":"c","fields":{"pin":"1234"}}' });
    assert.equal(scrubSecrets("pin=1234"), "pin=1234");
    assert.equal(MIN_REDACT_LENGTH, 6);
  });

  it("handles boolean/number field values without throwing", () => {
    collectFormSecrets({ success: true, stdout: '{"form_id":"d","fields":{"flag":true,"n":42,"s":"longenoughvalue"}}' });
    assert.equal(scrubSecrets("longenoughvalue"), "[REDACTED]");
  });
});

describe("installConsoleScrubbing", () => {
  it("routes console.log through the scrubber and is idempotent", () => {
    collectFormSecrets({ success: true, stdout: '{"form_id":"e","fields":{"secret_value":"supersecretvalue99"}}' });
    const origWrite = process.stdout.write.bind(process.stdout);
    let captured = "";
    process.stdout.write = (chunk) => {
      captured += String(chunk);
      return true;
    };
    try {
      installConsoleScrubbing();
      installConsoleScrubbing(); // second call must be a no-op
      console.log("Thinking: the key is supersecretvalue99 ok");
    } finally {
      process.stdout.write = origWrite;
    }
    assert.equal(captured.includes("supersecretvalue99"), false);
    assert.match(captured, /\[REDACTED\]/);
  });
});