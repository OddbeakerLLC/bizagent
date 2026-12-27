#!/usr/bin/env bash
# test-tts-normalize.sh — TTS spoken-form normalization hallucination guards.
# Incident 2026-12-27: the console spoke a ~70-second invented reply instead of
# the two-sentence ```tts fence summary. The /api/tts/normalize rewrite tripled
# the summary, passed the old 3x length cap, and invented shell commands the
# summary never contained; the client spoke the rewrite verbatim. Guards:
# server-side plausibleRewrite (tighter cap + markdown-structure rejection) and
# a client-side mirror in app.js normalizeSummarySpeech.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

[ -f "$ROOT/control-plane/lib/tts-normalize.js" ] || fail "tts-normalize.js missing"
# Client-side defense-in-depth guard must exist in the console speak path.
grep -q 'normalize rejected (unfaithful rewrite)' "$ROOT/control-plane/public/app.js" \
  || fail "app.js normalizeSummarySpeech missing the unfaithful-rewrite guard"
grep -qF '/```/.test(out)' "$ROOT/control-plane/public/app.js" \
  || fail "app.js normalize guard must reject fenced markdown rewrites"

# Functional tests for the server-side guard.
node - "$ROOT/control-plane/lib/tts-normalize.js" <<'EOF' || fail "plausibleRewrite functional tests failed"
const { plausibleRewrite } = require(process.argv[2]);

// The real incident shape: 195-char fence summary in, ~604-char invented
// "full reply" out (3.1x — passed the old 3x+120 cap, must now be rejected).
const summary =
  "Same recipe as the 9B: create a Modelfile that sets num_ctx to 32768 and " +
  "build a 32K variant of qwen2.5:7b from it. Three commands on the Jobe " +
  "device and you're ready for me to restart the suite.";
if (summary.length !== 195) throw new Error("fixture length drifted: " + summary.length);
const hallucination =
  "Here's the model file and the three commands for the Jobe device. " +
  "Modelfile, save as modelfile.qwen7b32k: From qwen2.5:7b, PARAMETER " +
  "num_ctx 32768. Three commands. One, create the model file: cat greater " +
  "than modelfile.qwen7b32k EOF From qwen2.5:7b PARAMETER num_ctx 32768 EOF. " +
  "Two, build the variant: ollama create qwen2.5:7b-32k dash f modelfile " +
  "qwen7b32k. Three, verify it's registered and pullable: ollama list grep " +
  "qwen2.5. Once that's done, qwen2.5:7b-32k will show in the list and you " +
  "can point the suite at it. Ready when you are.";
if (hallucination.length !== 538) throw new Error("fixture length drifted: " + hallucination.length);
// The old guard (3x + 120 = 705) let this through; the tightened 2x + 120 cap
// (510) must reject it.
if (hallucination.length >= summary.length * 3 + 120) {
  throw new Error("fixture no longer reproduces the old-cap escape");
}
if (plausibleRewrite(summary, hallucination)) {
  throw new Error("3x invented expansion passed the guard");
}

// A faithful spoken-form rewrite passes (real Venice GLM output shape).
const faithful =
  "Same recipe as the nine B: create a Modelfile that sets num underscore " +
  "c t x to thirty-two thousand seven hundred sixty-eight and build a " +
  "thirty-two K variant of qwen two point five colon seven B from it. Three " +
  "commands on the Jobe device and you're ready for me to restart the suite.";
if (!plausibleRewrite(summary, faithful)) {
  throw new Error("faithful spoken-form rewrite rejected");
}

// Markdown structure in the output that the prose input lacks → reject.
if (plausibleRewrite(summary, faithful + "\n```bash\nollama create x\n```")) {
  throw new Error("fenced-code rewrite accepted for prose input");
}
if (plausibleRewrite(summary, "**Bold claim.** " + faithful)) {
  throw new Error("bold-marker rewrite accepted for prose input");
}
// ...but the same structure is allowed when the input genuinely has it.
if (!plausibleRewrite("**Bold input.** text", "**Bold input.** text")) {
  throw new Error("structure-preserving rewrite rejected");
}

// Empty output → reject.
if (plausibleRewrite(summary, "   ")) throw new Error("empty rewrite accepted");

// Short number-heavy inputs still normalize: the 400-char floor protects
// legitimate expansions like "1 2 3" → "one two three".
if (!plausibleRewrite("1 2 3", "one two three")) {
  throw new Error("short number-heavy rewrite rejected");
}
console.log("plausibleRewrite guards OK");
EOF
echo "test-tts-normalize: OK"
