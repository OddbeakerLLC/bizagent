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
chmod +x "$TMP/fw/scripts/"*.sh 2>/dev/null || true
echo 'dispatch {{slug}}' >"$TMP/fw/templates/dispatch.md.template"
echo 'FRAMEWORK_DOC_NEW' >"$TMP/fw/docs/ARCHITECTURE.md"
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

echo "  ok: factory-reset"
