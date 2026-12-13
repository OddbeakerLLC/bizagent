#!/usr/bin/env node
'use strict';

/**
 * short-term-memory promote-and-wipe — nightly mechanical half (step 0f in
 * scripts/nightly.sh). Promotes short-term cards still inside the retention
 * window into knowledge-stack/promotions/<YYYY-MM>.md, then wipes the
 * short-term store. Idempotent; never throws (exit 0 with an error note on
 * unexpected failure so the nightly pass continues).
 */

const path = require('path');

function argValue(flag) {
  const idx = process.argv.indexOf(flag);
  return idx !== -1 ? process.argv[idx + 1] : '';
}

const hub = path.resolve(argValue('--hub') || process.cwd());
const { promoteAndWipeShortTerm } = require(path.join(__dirname, '..', 'control-plane', 'lib', 'short-term-memory'));

try {
  const result = promoteAndWipeShortTerm(hub);
  if (result && result.skipped) {
    console.log(`short-term: skipped (${result.skipped})`);
  } else {
    console.log(`short-term: promoted ${result.promoted} card(s), dropped ${result.dropped} expired card(s), store wiped`);
  }
} catch (err) {
  console.error(`short-term: promote-and-wipe failed: ${err && err.message ? err.message : err}`);
  process.exit(1);
}