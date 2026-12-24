#!/usr/bin/env node
/**
 * merge-package-json.js — framework-authoritative JSON merge for
 * package.json / package-lock.json during factory-reset repair / upgrade.
 *
 * Problem it fixes: the FRAMEWORK_PATHS restore is wipe-and-copy, so every
 * repair/upgrade replaced the hub's package.json with the framework's,
 * silently dropping dependencies the operator/agent added to the hub (e.g.
 * deps required by private-only overlay modules). The next start then fails
 * on the missing module, and the dep has to be re-added by hand after every
 * nightly repair.
 *
 * Usage: node merge-package-json.js <framework-file> <hub-file> <out-file>
 * Exit 0 = merged (out-file written). Exit 1 = usage/parse/IO error — the
 * caller (factory-reset.sh repair) falls back to a plain framework copy.
 *
 * Semantics (framework wins on conflict, hub-only keys preserved):
 *   - Top level: union of keys; the framework value wins shared keys.
 *   - Object-valued shared keys (dependencies, devDependencies, packages,
 *     the lock's legacy dependencies map, …) are merged the same way
 *     recursively: hub-only entries survive, framework entries win per-key.
 *   - Arrays and scalars: framework wins outright.
 *   - Works for package.json and package-lock.json v2/v3 (including the
 *     packages[""] root entry, so the merged lock stays consistent with the
 *     merged package.json; `npm install` reconciles the rest).
 */
'use strict';

const fs = require('fs');

function isObj(v) {
  return v !== null && typeof v === 'object' && !Array.isArray(v);
}

// base = framework (authoritative), overlay = hub (preserved where hub-only).
function mergeInto(base, overlay) {
  const out = Object.assign({}, overlay, base);
  for (const key of Object.keys(base)) {
    if (isObj(base[key]) && isObj(overlay[key])) {
      out[key] = mergeInto(base[key], overlay[key]);
    }
  }
  return out;
}

function main() {
  const args = process.argv.slice(2);
  if (args.length !== 3) {
    console.error('usage: merge-package-json.js <framework-file> <hub-file> <out-file>');
    return 1;
  }
  const [fwPath, hubPath, outPath] = args;
  let fw;
  let hub;
  try {
    fw = JSON.parse(fs.readFileSync(fwPath, 'utf8'));
  } catch (err) {
    console.error(`merge: cannot read/parse framework file ${fwPath}: ${err.message}`);
    return 1;
  }
  try {
    hub = JSON.parse(fs.readFileSync(hubPath, 'utf8'));
  } catch (err) {
    console.error(`merge: cannot read/parse hub file ${hubPath}: ${err.message}`);
    return 1;
  }
  if (!isObj(fw) || !isObj(hub)) {
    console.error('merge: both inputs must be JSON objects');
    return 1;
  }
  try {
    fs.writeFileSync(outPath, JSON.stringify(mergeInto(fw, hub), null, 2) + '\n');
  } catch (err) {
    console.error(`merge: cannot write ${outPath}: ${err.message}`);
    return 1;
  }
  return 0;
}

process.exit(main());
