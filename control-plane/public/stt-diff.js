/**
 * STT edit-diff: extract word corrections from a user's edit of STT output.
 *
 * Shared browser + Node (UMD): the console mic flow uses it to detect what
 * the user corrected right after dictation inserted text; the control-plane
 * lib/tests require the same implementation so there is one source of truth.
 *
 * Word-level LCS diff of original vs edited text; consecutive replaced word
 * runs become {said, meant} substitution pairs. Insertions/deletions are
 * ignored — a dictionary entry needs a misheard phrase to replace.
 */
(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory();
  else root.sttDiff = factory();
})(typeof globalThis !== "undefined" ? globalThis : this, function () {
  "use strict";

  /** Words shorter than this are noise (typos, "a", "I"). */
  var MIN_WORD_LEN = 2;
  var MAX_WORDS = 400;

  function tokenize(text) {
    return String(text || "").split(/\s+/).filter(Boolean).slice(0, MAX_WORDS);
  }

  function trimEdgePunct(word) {
    return String(word || "").replace(/^[^\w]+|[^\w]+$/g, "").trim();
  }

  /**
   * Diff original (STT output) against edited (what the user typed).
   * @returns Array<{said: string, meant: string}> substitution pairs.
   */
  function extractCorrections(original, edited) {
    var a = tokenize(original);
    var b = tokenize(edited);
    if (!a.length || !b.length) return [];
    var n = a.length;
    var m = b.length;
    // LCS DP table.
    var dp = [];
    for (var row = 0; row <= n; row++) dp.push(new Uint16Array(m + 1));
    for (var i = n - 1; i >= 0; i--) {
      for (var j = m - 1; j >= 0; j--) {
        dp[i][j] = a[i].toLowerCase() === b[j].toLowerCase()
          ? dp[i + 1][j + 1] + 1
          : Math.max(dp[i + 1][j], dp[i][j + 1]);
      }
    }
    var pairs = [];
    var saidRun = [];
    var meantRun = [];
    var flush = function () {
      if (saidRun.length && meantRun.length) {
        var said = trimEdgePunct(saidRun.join(" "));
        var meant = trimEdgePunct(meantRun.join(" "));
        if (
          said && meant &&
          said.length >= MIN_WORD_LEN && meant.length >= MIN_WORD_LEN &&
          said.toLowerCase() !== meant.toLowerCase()
        ) {
          pairs.push({ said: said, meant: meant });
        }
      }
      saidRun = [];
      meantRun = [];
    };
    var x = 0;
    var y = 0;
    while (x < n && y < m) {
      if (a[x].toLowerCase() === b[y].toLowerCase()) {
        flush();
        x += 1;
        y += 1;
      } else if (dp[x + 1][y] >= dp[x][y + 1]) {
        saidRun.push(a[x]);
        x += 1;
      } else {
        meantRun.push(b[y]);
        y += 1;
      }
    }
    while (x < n) saidRun.push(a[x++]);
    while (y < m) meantRun.push(b[y++]);
    flush();
    return pairs;
  }

  /**
   * Keep only corrections whose `said` phrase occurs in the STT-inserted
   * text (so edits to the user's earlier typed words are not learned).
   */
  function correctionsFromSttInsert(pairs, sttText) {
    var hay = String(sttText || "").replace(/\s+/g, " ").toLowerCase();
    if (!hay) return [];
    return pairs.filter(function (p) { return hay.indexOf(p.said.toLowerCase()) !== -1; });
  }

  return {
    MIN_WORD_LEN: MIN_WORD_LEN,
    tokenize: tokenize,
    extractCorrections: extractCorrections,
    correctionsFromSttInsert: correctionsFromSttInsert,
  };
});
