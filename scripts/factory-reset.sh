#!/usr/bin/env bash
# factory-reset.sh — recover a wrecked operational hub without losing your company.
#
# Modes:
#   repair       Restore framework machinery (control-plane, scripts, templates, …)
#                Keep registry, agents, journals, company, KS, auth, mail, conversations.
#                Operator-added files in docs/ are preserved (merge restore).
#                Local overlay files listed in .bizagent/overlay-preserve.txt
#                (private-only modules) are stashed before the restore and
#                restored after — the framework wipe cannot delete them.
#   restore-ops  Restore ops paths from the hub's private git remote (origin) or a ref.
#   nuke         Dangerous full wipe of ops data + re-seed empty registry (requires confirm).
#
# Usage:
#   scripts/factory-reset.sh repair [--hub PATH] [--source PATH|URL] [--ref REF] [--yes] [--no-restart]
#   scripts/factory-reset.sh restore-ops [--hub PATH] [--ref REF] [--yes]
#   scripts/factory-reset.sh nuke --i-understand-this-deletes-ops [--hub PATH] [--yes]
#
# Framework source for repair (first match wins):
#   1. --source PATH or git URL
#   2. BIZAGENT_FRAMEWORK env (path or URL)
#   3. git remote named "framework" on the hub
#   4. Default public URL: https://github.com/OddbeakerLLC/bizagent.git
#
# Always creates a timestamped backup under <hub>/.bizagent/backups/ before changing files.
# Does not depend on a healthy control-plane UI — pure shell + git + rsync/cp.
set -euo pipefail

MODE="${1:-}"
shift || true

HUB=""
SOURCE=""
REF=""
YES=0
NO_RESTART=0
NUKE_OK=0
DEFAULT_FRAMEWORK_URL="https://github.com/OddbeakerLLC/bizagent.git"

usage() {
  sed -n '2,28p' "$0" | sed 's/^# \?//'
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --hub) HUB="${2:-}"; shift 2 ;;
    --source) SOURCE="${2:-}"; shift 2 ;;
    --ref) REF="${2:-}"; shift 2 ;;
    --yes|-y) YES=1; shift ;;
    --no-restart) NO_RESTART=1; shift ;;
    --i-understand-this-deletes-ops) NUKE_OK=1; shift ;;
    -h|--help) usage ;;
    *)
      echo "factory-reset: unknown argument: $1" >&2
      usage
      ;;
  esac
done

[[ -n "$MODE" ]] || usage
case "$MODE" in
  repair|restore-ops|nuke) ;;
  *) echo "factory-reset: mode must be repair|restore-ops|nuke" >&2; usage ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "$HUB" ]]; then
  HUB="$(cd "$SCRIPT_DIR/.." && pwd)"
else
  HUB="$(cd "$HUB" && pwd)"
fi

if [[ ! -d "$HUB" ]]; then
  echo "factory-reset: hub not found: $HUB" >&2
  exit 1
fi
if [[ ! -f "$HUB/registry.json" && "$MODE" != "nuke" ]]; then
  echo "factory-reset: no registry.json at $HUB (is this a built hub?)" >&2
  exit 1
fi

TS="$(date -u +%Y%m%dT%H%M%SZ)"
BACKUP_ROOT="$HUB/.bizagent/backups"
BACKUP_DIR="$BACKUP_ROOT/factory-reset-$MODE-$TS"
LOG_DIR="$HUB/logs"
LOG_FILE="$LOG_DIR/factory-reset-$TS.log"
mkdir -p "$BACKUP_ROOT" "$LOG_DIR"

log() { printf '%s\n' "$*" | tee -a "$LOG_FILE"; }
die() { log "ERROR: $*"; exit 1; }

confirm() {
  local prompt="$1"
  if [[ "$YES" -eq 1 ]]; then
    return 0
  fi
  if [[ ! -t 0 ]]; then
    die "non-interactive shell requires --yes"
  fi
  printf '%s [y/N] ' "$prompt"
  local ans
  read -r ans
  [[ "$ans" == "y" || "$ans" == "Y" || "$ans" == "yes" ]] || die "aborted"
}

# Paths restored from framework on repair / upgrade (relative to hub / source root).
# Keep in sync with scripts/upgrade.sh FRAMEWORK_PATHS.
# Never includes cli.json, registry.json, or other operator state.
# Exception: package.json / package-lock.json are merge-restored (see
# MERGE_JSON_FILES below) so hub-added dependencies survive repair/upgrade.
FRAMEWORK_PATHS=(
  control-plane
  scripts
  templates
  tests
  install
  docs
  agent-runtime
  llmapi.js
  cli.json.example
  registry.example.json
  package.json
  package-lock.json
  NIGHTLY.md
  WEEKLY.md
  AGENT.md
  README.md
  LICENSE
  deploy.sh
  viewlog.sh
  bizagent.png
)

# Framework dirs restored merge-style instead of wipe-and-copy: framework
# files are still restored to upstream state (overwritten from the source),
# but files the operator/agents added that the framework does not ship are
# LEFT IN PLACE. A plain rsync --delete here destroyed operator-created docs
# (stories, notes) on every repair/upgrade — they only survived in the
# pre-repair backup. Keep in sync with scripts/upgrade.sh MERGE_PATHS.
MERGE_PATHS=(
  docs
)

# Framework FILES restored merge-style (JSON-aware): package.json and
# package-lock.json are merged instead of wipe-and-copied — the framework
# tree is authoritative (framework deps/versions win conflicts), but deps the
# operator/agent added to the hub (e.g. required by private-only overlay
# modules) survive every repair/upgrade instead of being silently dropped
# (a wiped dep made the hub crash on start until manually re-added). Merge is
# best-effort: on any error repair falls back to the plain framework copy.
# Keep in sync with scripts/upgrade.sh MERGE_JSON_FILES.
MERGE_JSON_FILES=(
  package.json
  package-lock.json
)

# Is $1 listed in MERGE_JSON_FILES?
is_merge_json() {
  local p="$1" m
  for m in "${MERGE_JSON_FILES[@]}"; do
    [[ "$p" == "$m" ]] && return 0
  done
  return 1
}

# Ops paths never clobbered by repair; restored by restore-ops when requested.
# library/ is local operator content (plans/specs) — never overwritten by repair.
OPS_PATHS=(
  registry.json
  cli.json
  agents
  journal
  company
  knowledge-stack
  library
  inbox
  outbox
  user
)

backup_hub_snapshot() {
  log "Backup → $BACKUP_DIR"
  mkdir -p "$BACKUP_DIR"
  # Snapshot critical trees; skip huge/ephemeral if missing.
  local p
  for p in \
    control-plane scripts templates tests install docs agent-runtime llmapi.js \
    registry.json cli.json agents journal company knowledge-stack library \
    package.json package-lock.json NIGHTLY.md WEEKLY.md \
    cli.json.example registry.example.json \
    AGENT.md README.md LICENSE deploy.sh viewlog.sh; do
    if [[ -e "$HUB/$p" ]]; then
      mkdir -p "$BACKUP_DIR/$(dirname "$p")"
      cp -a "$HUB/$p" "$BACKUP_DIR/$p"
    fi
  done
  # Auth/env only (not full conversations dump — still copy .bizagent select files)
  mkdir -p "$BACKUP_DIR/.bizagent"
  for p in auth.json env profile.json; do
    if [[ -e "$HUB/.bizagent/$p" ]]; then
      cp -a "$HUB/.bizagent/$p" "$BACKUP_DIR/.bizagent/$p"
    fi
  done
  printf '%s\n' "$MODE" "$TS" "$HUB" >"$BACKUP_DIR/BACKUP_META.txt"
  log "Backup complete."
}

stop_control_plane() {
  if [[ -x "$HUB/scripts/control-plane.sh" ]]; then
    log "Stopping control plane (if running)…"
    bash "$HUB/scripts/control-plane.sh" stop "$HUB" >>"$LOG_FILE" 2>&1 || true
  fi
}

start_control_plane() {
  if [[ "$NO_RESTART" -eq 1 ]]; then
    log "Skipping control-plane restart (--no-restart)."
    return 0
  fi
  if [[ -x "$HUB/scripts/control-plane.sh" ]]; then
    log "Starting control plane…"
    bash "$HUB/scripts/control-plane.sh" start "$HUB" >>"$LOG_FILE" 2>&1 || {
      log "WARN: control-plane start failed — start manually: scripts/control-plane.sh start"
      return 0
    }
  fi
}

# Best-effort pid of the running control plane for this hub (empty when down).
control_plane_pid() {
  bash "$HUB/scripts/control-plane.sh" status "$HUB" 2>/dev/null \
    | sed -n 's/.*running: pid \([0-9][0-9]*\).*/\1/p' | head -n 1
}

# Verify the control plane actually restarted onto the restored framework.
# Without this, a missed stop ("already running") or a failed start leaves the
# OLD code serving against NEW on-disk files (or no CP at all) while repair
# reports success — the hub then loops agent turns until someone restarts by
# hand. Hard-fails so upgrade.sh cannot print a green "done" over a broken hub.
verify_control_plane_restarted() {
  local old_pid="$1" new_pid=""
  if [[ "$NO_RESTART" -eq 1 ]]; then
    return 0
  fi
  # Give slow boots (systemd, first require of new deps) a moment, then confirm
  # the process is still alive — catches crash-on-boot (e.g. port busy).
  sleep 2
  new_pid="$(control_plane_pid)"
  if [[ -z "$new_pid" ]]; then
    die "control plane is NOT running after repair — agent turns will not dispatch.
  Start it manually:  bash $HUB/scripts/control-plane.sh start $HUB
  Then check logs:    $LOG_FILE and $HUB/logs/control-plane-server.log
  Backup:             $BACKUP_DIR"
  fi
  if [[ -n "$old_pid" && "$new_pid" == "$old_pid" ]]; then
    die "control plane was NOT restarted (pre-repair pid $old_pid is still running old code against new files).
  Restart it manually:  bash $HUB/scripts/control-plane.sh restart $HUB
  Backup:               $BACKUP_DIR"
  fi
  log "Control plane verified running on new code (pid $new_pid)."
}

regenerate_hub_prompt() {
  if command -v node >/dev/null 2>&1 && [[ -f "$HUB/control-plane/lib/hub-memory.js" ]]; then
    log "Regenerating hub runtime prompt…"
    node -e "
      const { ensureHubRuntimePrompt } = require(process.argv[1]);
      ensureHubRuntimePrompt(process.argv[2]);
      console.log('hub.md ok');
    " "$HUB/control-plane/lib/hub-memory.js" "$HUB" >>"$LOG_FILE" 2>&1 || log "WARN: could not regen hub.md"
  fi
}

regenerate_dispatch_prompts() {
  local tpl="$HUB/templates/dispatch.md.template"
  [[ -f "$tpl" ]] || return 0
  local slug dir
  # Send destination (scripts audit 2026-12-08): under the v2 mail layout there
  # is ONE hub-wide outbox (per-agent outboxes are not scanned by the router),
  # so {{outbox}} must render the hub outbox there. Legacy keeps per-agent.
  local mail_v2 outbox_dir
  mail_v2="$(node -e "const m=require(process.argv[1]);process.stdout.write(m.mailV2Enabled(process.argv[2])?'1':'0')" \
    "$HUB/control-plane/lib/mail-format.js" "$HUB" 2>/dev/null || echo 0)"
  shopt -s nullglob
  for dir in "$HUB"/agents/*/; do
    slug="$(basename "$dir")"
    [[ -d "$dir" ]] || continue
    if [ "$mail_v2" = "1" ]; then outbox_dir="outbox"; else outbox_dir="agents/$slug/outbox"; fi
    sed \
      -e "s/{{slug}}/$slug/g" \
      -e "s|{{agent_md}}|agents/$slug/agent.md|g" \
      -e "s|{{inbox}}|agents/$slug/inbox|g" \
      -e "s|{{outbox}}|$outbox_dir|g" \
      "$tpl" >"$dir/.dispatch.md"
  done
  shopt -u nullglob
  log "Regenerated agents/*/.dispatch.md from template."
}

clone_framework_to_tmp() {
  # $1 = git URL
  local url="$1"
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/bizagent-framework-XXXXXX")"
  log "Cloning framework from $url …"
  if [[ -n "$REF" ]]; then
    if ! git clone --depth 1 --branch "$REF" "$url" "$tmp" >>"$LOG_FILE" 2>&1; then
      git clone "$url" "$tmp" >>"$LOG_FILE" 2>&1 || die "git clone failed: $url"
      git -C "$tmp" checkout "$REF" >>"$LOG_FILE" 2>&1 || die "git checkout $REF failed"
    fi
  else
    git clone --depth 1 "$url" "$tmp" >>"$LOG_FILE" 2>&1 || die "git clone failed: $url"
  fi
  # Provenance: make "upgrade succeeded" mean something verifiable. A stale
  # fork/remote here is invisible otherwise — the repair reports success while
  # installing old code.
  git -C "$tmp" log -1 --format='framework source commit: %h %cs %s' 2>/dev/null | log || true
  FRAMEWORK_SRC="$tmp"
  CLEANUP_FRAMEWORK_SRC=1
}

resolve_framework_source() {
  # Sets FRAMEWORK_SRC to a local directory of clean framework files.
  if [[ -z "$SOURCE" && -n "${BIZAGENT_FRAMEWORK:-}" ]]; then
    SOURCE="$BIZAGENT_FRAMEWORK"
  fi

  if [[ -n "$SOURCE" ]]; then
    if [[ -d "$SOURCE" ]]; then
      FRAMEWORK_SRC="$(cd "$SOURCE" && pwd)"
      log "Framework source (path): $FRAMEWORK_SRC"
      return 0
    fi
    clone_framework_to_tmp "$SOURCE"
    return 0
  fi

  if git -C "$HUB" remote get-url framework >/dev/null 2>&1; then
    clone_framework_to_tmp "$(git -C "$HUB" remote get-url framework)"
    return 0
  fi

  clone_framework_to_tmp "$DEFAULT_FRAMEWORK_URL"
}

copy_tree() {
  local src="$1" dest="$2"
  if command -v rsync >/dev/null 2>&1; then
    mkdir -p "$(dirname "$dest")"
    # Preserve installed dependencies: wiping node_modules here (then failing
    # the best-effort npm install) leaves every agent turn crashing and
    # redispatching forever. npm install reconciles deps after the copy.
    rsync -a --delete --exclude node_modules "$src"/ "$dest"/
  else
    mkdir -p "$dest"
    # Same rule without rsync: replace everything except node_modules.
    find "$dest" -mindepth 1 -maxdepth 1 -name node_modules -prune -o -exec rm -rf {} +
    cp -a "$src"/. "$dest"/
  fi
}

# Merge-copy for MERGE_PATHS (docs/): overwrite framework files with upstream
# state but never delete files the framework does not ship. Trade-off: a
# framework doc removed upstream lingers in the hub — acceptable next to
# destroying operator content on every repair.
copy_tree_merge() {
  local src="$1" dest="$2"
  mkdir -p "$dest"
  if command -v rsync >/dev/null 2>&1; then
    # --ignore-times: rsync's default size+mtime quick-check can consider a
    # stale hub doc "identical" to the upstream file (same size, same-second
    # mtime) and skip it — the framework file would then NOT be restored to
    # upstream state. docs/ is small; always transfer.
    rsync -a --ignore-times --exclude node_modules "$src"/ "$dest"/
  else
    cp -a "$src"/. "$dest"/
  fi
}

# Is $1 listed in MERGE_PATHS?
is_merge_path() {
  local p="$1" m
  for m in "${MERGE_PATHS[@]}"; do
    [[ "$p" == "$m" ]] && return 0
  done
  return 1
}

copy_file() {
  local src="$1" dest="$2"
  mkdir -p "$(dirname "$dest")"
  cp -a "$src" "$dest"
}

# --- Git-aware 3-way merge restore + divergence report ---
# Plain copy_tree overwrites every framework file with upstream state, which
# silently reverts LOCAL COMMITS inside FRAMEWORK_PATHS on every repair/
# upgrade. For hubs that are git repositories sharing history with the
# framework source, tracked files are restored with a 3-way merge instead:
#   base   = file content at merge-base(hub HEAD, upstream HEAD)
#   ours   = live hub file (working tree, committed or not)
#   theirs = upstream file
#   * local unchanged since base    → upstream wins (normal framework update)
#   * upstream unchanged since base → local file kept (local commit survives)
#   * both changed                  → per-file operator choice when interactive
#     (merge / keep local / take upstream), else git merge-file; a clean merge
#     is written out, conflicts are written WITH MARKERS plus a loud log line —
#     never a silent overwrite. Local-only tracked files are kept.
# Base selection when hub and framework histories are UNRELATED (merge-base
# always fails — e.g. a hub repo with its own ops history):
#   1. The last-applied framework commit recorded in
#      .bizagent/framework-ref (written by every successful repair) — the
#      framework version this hub actually ran, i.e. the correct base.
#   2. Otherwise the hub's own HEAD tree as an APPROXIMATE base (logged
#      loudly): files unchanged since the last hub commit take the upstream
#      version, uncommitted local edits are 3-way merged. Limitation: local
#      framework changes already committed into hub HEAD are invisible to the
#      merge (base == ours) — the summary says so and points at the backup.
#   3. Per file with no base content at all (file absent at the base): add/add
#      merge with an EMPTY base — the empty base is treated as TEXT so both
#      sides conflict out loud with markers. Never classify an empty base as
#      binary: that used to silently keep the LOCAL version of every diverging
#      file while the upgrade reported success (2026-12-27 incident).
# Operator config/state (registry.json, cli.json, .bizagent/, agents/, mail) is
# in PRESERVE_PATHS/OPS_PATHS and is NEVER part of this merge — it is never
# overwritten by repair/upgrade at all.
# Non-git hubs, non-git sources, and untracked files keep the plain-copy
# behavior. GIT_ALTERNATE_OBJECT_DIRECTORIES lets the hub repo read the fresh
# upstream clone's objects without a fetch.
MERGE_STATE_DIR=""
GIT_MERGE_BASE=""
GIT_UP_HEAD=""
# Which repo holds the base tree: "hub" (merge-base or synthetic hub HEAD) or
# "framework" (recorded last-applied framework commit).
GIT_BASE_REPO="hub"
# 1 when GIT_MERGE_BASE is an approximation (hub HEAD with unrelated
# histories) rather than a true common ancestor.
GIT_SYNTHETIC_BASE=0
# Per-file restore outcome counters (see merge_restore_summary).
MERGE_APPLIED=0
MERGE_MERGED=0
MERGE_CONFLICTS=0
MERGE_KEPT=0

# Last-applied framework commit, recorded by every successful repair. Lives in
# .bizagent/ (operator state — never overwritten by repair/upgrade).
FRAMEWORK_REF_FILE=".bizagent/framework-ref"

# Use the recorded framework commit as the 3-way merge base (unrelated
# histories). The commit lives in the framework repo's history; a shallow temp
# clone may not have it, so fetch it best-effort (GitHub allows fetch-by-sha)
# before giving up and falling back to the synthetic hub-HEAD base.
framework_ref_base_init() {
  local ref file="$HUB/$FRAMEWORK_REF_FILE"
  [[ -f "$file" ]] || return 1
  ref="$(head -n 1 "$file" 2>/dev/null | tr -d '[:space:]')"
  [[ "$ref" =~ ^[0-9a-fA-F]{40}$ ]] || return 1
  if ! git -C "$FRAMEWORK_SRC" cat-file -e "$ref^{commit}" 2>/dev/null; then
    git -C "$FRAMEWORK_SRC" fetch -q --depth=1 origin "$ref" >>"$LOG_FILE" 2>&1 || true
    git -C "$FRAMEWORK_SRC" cat-file -e "$ref^{commit}" 2>/dev/null || return 1
  fi
  GIT_MERGE_BASE="$ref"
  GIT_BASE_REPO="framework"
  GIT_SYNTHETIC_BASE=0
  log "  no merge-base between hub HEAD and upstream $GIT_UP_HEAD (unrelated histories) — using the recorded last-applied framework commit $ref ($FRAMEWORK_REF_FILE) as the 3-way merge base"
  return 0
}

merge_state_init() {
  MERGE_STATE_DIR=""
  GIT_MERGE_BASE=""
  GIT_UP_HEAD=""
  GIT_BASE_REPO="hub"
  GIT_SYNTHETIC_BASE=0
  MERGE_APPLIED=0
  MERGE_MERGED=0
  MERGE_CONFLICTS=0
  MERGE_KEPT=0
  command -v git >/dev/null 2>&1 || return 1
  git -C "$HUB" rev-parse --git-dir >/dev/null 2>&1 || return 1
  git -C "$FRAMEWORK_SRC" rev-parse --git-dir >/dev/null 2>&1 || return 1
  git -C "$HUB" rev-parse --verify HEAD >/dev/null 2>&1 || return 1
  GIT_UP_HEAD="$(git -C "$FRAMEWORK_SRC" rev-parse --verify HEAD 2>/dev/null)" || return 1
  MERGE_STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ba-merge-XXXXXX")" || { MERGE_STATE_DIR=""; return 1; }
  mkdir -p "$MERGE_STATE_DIR/choice"
  : >"$MERGE_STATE_DIR/tracked"
  git -C "$HUB" ls-files -- "${FRAMEWORK_PATHS[@]}" >"$MERGE_STATE_DIR/tracked" 2>/dev/null \
    || : >"$MERGE_STATE_DIR/tracked"
  if GIT_ALTERNATE_OBJECT_DIRECTORIES="$FRAMEWORK_SRC/.git/objects" \
       git -C "$HUB" merge-base HEAD "$GIT_UP_HEAD" >"$MERGE_STATE_DIR/merge-base" 2>/dev/null; then
    GIT_MERGE_BASE="$(head -n 1 "$MERGE_STATE_DIR/merge-base")"
    GIT_BASE_REPO="hub"
  elif framework_ref_base_init; then
    : # GIT_MERGE_BASE / GIT_BASE_REPO set by framework_ref_base_init
  else
    # Unrelated histories and no recorded framework ref: approximate the base
    # with the hub's own HEAD tree so upstream changes still APPLY (silently
    # skipping every diverging file was the 2026-12-27 upgrade bug). Loudly
    # logged; see the block comment above for the limitation.
    GIT_MERGE_BASE="$(git -C "$HUB" rev-parse --verify HEAD)"
    GIT_BASE_REPO="hub"
    GIT_SYNTHETIC_BASE=1
    log "  WARN: no merge-base between hub HEAD and upstream $GIT_UP_HEAD (unrelated histories) and no recorded framework ref"
    log "        using the hub's own HEAD tree as an APPROXIMATE merge base: files unchanged since the last hub commit take the upstream version;"
    log "        uncommitted local edits are 3-way merged (conflicts surface loudly). Local framework changes already committed into hub HEAD are"
    log "        NOT detectable as local — if you had any, compare against the pre-repair backup afterwards ($BACKUP_DIR)."
  fi
  return 0
}

merge_state_cleanup() {
  if [[ -n "$MERGE_STATE_DIR" && -d "$MERGE_STATE_DIR" ]]; then
    rm -rf "$MERGE_STATE_DIR"
  fi
  MERGE_STATE_DIR=""
}

is_git_tracked() {
  [[ -n "$MERGE_STATE_DIR" ]] || return 1
  grep -qFx -- "$1" "$MERGE_STATE_DIR/tracked" 2>/dev/null
}

# Text check: grep -I exits 0 only on text files (binary files are skipped).
# An EMPTY file counts as text: with no base content (file absent at the merge
# base / unrelated histories) the base file is empty, and classifying it as
# binary used to route every diverging file to "binary — keeping the LOCAL
# version" — the upgrade reported success while applying nothing
# (2026-12-27 incident). Empty base now means add/add merge with loud
# conflict markers instead of a silent skip.
file_is_text() {
  if [[ -s "$1" ]]; then grep -qI . "$1" 2>/dev/null; else return 0; fi
}

# Base content of one rel path at the merge base (empty when absent/unknown).
# GIT_BASE_REPO selects where the base tree lives: the hub repo (merge-base or
# synthetic hub HEAD) or the framework repo (recorded last-applied commit).
merge_base_content() {
  local rel="$1" base="$2"
  : >"$base"
  [[ -n "$GIT_MERGE_BASE" ]] || return 1
  if [[ "$GIT_BASE_REPO" == "framework" ]]; then
    git -C "$FRAMEWORK_SRC" cat-file -e "$GIT_MERGE_BASE:$rel" 2>/dev/null || return 1
    git -C "$FRAMEWORK_SRC" cat-file -p "$GIT_MERGE_BASE:$rel" >"$base" 2>/dev/null || : >"$base"
  else
    GIT_ALTERNATE_OBJECT_DIRECTORIES="$FRAMEWORK_SRC/.git/objects" \
      git -C "$HUB" cat-file -e "$GIT_MERGE_BASE:$rel" 2>/dev/null || return 1
    GIT_ALTERNATE_OBJECT_DIRECTORIES="$FRAMEWORK_SRC/.git/objects" \
      git -C "$HUB" cat-file -p "$GIT_MERGE_BASE:$rel" >"$base" 2>/dev/null || : >"$base"
  fi
  return 0
}

# Classify every git-tracked framework file against the upstream source and
# print a divergence report. Writes $MERGE_STATE_DIR/diverged (rel paths that
# changed BOTH locally and upstream) and $MERGE_STATE_DIR/local-only (tracked
# files upstream no longer ships or that upstream did not touch). Sets
# DIVERGED_COUNT to the number of diverged files.
divergence_scan() {
  local diverged=0 local_only=0 updated=0
  : >"$MERGE_STATE_DIR/diverged"
  : >"$MERGE_STATE_DIR/local-only"
  local path f relf base="$MERGE_STATE_DIR/scan-base"
  for path in "${FRAMEWORK_PATHS[@]}"; do
    if [[ -d "$FRAMEWORK_SRC/$path" ]]; then
      # Upstream files that also exist locally (tracked or not).
      while IFS= read -r f; do
        [[ "$f" == *node_modules* ]] && continue
        relf="$path/${f#./}"
        [[ -f "$HUB/$relf" ]] || continue           # upstream-new → plain copy
        cmp -s "$FRAMEWORK_SRC/$relf" "$HUB/$relf" && continue  # identical
        if ! is_git_tracked "$relf"; then
          continue                                  # untracked local file → plain copy semantics
        fi
        merge_base_content "$relf" "$base" || true
        if cmp -s "$HUB/$relf" "$base"; then
          updated=$((updated + 1))                  # local clean → upstream applies
        elif cmp -s "$FRAMEWORK_SRC/$relf" "$base"; then
          local_only=$((local_only + 1))
          printf '%s\n' "$relf" >>"$MERGE_STATE_DIR/local-only"
        else
          diverged=$((diverged + 1))
          printf '%s\n' "$relf" >>"$MERGE_STATE_DIR/diverged"
        fi
      done < <(cd "$FRAMEWORK_SRC/$path" && find . -type f | sort)
      # Hub-tracked files upstream no longer ships (local-only or stale).
      while IFS= read -r relf; do
        [[ -e "$FRAMEWORK_SRC/$relf" ]] && continue
        case "$relf" in $path/*) ;; *) continue ;; esac
        local_only=$((local_only + 1))
        printf '%s\n' "$relf" >>"$MERGE_STATE_DIR/local-only"
      done < <(grep -E "^$path/" "$MERGE_STATE_DIR/tracked" 2>/dev/null || true)
    elif [[ -f "$FRAMEWORK_SRC/$path" && -f "$HUB/$path" ]]; then
      cmp -s "$FRAMEWORK_SRC/$path" "$HUB/$path" && continue
      is_git_tracked "$path" || continue
      merge_base_content "$path" "$base" || true
      if cmp -s "$HUB/$path" "$base"; then
        updated=$((updated + 1))
      elif cmp -s "$FRAMEWORK_SRC/$path" "$base"; then
        local_only=$((local_only + 1))
        printf '%s\n' "$path" >>"$MERGE_STATE_DIR/local-only"
      else
        diverged=$((diverged + 1))
        printf '%s\n' "$path" >>"$MERGE_STATE_DIR/diverged"
      fi
    fi
  done
  log "=== divergence report (live hub vs upstream) ==="
  log "  clean framework updates: $updated file(s) — local side untouched, upstream applies"
  log "  local-only changes kept: $local_only file(s) — upstream did not touch them"
  if [[ "$diverged" -gt 0 ]]; then
    log "  *** DIVERGENCE WARNING: $diverged file(s) changed BOTH locally and upstream ***"
    while IFS= read -r relf; do
      log "      diverged: $relf"
    done <"$MERGE_STATE_DIR/diverged"
    log "  *** Your hub has custom framework changes that the public repo does not have. ***"
    log "  *** Per-file you can merge (local+upstream), keep local, or take upstream; config/state (registry.json, cli.json, .bizagent/, agents/, mail) is NEVER overwritten. ***"
    log "  *** Best practice: port local changes to github.com/OddbeakerLLC/bizagent so the next upgrade is clean. ***"
  else
    log "  no diverged files — hub framework code matches upstream history"
  fi
  DIVERGED_COUNT="$diverged"
}

# Interactive per-file resolution for diverged files (only when stdin is a tty
# and --yes was not given). BIZAGENT_DIVERGE_ASK=1 forces the prompts even with
# --yes / non-tty stdin (lets operators script per-file choices via stdin).
# Writes the choice for each file to
# $MERGE_STATE_DIR/choice/<rel>: "keep" | "upstream" | "merge" (default merge).
prompt_divergence_choices() {
  [[ -s "$MERGE_STATE_DIR/diverged" ]] || return 0
  if [[ "$YES" -eq 1 || ! -t 0 ]]; then
    [[ -n "${BIZAGENT_DIVERGE_ASK:-}" ]] || return 0
  fi
  local relf ans choice_dir
  # fd 3 carries the diverged-file list so the answer `read` below reads the
  # operator's stdin (tty or BIZAGENT_DIVERGE_ASK pipe), not the list itself.
  while IFS= read -r relf <&3; do
    printf '  %s changed both locally and upstream. [M]erge (default) / [K]eep local / [T]ake upstream: ' "$relf"
    read -r ans || ans="m"
    ans="${ans:-m}"
    choice_dir="$MERGE_STATE_DIR/choice/$(dirname "$relf")"
    mkdir -p "$choice_dir"
    case "$ans" in
      k|K|keep)      printf 'keep\n'     >"$choice_dir/$(basename "$relf")" ;;
      t|T|u|U|upstream|take) printf 'upstream\n' >"$choice_dir/$(basename "$relf")" ;;
      *)             printf 'merge\n'    >"$choice_dir/$(basename "$relf")" ;;
    esac
  done 3<"$MERGE_STATE_DIR/diverged"
}

# 3-way restore of ONE framework file (see the block comment above).
merge_restore_file() {
  local src="$1" dest="$2" rel="$3"
  if [[ -z "$MERGE_STATE_DIR" ]] || ! is_git_tracked "$rel"; then
    copy_file "$src" "$dest"
    return 0
  fi
  if [[ ! -f "$dest" ]]; then
    # Tracked in git but missing on disk (deleted locally) → restore upstream.
    copy_file "$src" "$dest"
    MERGE_APPLIED=$((MERGE_APPLIED + 1))
    return 0
  fi
  if cmp -s "$src" "$dest"; then
    return 0
  fi
  local base="$MERGE_STATE_DIR/base"
  merge_base_content "$rel" "$base" || true
  if cmp -s "$dest" "$base"; then
    copy_file "$src" "$dest"
    log "  3-way: $rel — local clean since merge-base, upstream applied"
    MERGE_APPLIED=$((MERGE_APPLIED + 1))
    return 0
  fi
  if cmp -s "$src" "$base"; then
    log "  local commits preserved: $rel (upstream unchanged since merge-base)"
    return 0
  fi
  # Diverged: honor an explicit per-file operator choice when one was recorded.
  local choice="" choice_file="$MERGE_STATE_DIR/choice/$rel"
  if [[ -f "$choice_file" ]]; then
    choice="$(tail -n 1 "$choice_file" 2>/dev/null)"
  fi
  if [[ "$choice" == "keep" ]]; then
    log "  kept local version (operator choice): $rel — upstream change NOT applied"
    MERGE_KEPT=$((MERGE_KEPT + 1))
    return 0
  fi
  if [[ "$choice" == "upstream" ]]; then
    log "  took upstream version (operator choice): $rel — local changes overwritten (pre-repair backup: $BACKUP_DIR)"
    copy_file "$src" "$dest"
    MERGE_APPLIED=$((MERGE_APPLIED + 1))
    return 0
  fi
  if ! file_is_text "$dest" || ! file_is_text "$src" || ! file_is_text "$base"; then
    log "  WARN: $rel changed both locally and upstream and is binary — keeping the LOCAL hub version (upstream change NOT applied; resolve manually)"
    MERGE_KEPT=$((MERGE_KEPT + 1))
    return 0
  fi
  local ours="$MERGE_STATE_DIR/ours" rc=0
  cp -a "$dest" "$ours"
  git merge-file -L "hub ($HUB)" -L "merge-base" -L "upstream" \
    "$ours" "$base" "$src" >/dev/null 2>&1 || rc=$?
  if [[ "$rc" -eq 255 || "$rc" -gt 127 ]]; then
    log "  WARN: git merge-file failed for $rel — keeping the LOCAL hub version (upstream change NOT applied)"
    MERGE_KEPT=$((MERGE_KEPT + 1))
    return 0
  fi
  # Content only — the local file keeps its mode/inode.
  cat "$ours" >"$dest"
  if [[ "$rc" -gt 0 ]]; then
    log "  *** MERGE CONFLICT in $rel ($rc conflict hunk(s)) — conflict markers written; local commits NOT overwritten ***"
    log "  *** resolve $HUB/$rel and commit; pre-repair backup: $BACKUP_DIR ***"
    MERGE_CONFLICTS=$((MERGE_CONFLICTS + 1))
  else
    log "  3-way merged: $rel (local commits + upstream changes both kept)"
    MERGE_MERGED=$((MERGE_MERGED + 1))
  fi
}

# End-of-restore summary: an upgrade must never read as success while files
# were silently skipped. Every differing tracked file ends in exactly one of
# these counters (or was identical / local-only and logged as such).
merge_restore_summary() {
  [[ -n "$MERGE_STATE_DIR" ]] || return 0
  log "=== framework restore summary ==="
  log "  upstream applied cleanly: $MERGE_APPLIED file(s); 3-way merged: $MERGE_MERGED; conflict markers written: $MERGE_CONFLICTS"
  if [[ "$MERGE_KEPT" -gt 0 ]]; then
    log "  *** WARN: $MERGE_KEPT file(s) kept the LOCAL version with upstream changes NOT applied (binary/failed merge/operator keep) — resolve manually; pre-repair backup: $BACKUP_DIR ***"
  else
    log "  no differing tracked file was silently skipped — each was applied, merged, conflict-marked, or explicitly kept"
  fi
  if [[ "$GIT_SYNTHETIC_BASE" -eq 1 ]]; then
    log "  NOTE: merge base was APPROXIMATE (hub HEAD — unrelated histories, no recorded framework ref). Local framework changes already committed into hub HEAD are not detectable as local; compare against the pre-repair backup if in doubt: $BACKUP_DIR"
  fi
}

# Record the framework commit this repair applied, so the NEXT upgrade/repair
# has a real 3-way merge base even when the hub repo's history is unrelated to
# the framework repo's (merge-base can never succeed there). Best-effort: a
# non-git framework source simply records nothing.
record_framework_ref() {
  local ref
  ref="$(git -C "$FRAMEWORK_SRC" rev-parse --verify HEAD 2>/dev/null)" || return 0
  [[ -n "$ref" ]] || return 0
  mkdir -p "$HUB/.bizagent"
  printf '%s\n' "$ref" >"$HUB/$FRAMEWORK_REF_FILE"
  log "Recorded applied framework commit $ref → $FRAMEWORK_REF_FILE (future upgrades use it as the 3-way merge base when histories are unrelated)."
}

# Restore a framework DIR with per-file 3-way merge for git-tracked files.
# nodelete=1 (MERGE_PATHS semantics, e.g. docs/): never delete local-only
# files. nodelete=0: rsync --delete parity — local files upstream no longer
# ships are removed UNLESS they are git-tracked (local commits survive).
restore_dir_gitaware() {
  local src="$1" dest="$2" rel="$3" nodelete="${4:-0}"
  if [[ -z "$MERGE_STATE_DIR" ]]; then
    if [[ "$nodelete" -eq 1 ]]; then copy_tree_merge "$src" "$dest"; else copy_tree "$src" "$dest"; fi
    return 0
  fi
  mkdir -p "$dest"
  local f relf preserved=0 preserved_synthetic=0 deleted_clean=0
  # Upstream directories first (empty dirs are part of the framework layout).
  while IFS= read -r f; do
    [[ "$f" == *node_modules* ]] && continue
    mkdir -p "$dest/${f#./}"
  done < <(cd "$src" && find . -type d | sort)
  while IFS= read -r f; do
    [[ "$f" == *node_modules* ]] && continue
    relf="$rel/${f#./}"
    merge_restore_file "$src/${f#./}" "$dest/${f#./}" "$relf"
  done < <(cd "$src" && find . -type f | sort)
  while IFS= read -r f; do
    [[ "$f" == *node_modules* ]] && continue
    relf="$rel/${f#./}"
    [[ -e "$src/${f#./}" ]] && continue
    if is_git_tracked "$relf"; then
      if [[ "$GIT_SYNTHETIC_BASE" -eq 1 ]]; then
        # Synthetic base (unrelated histories, hub HEAD): a hub-only tracked
        # file EXISTS in the base tree, so "dest == base" cannot distinguish
        # "upstream deleted it" from "the hub added it" — preserve loudly.
        # Conservative: upstream deletions re-apply once a real base exists
        # (recorded framework ref or shared history).
        preserved=$((preserved + 1))
        preserved_synthetic=$((preserved_synthetic + 1))
        log "  preserved (no reliable merge base — upstream deletion not applied): $relf"
        continue
      fi
      # Upstream deleted the file: honor the deletion only when the hub never
      # modified it since the merge-base; a locally changed/added file is a
      # local commit — keep it loudly.
      local base="$MERGE_STATE_DIR/base"
      if merge_base_content "$relf" "$base" && cmp -s "$dest/${f#./}" "$base"; then
        rm -f "$dest/${f#./}"
        deleted_clean=$((deleted_clean + 1))
      else
        preserved=$((preserved + 1))
        log "  local commits preserved (file deleted upstream): $relf"
      fi
      continue
    fi
    [[ "$nodelete" -eq 1 ]] && continue
    rm -rf "$dest/${f#./}"
  done < <(cd "$dest" && find . -type f | sort)
  if [[ "$preserved" -gt 0 ]]; then
    log "  local-only tracked files preserved under $rel/: $preserved"
  fi
  if [[ "$preserved_synthetic" -gt 0 ]]; then
    log "  of those, $preserved_synthetic kept only because no reliable merge base exists (upstream deletion not verifiable — re-check against the pre-repair backup)"
  fi
  if [[ "$deleted_clean" -gt 0 ]]; then
    log "  upstream deletions applied under $rel/: $deleted_clean"
  fi
  return 0
}

# Local overlay preserve (private installs only): .bizagent/overlay-preserve.txt
# lists hub-relative framework paths (one per line, '#' comments allowed) that
# exist in THIS hub but are not shipped by the public framework source
# (private-only modules and their tests). The framework restore wipes framework
# dirs with rsync --delete, which would destroy them on every repair/upgrade —
# so repair stashes the listed files before the restore and copies them back
# after. The list itself is operator/agent-maintained and never shipped; the
# public framework never names specific overlay paths. See docs/NEVER-PUBLIC.md.
OVERLAY_PRESERVE_FILE=".bizagent/overlay-preserve.txt"

overlay_stash() {
  local list="$HUB/$OVERLAY_PRESERVE_FILE" stash="$1" entry
  [[ -f "$list" ]] || return 0
  while IFS= read -r entry; do
    [[ -z "$entry" || "$entry" == \#* ]] && continue
    [[ -e "$HUB/$entry" ]] || continue
    mkdir -p "$stash/$(dirname "$entry")"
    cp -a "$HUB/$entry" "$stash/$entry"
    log "  overlay stash: $entry"
  done < "$list"
}

overlay_restore() {
  local list="$HUB/$OVERLAY_PRESERVE_FILE" stash="$1" entry
  [[ -f "$list" ]] || return 0
  while IFS= read -r entry; do
    [[ -z "$entry" || "$entry" == \#* ]] && continue
    [[ -e "$stash/$entry" ]] || continue
    if [[ -d "$stash/$entry" ]]; then
      mkdir -p "$HUB/$entry"
      cp -a "$stash/$entry/." "$HUB/$entry/"
    else
      copy_file "$stash/$entry" "$HUB/$entry"
    fi
    log "  overlay restored: $entry"
  done < "$list"
}

# Ensure the hub .gitignore carries the OPS_HUB_GITIGNORE section — the same
# block detach-framework-remote.sh appends at install time. Repair/upgrade must
# never leave the hub with the public .gitignore only: that would make git
# ignore registry.json, journal/, company/, agents/ … (ops tracking rules lost).
ensure_ops_gitignore() {
  local gitignore="$HUB/.gitignore"
  if grep -q 'OPS_HUB_GITIGNORE' "$gitignore" 2>/dev/null; then
    log "  .gitignore: OPS_HUB_GITIGNORE section already present"
    return 0
  fi
  if [[ ! -f "$gitignore" ]]; then
    if [[ -f "$FRAMEWORK_SRC/.gitignore" ]]; then
      copy_file "$FRAMEWORK_SRC/.gitignore" "$gitignore"
      log "  .gitignore: restored public base from framework source"
    else
      : >"$gitignore"
      log "  .gitignore: created (framework source had no base .gitignore)"
    fi
  fi
  cat >>"$gitignore" <<'EOF'

# --- OPS_HUB_GITIGNORE (restored by factory-reset.sh repair) ---
# Operational hub tracks registry + agent standing docs + knowledge.
# Override framework rules that ignore them for the *public* repo.
!registry.json
!cli.json
!journal/
!journal/**
!company/
!company/**
!knowledge-stack/
!knowledge-stack/**
!library/
!library/**
!agents/
!agents/**
# Still never commit live mail or lock noise under agents/
agents/*/.lock/
agents/*/.dispatch.md
agents/*/inbox/
agents/*/outbox/
EOF
  log "  .gitignore: appended OPS_HUB_GITIGNORE overrides (track registry/agents/knowledge; ignore mail)"
}

do_repair() {
  log "=== factory-reset repair ==="
  log "Hub: $HUB"
  log "Keeps: registry, agents, journals, company, KS, auth, mail, conversations"
  log "Restores: control-plane, scripts, templates, tests, install, docs, examples…"
  confirm "Restore framework machinery into this hub (ops data kept)?"

  backup_hub_snapshot
  OLD_CP_PID="$(control_plane_pid)"
  stop_control_plane

  CLEANUP_FRAMEWORK_SRC=0
  FRAMEWORK_SRC=""
  resolve_framework_source
  [[ -n "$FRAMEWORK_SRC" && -d "$FRAMEWORK_SRC" ]] || die "could not resolve framework source"
  [[ -d "$FRAMEWORK_SRC/control-plane" ]] || die "framework source missing control-plane/: $FRAMEWORK_SRC"

  # Git-aware 3-way merge state: preserves local framework commits instead of
  # silently overwriting them (see the block comment above copy_file).
  # Falls back to plain copy for non-git hubs or non-git sources.
  if merge_state_init; then
    divergence_scan   # logs the report; sets DIVERGED_COUNT + the diverged list
    prompt_divergence_choices
  else
    merge_state_cleanup
  fi

  # Never let a *temp clone's* operator files bleed into live ops.
  # Only strip from disposable clones — never mutate a --source path the operator owns.
  if [[ "${CLEANUP_FRAMEWORK_SRC:-0}" -eq 1 ]]; then
    rm -f "$FRAMEWORK_SRC/cli.json" \
      "$FRAMEWORK_SRC/registry.json" 2>/dev/null || true
  fi

  local path
  local skipped_paths=0
  # Stash local overlay files (private-only modules) so the framework restore
  # (rsync --delete on framework dirs) cannot destroy them; restored below.
  OVERLAY_STASH="$(mktemp -d)" || die "could not create overlay stash dir"
  overlay_stash "$OVERLAY_STASH"
  for path in "${FRAMEWORK_PATHS[@]}"; do
    if [[ -d "$FRAMEWORK_SRC/$path" ]]; then
      if is_merge_path "$path"; then
        log "  restore dir  $path/ (merge — operator-added files preserved)"
        restore_dir_gitaware "$FRAMEWORK_SRC/$path" "$HUB/$path" "$path" 1
      else
        log "  restore dir  $path/"
        restore_dir_gitaware "$FRAMEWORK_SRC/$path" "$HUB/$path" "$path" 0
      fi
    elif [[ -f "$FRAMEWORK_SRC/$path" ]]; then
      if is_merge_json "$path" && [[ -f "$HUB/$path" ]] \
         && [[ -f "$HUB/scripts/merge-package-json.js" ]] \
         && command -v node >/dev/null 2>&1; then
        # Merge-restored: framework deps win conflicts, hub-added deps are
        # preserved (scripts/ was restored earlier in this loop, so the
        # merge helper is the fresh framework copy).
        log "  restore file $path (merge — hub-added deps preserved)"
        if node "$HUB/scripts/merge-package-json.js" \
             "$FRAMEWORK_SRC/$path" "$HUB/$path" "$HUB/$path.merge-tmp" >/dev/null 2>&1; then
          mv "$HUB/$path.merge-tmp" "$HUB/$path"
        else
          rm -f "$HUB/$path.merge-tmp"
          log "  WARN: $path merge failed — falling back to plain framework copy"
          copy_file "$FRAMEWORK_SRC/$path" "$HUB/$path"
        fi
      else
        log "  restore file $path"
        merge_restore_file "$FRAMEWORK_SRC/$path" "$HUB/$path" "$path"
      fi
    else
      log "  skip missing $path (not in source)"
      skipped_paths=$((skipped_paths + 1))
    fi
  done
  if [[ "$skipped_paths" -gt 0 ]]; then
    log "WARN: $skipped_paths framework path(s) missing from the source — if this was"
    log "      not expected, the source may be stale or incomplete (check --source /"
    log "      BIZAGENT_FRAMEWORK / the hub's 'framework' git remote)."
  fi

  # Restore the stashed local overlay files (private-only modules) on top of
  # the freshly restored framework tree.
  if [[ -n "${OVERLAY_STASH:-}" && -d "$OVERLAY_STASH" ]]; then
    overlay_restore "$OVERLAY_STASH"
    rm -rf "$OVERLAY_STASH"
    OVERLAY_STASH=""
  fi

  merge_restore_summary
  merge_state_cleanup

  # Remember which framework version this repair applied so the next upgrade
  # has a real 3-way merge base even with unrelated git histories.
  record_framework_ref

  # Ops .gitignore: repair/upgrade must never leave the hub without its
  # operational tracking rules (registry, journal, company, agents, …).
  ensure_ops_gitignore

  # Ensure factory-reset itself is executable after restore
  chmod +x "$HUB/scripts/"*.sh 2>/dev/null || true

  regenerate_hub_prompt
  regenerate_dispatch_prompts

  if [[ "${CLEANUP_FRAMEWORK_SRC:-0}" -eq 1 && -n "${FRAMEWORK_SRC:-}" ]]; then
    rm -rf "$FRAMEWORK_SRC"
  fi

  start_control_plane
  verify_control_plane_restarted "$OLD_CP_PID"
  log "Repair finished."
  log "Backup: $BACKUP_DIR"
  log "Log:    $LOG_FILE"
  log "If UI is cached, hard-reload the browser. If CP failed to start: scripts/control-plane.sh start"
}

do_restore_ops() {
  log "=== factory-reset restore-ops ==="
  log "Hub: $HUB"
  if ! git -C "$HUB" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    die "hub is not a git repo — cannot restore-ops from remote"
  fi
  local remote_ref="${REF:-}"
  if [[ -z "$remote_ref" ]]; then
    if git -C "$HUB" rev-parse --verify origin/HEAD >/dev/null 2>&1; then
      remote_ref="origin/HEAD"
    elif git -C "$HUB" rev-parse --verify origin/main >/dev/null 2>&1; then
      remote_ref="origin/main"
    else
      die "no --ref and no origin/main — pass --ref origin/<branch> or a commit"
    fi
  fi
  log "Restoring ops paths from: $remote_ref"
  confirm "Overwrite registry/agents/journals/company/KS (and mail dirs if tracked) from $remote_ref?"

  backup_hub_snapshot
  stop_control_plane

  log "Fetching remotes…"
  git -C "$HUB" fetch --all --prune >>"$LOG_FILE" 2>&1 || log "WARN: git fetch failed; trying local ref only"

  local path
  for path in "${OPS_PATHS[@]}"; do
    if git -C "$HUB" cat-file -e "$remote_ref:$path" 2>/dev/null \
      || git -C "$HUB" ls-tree -r --name-only "$remote_ref" | grep -q "^${path}\(/\|$\)"; then
      log "  git restore $path"
      git -C "$HUB" checkout "$remote_ref" -- "$path" >>"$LOG_FILE" 2>&1 \
        || log "WARN: could not restore $path"
    else
      log "  skip $path (not in $remote_ref)"
    fi
  done

  regenerate_hub_prompt
  regenerate_dispatch_prompts
  start_control_plane
  log "restore-ops finished."
  log "Backup: $BACKUP_DIR"
  log "Log:    $LOG_FILE"
}

do_nuke() {
  log "=== factory-reset nuke ==="
  log "Hub: $HUB"
  if [[ "$NUKE_OK" -ne 1 ]]; then
    die "nuke requires --i-understand-this-deletes-ops"
  fi
  confirm "DELETE ops data (registry, agents mail, journals, company, KS) on $HUB?"

  backup_hub_snapshot
  stop_control_plane

  # Keep framework code; wipe ops identity
  local path
  for path in registry.json agents journal company knowledge-stack inbox outbox user; do
    if [[ -e "$HUB/$path" ]]; then
      log "  remove $path"
      rm -rf "$HUB/$path"
    fi
  done
  # Keep auth/env by default so login still works; wipe runtime noise
  rm -rf "$HUB/.bizagent/conversations" \
    "$HUB/.bizagent/prompts" \
    "$HUB/.bizagent/dispatch-state" \
    "$HUB/.bizagent/runtime-cwd" \
    "$HUB/.bizagent/pending-replies" \
    "$HUB/.bizagent/hub-session.md" \
    "$HUB/.bizagent/pending-hub-turns.json" \
    "$HUB/.bizagent/control-plane.pid" \
    "$HUB/.bizagent/hub-daemon.pid" 2>/dev/null || true

  if [[ -f "$HUB/registry.example.json" ]]; then
    cp -a "$HUB/registry.example.json" "$HUB/registry.json"
    log "Seeded registry.json from registry.example.json — re-run interview/setup for a real hub."
  else
    log "WARN: no registry.example.json — create registry.json manually."
  fi

  mkdir -p "$HUB/inbox/archive" "$HUB/outbox" "$HUB/user/inbox/archive" "$HUB/journal" "$HUB/logs" "$HUB/agents"
  regenerate_hub_prompt
  start_control_plane
  log "Nuke finished. Backup of previous ops: $BACKUP_DIR"
  log "Log: $LOG_FILE"
}

log "factory-reset mode=$MODE hub=$HUB ts=$TS"
case "$MODE" in
  repair) do_repair ;;
  restore-ops) do_restore_ops ;;
  nuke) do_nuke ;;
esac
