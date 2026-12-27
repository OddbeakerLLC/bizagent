#!/usr/bin/env bash
# test-factory-reset.sh — structural + dry sandbox checks for factory-reset.sh
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fail() { echo "  FAIL: $1"; exit 1; }

SCRIPT="$ROOT/scripts/factory-reset.sh"
[ -x "$SCRIPT" ] || fail "scripts/factory-reset.sh missing or not executable"

bash -n "$SCRIPT" || fail "factory-reset.sh bash -n failed"

grep -q "repair" "$SCRIPT" || fail "missing repair mode"
grep -q "restore-ops" "$SCRIPT" || fail "missing restore-ops mode"
grep -q "nuke" "$SCRIPT" || fail "missing nuke mode"
grep -q "control-plane" "$SCRIPT" || fail "repair should mention control-plane"
grep -q "registry.json" "$SCRIPT" || fail "should preserve/mention registry.json"
grep -q "BACKUPS\|backups" "$SCRIPT" || fail "should create backups under .bizagent/backups"

# docs/ merge restore: declared in both scripts (keep-in-sync rule) and the
# repair loop must actually branch on it.
grep -q "MERGE_PATHS" "$SCRIPT" || fail "factory-reset.sh missing MERGE_PATHS (docs merge restore)"
grep -q "MERGE_PATHS" "$ROOT/scripts/upgrade.sh" || fail "upgrade.sh missing MERGE_PATHS (keep-in-sync with factory-reset.sh)"
grep -q "copy_tree_merge" "$SCRIPT" || fail "factory-reset.sh missing copy_tree_merge implementation"

# package.json / package-lock.json merge restore: declared in both scripts
# (keep-in-sync rule), the merge helper exists, and the repair loop branches
# on it (hub-added deps must survive repair/upgrade instead of being wiped).
grep -q "MERGE_JSON_FILES" "$SCRIPT" || fail "factory-reset.sh missing MERGE_JSON_FILES (package.json merge restore)"
grep -q "MERGE_JSON_FILES" "$ROOT/scripts/upgrade.sh" || fail "upgrade.sh missing MERGE_JSON_FILES (keep-in-sync with factory-reset.sh)"
[ -f "$ROOT/scripts/merge-package-json.js" ] || fail "scripts/merge-package-json.js missing"
grep -q "merge-package-json.js" "$SCRIPT" || fail "factory-reset.sh repair loop does not invoke merge-package-json.js"

# Hub prompt fence (companion policy)
grep -q "user-gated" "$ROOT/control-plane/lib/hub-memory.js" \
  || fail "hub runtime prompt missing user-gated hub-mod fence"
grep -q "factory-reset" "$ROOT/control-plane/lib/hub-memory.js" \
  || fail "hub runtime prompt missing factory-reset pointer"

# Sandbox repair using local public-ish tree as --source (this repo's control-plane)
TMP="$(mktemp -d "${TMPDIR:-/tmp}/ba-factory-test-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# Minimal fake hub with ops data we must keep
mkdir -p "$TMP/hub/agents/alpha/inbox" "$TMP/hub/journal" "$TMP/hub/.bizagent" "$TMP/hub/logs"
echo '{"org":"Test","products":[{"slug":"alpha","name":"Alpha","agent_name":"Agent A","projects":[]}]}' \
  >"$TMP/hub/registry.json"
echo 'KEEP_ME_CLI' >"$TMP/hub/cli.json"
echo 'ops-journal' >"$TMP/hub/journal/keep.md"
echo 'agent-standing' >"$TMP/hub/agents/alpha/agent.md"
# Deliberately broken/old control-plane marker
mkdir -p "$TMP/hub/control-plane/public" "$TMP/hub/scripts" "$TMP/hub/templates" "$TMP/hub/docs"
echo 'BROKEN_CP' >"$TMP/hub/control-plane/public/app.js"
echo 'old' >"$TMP/hub/scripts/old-only.sh"
# docs/: one framework doc (stale content, must be restored to upstream) and
# one operator-created doc (must survive repair — regression for the
# rsync --delete wipe that destroyed operator docs on every repair/upgrade).
echo 'FRAMEWORK_DOC_OLD' >"$TMP/hub/docs/ARCHITECTURE.md"
echo 'OPERATOR_DOC_KEEP_ME' >"$TMP/hub/docs/2026-11-22-operator-story.md"
# Local overlay preserve: a private-only module (present in the hub, absent
# from the framework source) listed in .bizagent/overlay-preserve.txt must
# survive repair's rsync --delete; an unlisted sibling must be wiped.
mkdir -p "$TMP/hub/control-plane/lib"
echo 'OVERLAY_MODULE_KEEP' >"$TMP/hub/control-plane/lib/overlay-module.js"
echo 'OVERLAY_UNLISTED_WIPE' >"$TMP/hub/control-plane/lib/unlisted-module.js"
printf '# private-only overlay paths (one hub-relative path per line)\ncontrol-plane/lib/overlay-module.js\n' >"$TMP/hub/.bizagent/overlay-preserve.txt"

# Framework source: subset of real hub
mkdir -p "$TMP/fw/control-plane/public" "$TMP/fw/scripts" "$TMP/fw/templates" "$TMP/fw/tests" "$TMP/fw/docs"
echo 'GOOD_CP' >"$TMP/fw/control-plane/public/app.js"
echo '#!/bin/bash' >"$TMP/fw/scripts/factory-reset.sh"
cp "$ROOT/scripts/factory-reset.sh" "$TMP/fw/scripts/factory-reset.sh"
cp "$ROOT/scripts/merge-package-json.js" "$TMP/fw/scripts/merge-package-json.js"
chmod +x "$TMP/fw/scripts/"*.sh 2>/dev/null || true
echo 'dispatch {{slug}}' >"$TMP/fw/templates/dispatch.md.template"
echo 'FRAMEWORK_DOC_NEW' >"$TMP/fw/docs/ARCHITECTURE.md"
# package.json / package-lock.json: framework source ships its own deps; the
# hub additionally carries an operator-added dep (the regression: wipe-and-copy
# used to drop it on every repair). Framework version wins the express conflict.
cat >"$TMP/fw/package.json" <<'EOF'
{
  "name": "bizagent",
  "dependencies": {
    "express": "^9.9.9"
  }
}
EOF
cat >"$TMP/fw/package-lock.json" <<'EOF'
{
  "name": "bizagent",
  "lockfileVersion": 3,
  "packages": {
    "": {
      "name": "bizagent",
      "dependencies": {
        "express": "^9.9.9"
      }
    },
    "node_modules/express": {
      "version": "9.9.9"
    }
  }
}
EOF
cat >"$TMP/hub/package.json" <<'EOF'
{
  "name": "hub",
  "_operator_note": "hub-added deps below survive repair (merge restore)",
  "dependencies": {
    "express": "^4.21.2",
    "imapflow": "^2.15.1"
  }
}
EOF
cat >"$TMP/hub/package-lock.json" <<'EOF'
{
  "name": "hub",
  "lockfileVersion": 3,
  "packages": {
    "": {
      "name": "hub",
      "dependencies": {
        "express": "^4.21.2",
        "imapflow": "^2.15.1"
      }
    },
    "node_modules/express": {
      "version": "4.21.2"
    },
    "node_modules/imapflow": {
      "version": "2.15.1"
    }
  }
}
EOF
# Provide hub-memory so regen can load if node path exists — optional
mkdir -p "$TMP/fw/control-plane/lib"
# Minimal stub so require doesn't crash badly if called — copy real if small enough
cp "$ROOT/control-plane/lib/hub-memory.js" "$TMP/fw/control-plane/lib/hub-memory.js"
cp "$ROOT/control-plane/lib/config.js" "$TMP/fw/control-plane/lib/config.js" 2>/dev/null || true
cp "$ROOT/control-plane/lib/log.js" "$TMP/fw/control-plane/lib/log.js" 2>/dev/null || true

# Point hub scripts at copy of factory-reset that uses --source
cp "$ROOT/scripts/factory-reset.sh" "$TMP/hub/scripts/factory-reset.sh"
chmod +x "$TMP/hub/scripts/factory-reset.sh"
# Stub control-plane.sh so stop/start no-op
cat >"$TMP/hub/scripts/control-plane.sh" <<'STUB'
#!/usr/bin/env bash
echo "stub control-plane $*"
exit 0
STUB
chmod +x "$TMP/hub/scripts/control-plane.sh"

bash "$TMP/hub/scripts/factory-reset.sh" repair \
  --hub "$TMP/hub" \
  --source "$TMP/fw" \
  --yes \
  --no-restart \
  || fail "repair failed in sandbox"

grep -q 'GOOD_CP' "$TMP/hub/control-plane/public/app.js" \
  || fail "repair did not restore control-plane app.js"
grep -q 'KEEP_ME_CLI' "$TMP/hub/cli.json" \
  || fail "repair clobbered cli.json"
grep -q 'ops-journal' "$TMP/hub/journal/keep.md" \
  || fail "repair clobbered journal"
grep -q 'agent-standing' "$TMP/hub/agents/alpha/agent.md" \
  || fail "repair clobbered agent.md"
# docs/ merge restore: framework doc restored to upstream state…
grep -q 'FRAMEWORK_DOC_NEW' "$TMP/hub/docs/ARCHITECTURE.md" \
  || fail "repair did not restore framework docs/ARCHITECTURE.md to upstream state"
grep -q 'FRAMEWORK_DOC_OLD' "$TMP/hub/docs/ARCHITECTURE.md" \
  && fail "stale framework doc content survived repair"
# …while the operator-created doc survives (no --delete wipe).
grep -q 'OPERATOR_DOC_KEEP_ME' "$TMP/hub/docs/2026-11-22-operator-story.md" \
  || fail "repair deleted operator-created docs/ file (merge restore regression)"
[[ -d "$TMP/hub/.bizagent/backups" ]] \
  || fail "repair did not create .bizagent/backups"
ls "$TMP/hub/.bizagent/backups"/factory-reset-repair-* >/dev/null 2>&1 \
  || fail "no repair backup directory"
# Overlay preserve: listed private-only module survives the framework wipe…
grep -q 'OVERLAY_MODULE_KEEP' "$TMP/hub/control-plane/lib/overlay-module.js" \
  || fail "repair deleted a preserve-listed overlay module"
# …and the preserve list is the only escape — unlisted framework-path files go.
[[ ! -e "$TMP/hub/control-plane/lib/unlisted-module.js" ]] \
  || fail "repair kept an unlisted control-plane file (preserve list not the only escape)"

# package.json merge restore: framework deps win conflicts, hub-added deps
# survive (regression for the wipe-and-copy that dropped operator deps on
# every repair/upgrade).
grep -q '"express": "\^9.9.9"' "$TMP/hub/package.json" \
  || fail "repair did not restore framework package.json dep (framework must win conflicts)"
grep -q '"imapflow"' "$TMP/hub/package.json" \
  || fail "repair wiped a hub-added dependency from package.json (merge restore regression)"
grep -q '"_operator_note"' "$TMP/hub/package.json" \
  || fail "repair lost a hub-only package.json top-level key (merge must preserve hub-only keys)"
# package-lock.json merge restore: hub-only lock entries + root deps survive,
# framework entries win conflicts.
node -e '
  const lock = require(process.argv[1]);
  const pkgs = lock.packages || {};
  if (!pkgs["node_modules/imapflow"]) { console.error("hub-only lock entry wiped"); process.exit(1); }
  if (!pkgs[""] || !pkgs[""].dependencies || !pkgs[""].dependencies.imapflow) { console.error("root lock deps lost hub-added dep"); process.exit(1); }
  if (pkgs["node_modules/express"].version !== "9.9.9") { console.error("framework lock entry did not win conflict"); process.exit(1); }
' "$TMP/hub/package-lock.json" \
  || fail "package-lock.json merge restore broken"

# Ops .gitignore: repair must restore the OPS_HUB_GITIGNORE section (the fake
# hub and the framework source both start without a .gitignore).
grep -q 'OPS_HUB_GITIGNORE' "$TMP/hub/.gitignore" \
  || fail "repair did not restore ops .gitignore section"
grep -q '!registry.json' "$TMP/hub/.gitignore" \
  || fail "ops .gitignore section missing registry override"
# Idempotent: a second repair must not duplicate the section. (The first
# repair's rsync --delete removed the stub control-plane.sh — restore it so
# the CP probe in the second run works.)
cat >"$TMP/hub/scripts/control-plane.sh" <<'STUB'
#!/usr/bin/env bash
echo "stub control-plane $*"
exit 0
STUB
chmod +x "$TMP/hub/scripts/control-plane.sh"
bash "$TMP/hub/scripts/factory-reset.sh" repair \
  --hub "$TMP/hub" \
  --source "$TMP/fw" \
  --yes \
  --no-restart \
  || fail "second repair failed in sandbox"
[[ "$(grep -c 'OPS_HUB_GITIGNORE' "$TMP/hub/.gitignore")" -eq 1 ]] \
  || fail "repair duplicated OPS_HUB_GITIGNORE section"

# --- Git-aware 3-way merge + divergence report (git hub + git upstream) ---
# Sandbox: hub repo = "old framework" base commit; upstream = clone with new
# commits; hub also carries local commits. Classification expected:
#   shared.js     — both changed (different regions) → clean 3-way merge
#   diverged.js   — both changed (same region)       → conflict markers (non-interactive)
#   local-only.js — hub-only tracked file            → preserved
#   clean.js      — hub unchanged                    → upstream applies
GITTMP="$TMP/git"
mkdir -p "$GITTMP/hub/control-plane/lib" "$GITTMP/hub/scripts" "$GITTMP/hub/.bizagent"
cat >"$GITTMP/hub/registry.json" <<'EOF'
{"org":"Git","products":[{"slug":"alpha","name":"Alpha","agent_name":"Agent A","projects":[]}]}
EOF
echo 'KEEP_ME_CLI' >"$GITTMP/hub/cli.json"
printf 'A\nB\nC\n' >"$GITTMP/hub/control-plane/lib/shared.js"
printf 'X\n' >"$GITTMP/hub/control-plane/lib/diverged.js"
printf 'local-only module\n' >"$GITTMP/hub/control-plane/lib/local-only.js"
printf 'clean base\n' >"$GITTMP/hub/control-plane/lib/clean.js"
git -C "$GITTMP/hub" init -q -b main
git -C "$GITTMP/hub" -c user.email=t@t -c user.name=t add -A
git -C "$GITTMP/hub" -c user.email=t@t -c user.name=t commit -qm base
git clone -q "$GITTMP/hub" "$GITTMP/fw"
# Upstream changes: shared.js top region, diverged.js same line, clean.js.
printf 'A2\nB\nC\n' >"$GITTMP/fw/control-plane/lib/shared.js"
printf 'X-up\n'    >"$GITTMP/fw/control-plane/lib/diverged.js"
printf 'clean upstream\n' >"$GITTMP/fw/control-plane/lib/clean.js"
git -C "$GITTMP/fw" -c user.email=t@t -c user.name=t commit -qam upstream
# Hub local changes: shared.js bottom region, diverged.js same line, plus a
# hub-only tracked file.
printf 'A\nB\nC2\n' >"$GITTMP/hub/control-plane/lib/shared.js"
printf 'X-local\n'  >"$GITTMP/hub/control-plane/lib/diverged.js"
printf 'hub extra\n' >"$GITTMP/hub/control-plane/lib/hub-extra.js"
git -C "$GITTMP/hub" -c user.email=t@t -c user.name=t add -A
git -C "$GITTMP/hub" -c user.email=t@t -c user.name=t commit -qm local
cp "$ROOT/scripts/factory-reset.sh" "$GITTMP/hub/scripts/factory-reset.sh"
chmod +x "$GITTMP/hub/scripts/factory-reset.sh"
cat >"$GITTMP/hub/scripts/control-plane.sh" <<'STUB'
#!/usr/bin/env bash
echo "stub control-plane $*"
exit 0
STUB
chmod +x "$GITTMP/hub/scripts/control-plane.sh"
GITLOG="$GITTMP/repair.log"
bash "$GITTMP/hub/scripts/factory-reset.sh" repair \
  --hub "$GITTMP/hub" \
  --source "$GITTMP/fw" \
  --yes --no-restart >"$GITLOG" 2>&1 \
  || { cat "$GITLOG"; fail "git-sandbox repair failed"; }
grep -q 'A2' "$GITTMP/hub/control-plane/lib/shared.js" \
  || fail "3-way merge lost the upstream change (shared.js)"
grep -q 'C2' "$GITTMP/hub/control-plane/lib/shared.js" \
  || fail "3-way merge lost the local change (shared.js)"
grep -q 'local-only module' "$GITTMP/hub/control-plane/lib/local-only.js" \
  || fail "local-only tracked file was wiped by repair"
grep -q 'hub extra' "$GITTMP/hub/control-plane/lib/hub-extra.js" \
  || fail "hub-only tracked file was wiped by repair"
grep -q 'clean upstream' "$GITTMP/hub/control-plane/lib/clean.js" \
  || fail "clean file did not take the upstream change"
grep -q '<<<<<<<' "$GITTMP/hub/control-plane/lib/diverged.js" \
  || fail "diverged file was silently overwritten instead of conflict-marked"
grep -q 'X-local' "$GITTMP/hub/control-plane/lib/diverged.js" \
  && grep -q 'X-up' "$GITTMP/hub/control-plane/lib/diverged.js" \
  || fail "conflict markers missing both sides"
grep -q 'DIVERGENCE WARNING' "$GITLOG" \
  || fail "divergence report did not warn about diverged files"
grep -q 'diverged: control-plane/lib/diverged.js' "$GITLOG" \
  || fail "divergence report did not list the diverged file"
grep -q 'local commits preserved' "$GITLOG" \
  || fail "divergence report/restore did not log preserved local-only files"

# Interactive per-file choice: keep local / take upstream (default merge).
mk_stub_cp() {
  # Each repair restores scripts/ from the (old) upstream source, which
  # replaces the script under test — put the fresh copy + CP stub back.
  cp "$ROOT/scripts/factory-reset.sh" "$GITTMP/hub/scripts/factory-reset.sh"
  chmod +x "$GITTMP/hub/scripts/factory-reset.sh"
  cat >"$GITTMP/hub/scripts/control-plane.sh" <<'STUB'
#!/usr/bin/env bash
echo "stub control-plane $*"
exit 0
STUB
  chmod +x "$GITTMP/hub/scripts/control-plane.sh"
}
# Resolve the conflict to the local side, then ask to KEEP local.
printf 'X-local\n' >"$GITTMP/hub/control-plane/lib/diverged.js"
git -C "$GITTMP/hub" -c user.email=t@t -c user.name=t commit -qam resolve-local
mk_stub_cp
printf 'k\n' | BIZAGENT_DIVERGE_ASK=1 bash "$GITTMP/hub/scripts/factory-reset.sh" repair \
  --hub "$GITTMP/hub" --source "$GITTMP/fw" --yes --no-restart >"$GITLOG" 2>&1 \
  || { cat "$GITLOG"; fail "interactive keep-local repair failed"; }
grep -q 'X-local' "$GITTMP/hub/control-plane/lib/diverged.js" \
  || fail "keep-local choice did not keep the local version"
grep -q 'kept local version (operator choice)' "$GITLOG" \
  || fail "keep-local choice not logged"
# Now take upstream.
mk_stub_cp
printf 't\n' | BIZAGENT_DIVERGE_ASK=1 bash "$GITTMP/hub/scripts/factory-reset.sh" repair \
  --hub "$GITTMP/hub" --source "$GITTMP/fw" --yes --no-restart >"$GITLOG" 2>&1 \
  || { cat "$GITLOG"; fail "interactive take-upstream repair failed"; }
grep -q 'X-up' "$GITTMP/hub/control-plane/lib/diverged.js" \
  || fail "take-upstream choice did not apply the upstream version"
grep -q 'took upstream version (operator choice)' "$GITLOG" \
  || fail "take-upstream choice not logged"

# --- Unrelated histories: hub repo and framework repo share NO common ancestor ---
# Regression (2026-12-27): with no merge-base the old code produced an EMPTY
# base file, file_is_text() classified it as binary, and every diverging file
# took "binary — keeping the LOCAL version" — the upgrade reported success
# while applying nothing. Now: a synthetic hub-HEAD base applies stale
# upstream files, uncommitted local edits 3-way merge, hub-only tracked files
# survive (and are never deleted via the fake base), and the applied framework
# commit is recorded to .bizagent/framework-ref for the next run.
UNRTMP="$TMP/unrelated"
mkdir -p "$UNRTMP/hub/control-plane/lib" "$UNRTMP/hub/.bizagent" "$UNRTMP/fw/control-plane/lib"
cat >"$UNRTMP/hub/registry.json" <<'EOF'
{"org":"Unrelated","products":[{"slug":"alpha","name":"Alpha","agent_name":"Agent A","projects":[]}]}
EOF
echo 'KEEP_ME_CLI' >"$UNRTMP/hub/cli.json"
# Framework repo: its own root commit (no shared history with the hub repo).
printf 'stale v1\n' >"$UNRTMP/fw/control-plane/lib/stale.js"
printf 'base line\n' >"$UNRTMP/fw/control-plane/lib/dirty.js"
printf 'shared\n' >"$UNRTMP/fw/control-plane/lib/conflict.js"
git -C "$UNRTMP/fw" init -q -b main
git -C "$UNRTMP/fw" -c user.email=t@t -c user.name=t add -A
git -C "$UNRTMP/fw" -c user.email=t@t -c user.name=t commit -qm "framework history root"
# Hub repo: independent init → unrelated history. Committed files are the
# stale framework copies the hub "ran last".
printf 'stale v1\n' >"$UNRTMP/hub/control-plane/lib/stale.js"
printf 'base line\n' >"$UNRTMP/hub/control-plane/lib/dirty.js"
printf 'shared\n' >"$UNRTMP/hub/control-plane/lib/conflict.js"
printf 'hub-only module\n' >"$UNRTMP/hub/control-plane/lib/hub-only.js"
git -C "$UNRTMP/hub" init -q -b main
git -C "$UNRTMP/hub" -c user.email=t@t -c user.name=t add -A
git -C "$UNRTMP/hub" -c user.email=t@t -c user.name=t commit -qm "hub ops history (unrelated)"
# Upstream moves ahead; hub gets UNCOMMITTED local edits (committed local
# edits are invisible to a synthetic hub-HEAD base — documented limitation).
printf 'stale v2\n' >"$UNRTMP/fw/control-plane/lib/stale.js"
printf 'base line\nupstream line\n' >"$UNRTMP/fw/control-plane/lib/dirty.js"
printf 'shared-up\n' >"$UNRTMP/fw/control-plane/lib/conflict.js"
git -C "$UNRTMP/fw" -c user.email=t@t -c user.name=t commit -qam "framework update"
printf 'base line\nlocal line\n' >"$UNRTMP/hub/control-plane/lib/dirty.js"
printf 'shared-local\n' >"$UNRTMP/hub/control-plane/lib/conflict.js"
cp "$ROOT/scripts/factory-reset.sh" "$UNRTMP/hub/scripts/factory-reset.sh" 2>/dev/null \
  || { mkdir -p "$UNRTMP/hub/scripts" && cp "$ROOT/scripts/factory-reset.sh" "$UNRTMP/hub/scripts/factory-reset.sh"; }
chmod +x "$UNRTMP/hub/scripts/factory-reset.sh"
cat >"$UNRTMP/hub/scripts/control-plane.sh" <<'STUB'
#!/usr/bin/env bash
echo "stub control-plane $*"
exit 0
STUB
chmod +x "$UNRTMP/hub/scripts/control-plane.sh"
UNRLOG="$UNRTMP/repair.log"
bash "$UNRTMP/hub/scripts/factory-reset.sh" repair \
  --hub "$UNRTMP/hub" \
  --source "$UNRTMP/fw" \
  --yes --no-restart >"$UNRLOG" 2>&1 \
  || { cat "$UNRLOG"; fail "unrelated-histories repair failed"; }
grep -q 'stale v2' "$UNRTMP/hub/control-plane/lib/stale.js" \
  || fail "unrelated histories: stale file did not take the upstream version (silent skip regression)"
grep -q 'local line' "$UNRTMP/hub/control-plane/lib/dirty.js" \
  && grep -q 'upstream line' "$UNRTMP/hub/control-plane/lib/dirty.js" \
  || fail "unrelated histories: uncommitted local edit + upstream change not merged (dirty.js)"
grep -q '<<<<<<<' "$UNRTMP/hub/control-plane/lib/conflict.js" \
  && grep -q 'shared-local' "$UNRTMP/hub/control-plane/lib/conflict.js" \
  && grep -q 'shared-up' "$UNRTMP/hub/control-plane/lib/conflict.js" \
  || fail "unrelated histories: add/add-style conflict not surfaced with markers (conflict.js)"
grep -q 'hub-only module' "$UNRTMP/hub/control-plane/lib/hub-only.js" \
  || fail "unrelated histories: hub-only tracked file was wiped"
grep -q 'binary — keeping the LOCAL' "$UNRLOG" \
  && fail "unrelated histories: empty base still classified as binary (silent skip path hit)"
grep -q 'APPROXIMATE merge base' "$UNRLOG" \
  || fail "unrelated histories: synthetic hub-HEAD base not logged loudly"
grep -q 'framework restore summary' "$UNRLOG" \
  || fail "unrelated histories: restore summary missing"
UNRREF="$(git -C "$UNRTMP/fw" rev-parse HEAD)"
[[ "$(cat "$UNRTMP/hub/.bizagent/framework-ref" 2>/dev/null)" == "$UNRREF" ]] \
  || fail "unrelated histories: applied framework commit not recorded to .bizagent/framework-ref"
# Second run: the recorded framework commit is now the merge base (no
# synthetic approximation) and the next upstream change still applies.
printf 'stale v3\n' >"$UNRTMP/fw/control-plane/lib/stale.js"
git -C "$UNRTMP/fw" -c user.email=t@t -c user.name=t commit -qam "framework update 2"
bash "$UNRTMP/hub/scripts/factory-reset.sh" repair \
  --hub "$UNRTMP/hub" \
  --source "$UNRTMP/fw" \
  --yes --no-restart >"$UNRLOG" 2>&1 \
  || { cat "$UNRLOG"; fail "unrelated-histories second repair failed"; }
grep -q 'recorded last-applied framework commit' "$UNRLOG" \
  || fail "second repair did not use the recorded framework ref as merge base"
grep -q 'stale v3' "$UNRTMP/hub/control-plane/lib/stale.js" \
  || fail "second repair did not apply the next upstream change via the recorded base"
grep -q 'local line' "$UNRTMP/hub/control-plane/lib/dirty.js" \
  || fail "second repair lost the merged local edit"
grep -q 'hub-only module' "$UNRTMP/hub/control-plane/lib/hub-only.js" \
  || fail "second repair wiped the hub-only tracked file"

echo "  ok: factory-reset"
