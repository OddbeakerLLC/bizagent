#!/usr/bin/env bash
# nightly.sh
#
# The mechanical half of the nightly maintenance pass:
#   1. route any queued messages
#   2. archive inbox messages left unactioned past the configured threshold
#
# Commit detection, sitemap refresh and journal writing are agent tasks
# driven by NIGHTLY.md — deliberately NOT done here.
set -u

HUB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$HUB"

# --- 0a. optional framework auto-upgrade --------------------------------
# Only when settings.auto_update is true (default false = manual-only).
# Safe upgrade preserves registry/cli.json/agents/company/KS/library/mail/.bizagent.
# Manual path anytime: scripts/upgrade.sh (or ask PTL).
AUTO_UPDATE="$(python3 -c '
import json
try:
    v = json.load(open("registry.json")).get("settings", {}).get("auto_update", False)
    print("1" if v is True or v == 1 or str(v).lower() in ("1", "true", "yes") else "0")
except Exception:
    print("0")
' 2>/dev/null || echo 0)"
if [ "$AUTO_UPDATE" = "1" ]; then
  if [ -x "$HUB/scripts/upgrade.sh" ]; then
    echo "nightly: settings.auto_update=true — running scripts/upgrade.sh --yes"
    bash "$HUB/scripts/upgrade.sh" --hub "$HUB" --yes \
      || echo "nightly: auto-upgrade failed (continuing mechanical half)"
  else
    echo "nightly: auto_update set but scripts/upgrade.sh missing — skip"
  fi
else
  echo "nightly: auto_update off (manual-only) — skip framework upgrade"
fi

# --- 0. pull all project repos -----------------------------------------
pull_project_paths() {
  python3 - <<'PY'
import json, os, sys
try:
    reg = json.load(open("registry.json"))
    for p in reg.get("products", []):
        for proj in p.get("projects", []):
            path = proj.get("path", "").strip()
            if path:
                print(path)
except Exception as e:
    print(f"registry read error: {e}", file=sys.stderr)
PY
}

while IFS= read -r rel; do
  [ -z "$rel" ] && continue
  # expand ~ and resolve relative to HUB
  expanded="${rel/#\~/$HOME}"
  [[ "$expanded" != /* ]] && expanded="$HUB/$expanded"
  # normalize (resolve ../)
  expanded="$(cd "$expanded" 2>/dev/null && pwd)" || { echo "pull skipped (not found): $rel"; continue; }
  if [ -d "$expanded/.git" ]; then
    out=$(git -C "$expanded" pull --ff-only 2>&1) \
      && echo "pulled: $rel" \
      || echo "pull skipped ($rel): $out"
  fi
done < <(pull_project_paths)

# pull the hub itself if it is a git checkout with a remote
if [ -d "$HUB/.git" ] && git -C "$HUB" remote | grep -q .; then
  git -C "$HUB" pull --ff-only 2>&1 || echo "hub pull skipped (continuing)"
elif [ -d "$HUB/.git" ]; then
  echo "hub: no git remote — local-only (set a private origin for nightly backup; see scripts/detach-framework-remote.sh)"
fi

# --- 0b. reconcile deferred wakes (overdue fire / dead timers) ------------
if [ -x "$HUB/scripts/defer.sh" ]; then
  echo "nightly: reconciling deferred wakes..."
  bash "$HUB/scripts/defer.sh" --reconcile --hub "$HUB" \
    || echo "nightly: defer reconcile failed (continuing)"
else
  echo "nightly: defer.sh missing — skip reconcile"
fi

# --- 0c. refresh journal search index --------------------------------------
# Keyword FTS over hub + product journals (see docs/ARCHITECTURE.md, journal_search).
# Incremental + idempotent; stale-on-query also rebuilds before searches.
if [ -x "$HUB/scripts/journal-index.sh" ]; then
  echo "nightly: refreshing journal search index..."
  bash "$HUB/scripts/journal-index.sh" --hub "$HUB" \
    || echo "nightly: journal index rebuild failed (continuing)"
else
  echo "nightly: journal-index.sh missing — skip"
fi

# --- 0d. rotate + cap hub logs (size caps, gzip archives, 1-2 generations) --
# Every logs/*.log / *.stderr / *.jsonl over the cap (default 512K) is rotated:
# oversized file -> <name>.1.gz (older generations dropped), fresh active file
# keeps the last 64K so recent structured.log events stay readable.
if [ -f "$HUB/scripts/log-rotate.js" ]; then
  echo "nightly: rotating hub logs..."
  node "$HUB/scripts/log-rotate.js" --hub "$HUB" \
    || echo "nightly: log rotation failed (continuing)"
else
  echo "nightly: log-rotate.js missing — skip"
fi

# --- 0d2. sweep stale FIFOs / temp files out of logs/ -----------------------
# A stale named pipe in logs/ hangs every recursive grep that walks the hub
# (2026-12-26 incident: 22 leftover dispatch-*.stderr.NNN.fifo files). Dispatch
# wrappers now create their FIFOs in a per-run tmpdir with an EXIT trap; this
# sweep is the backstop for anything that still leaks through. Remove every
# fifo/socket in logs/ older than a day (a fifo has no legitimate long-term
# life there) plus temp files and leftover per-run tmpdirs older than a day.
if [ -d "$HUB/logs" ]; then
  echo "nightly: sweeping stale fifos/temp files from logs/..."
  find "$HUB/logs" \( -type p -o -type s \) -mtime +0 -print -delete 2>/dev/null |
    while IFS= read -r f; do echo "  removed fifo/socket: $f"; done
  find "$HUB/logs" -type f \( -name '*.fifo' -o -name '*.tmp' \) -mtime +0 -print -delete 2>/dev/null |
    while IFS= read -r f; do echo "  removed temp file: $f"; done
  find "$HUB/logs" -maxdepth 1 -type d -name '.dispatch-*' -mtime +0 -exec rm -rf {} + 2>/dev/null
fi

# --- 0e. live-vs-public drift report (non-fatal) ---------------------------
# The live hub is deploy-only for framework code (changes arrive via
# scripts/upgrade.sh from the public repo). Report any divergence between the
# live framework tree and public origin/main — as a report, never a failure.
# Full details land in logs/drift-report.txt.
if [ -f "$HUB/scripts/check-drift.sh" ]; then
  bash "$HUB/scripts/check-drift.sh" --hub "$HUB" \
    || echo "nightly: drift check errored (non-fatal, continuing)"
else
  echo "nightly: check-drift.sh missing — skip"
fi

# --- 0f. short-term memory promote-and-wipe --------------------------------
# Promote short-term cards still inside the retention window into the
# long-term stack (knowledge-stack/promotions/), then wipe the short-term
# store so it stays small and fast. Cursor is untouched; idempotent.
if [ -f "$HUB/scripts/short-term-promote.js" ]; then
  echo "nightly: short-term memory promote-and-wipe..."
  node "$HUB/scripts/short-term-promote.js" --hub "$HUB" \
    || echo "nightly: short-term promote-and-wipe failed (continuing)"
else
  echo "nightly: short-term-promote.js missing — skip"
fi

# --- 1. route -------------------------------------------------------------
"$HUB/scripts/router.sh"

# --- 1b. sweep expired DGen form responses (sensitive; never persist) ------
node "$HUB/scripts/bizagent-control-plane.js" form-sweep --hub "$HUB" 2>/dev/null \
  || echo "nightly: form sweep failed (continuing)"

# --- 2. archive stale inbox messages -------------------------------------
DAYS="$(python3 -c '
import json
try:
    print(int(json.load(open("registry.json"))["settings"]["archive_after_days"]))
except Exception:
    print(30)
' 2>/dev/null || echo 30)"

archived=0
INBOXES=("$HUB/inbox")
for d in "$HUB"/agents/*/inbox; do
  [ -d "$d" ] && INBOXES+=("$d")
done

for ib in "${INBOXES[@]}"; do
  [ -d "$ib" ] || continue
  mkdir -p "$ib/archive"
  while IFS= read -r msg; do
    [ -e "$msg" ] || continue
    mv "$msg" "$ib/archive/"
    echo "archived (unactioned > ${DAYS}d): $(basename "$msg")"
    archived=$((archived + 1))
  done < <(find "$ib" -maxdepth 1 -type f -name '*.md' -mtime "+${DAYS}" 2>/dev/null)
done

echo "nightly: $archived stale message(s) archived"

# --- 3. prune old archive files (makeover: settings.tuning.archive) -----
# Deletes aged *.md under */archive/ dirs. Default retention 15 days.
# Controlled by registry.json settings.tuning.archive.prune_on_nightly (default true).
PRUNE_ON="$(python3 -c '
import json
try:
    arch = json.load(open("registry.json")).get("settings", {}).get("tuning", {}).get("archive", {})
    print("0" if arch.get("prune_on_nightly") is False else "1")
except Exception:
    print("1")
' 2>/dev/null || echo 1)"
if [ "$PRUNE_ON" = "1" ] && [ -x "$HUB/scripts/prune-archives.sh" ]; then
  echo "nightly: pruning archives..."
  bash "$HUB/scripts/prune-archives.sh" "$HUB" || echo "nightly: archive prune failed (continuing)"
else
  echo "nightly: archive prune skipped"
fi

# --- 4. optional: commit + push (subcommand) -----------------------------
# Usage: scripts/nightly.sh push
# Called at the *end* of NIGHTLY.md after journals/sitemaps so product repos
# and the hub ops repo are backed up. Never points at the public framework.
if [ "${1:-}" = "push" ]; then
  # Only the public framework repo — private remotes named bizagent-ops etc. are fine.
  is_public_framework_url() {
    local url
    url="$(echo "$1" | tr '[:upper:]' '[:lower:]')"
    case "$url" in
      *github.com[/:]oddbeakerllc/bizagent.git*|*github.com[/:]oddbeakerllc/bizagent)
        return 0 ;;
    esac
    return 1
  }

  # Staleness guard: the nightly pulls at step 0, but the agent pass in between
  # can take hours — same-day fixes may land on the remote during that window,
  # and a skipped step-0 pull (dirty tree, network error) leaves the tree stale.
  # Re-fetch and reconcile BEFORE `git add -A` so a stale tree is never baked
  # into a commit, and never push over newer remote heads (no force, ever).
  sync_with_remote() {
    local dir="$1" label="$2" up remote branch behind ahead
    (
      cd "$dir" || exit 1
      up="$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
      [ -z "$up" ] && return 0  # no upstream configured: nothing to sync against
      remote="${up%%/*}"
      branch="${up#*/}"
      if ! git fetch --quiet "$remote" 2>/dev/null; then
        echo "nightly: FETCH FAILED ($label): cannot fetch $remote — skipping commit+push (refusing to commit a possibly-stale tree); check network/remote and retry"
        return 1
      fi
      behind="$(git rev-list --count "HEAD..$up" 2>/dev/null || echo 0)"
      ahead="$(git rev-list --count "$up..HEAD" 2>/dev/null || echo 0)"
      if [ "$behind" -gt 0 ] && [ "$ahead" -eq 0 ]; then
        echo "nightly: $label is behind $up by $behind commit(s) — fast-forwarding before commit (never commit a stale tree)"
        if ! git merge --ff-only "$up" 2>&1; then
          echo "nightly: FAST-FORWARD FAILED ($label): local changes conflict with $up — skipping commit+push; reconcile manually (git status / git stash), never discard local work"
          return 1
        fi
      elif [ "$behind" -gt 0 ] && [ "$ahead" -gt 0 ]; then
        echo "nightly: DIVERGED ($label): $ahead unpushed local commit(s) vs $behind newer commit(s) on $up — refusing to commit/push over newer remote heads; reconcile manually (git pull --rebase), never force-push"
        return 1
      fi
      return 0
    )
  }

  commit_and_push() {
    local dir="$1" label="$2"
    [ -d "$dir/.git" ] || return 0
    # Refuse to push to a public framework URL if that is the only remote.
    local bad=0 r url
    while read -r r; do
      [[ -z "$r" ]] && continue
      url="$(git -C "$dir" remote get-url "$r" 2>/dev/null || true)"
      if is_public_framework_url "$url"; then
        echo "push refused ($label): remote $r points at public framework ($url)"
        bad=1
      fi
    done < <(git -C "$dir" remote)
    if [ "$bad" -eq 1 ]; then
      return 0
    fi
    if git -C "$dir" remote 2>/dev/null | grep -q .; then
      sync_with_remote "$dir" "$label" || return 0
    fi
    (
      cd "$dir" || exit 0
      git add -A 2>/dev/null || true
      if git status --porcelain 2>/dev/null | grep -q .; then
        git commit -m "nightly: ${label} $(date -u +%Y-%m-%d)" 2>&1 \
          || echo "commit skipped ($label)"
      else
        echo "clean: $label"
      fi
      if git remote 2>/dev/null | grep -q .; then
        git push 2>&1 && echo "pushed: $label" \
          || echo "push REJECTED ($label): remote refused the push (newer remote head?) — NOT force-pushing; reconcile manually (git pull --rebase) and retry"
      else
        echo "no remote: $label (local commit only, if any)"
      fi
    )
  }

  echo "nightly: commit + push product projects and hub..."
  while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    expanded="${rel/#\~/$HOME}"
    [[ "$expanded" != /* ]] && expanded="$HUB/$expanded"
    expanded="$(cd "$expanded" 2>/dev/null && pwd)" || continue
    commit_and_push "$expanded" "$rel"
  done < <(pull_project_paths)

  # Ensure hub.remote from registry is wired if present and hub has no remote.
  if [ -d "$HUB/.git" ] && ! git -C "$HUB" remote | grep -q .; then
    hub_remote="$(python3 - <<'PY' 2>/dev/null || true
import json
try:
    print((json.load(open("registry.json")).get("hub") or {}).get("remote") or "")
except Exception:
    pass
PY
)"
    if [ -n "$hub_remote" ]; then
      git -C "$HUB" remote add origin "$hub_remote" 2>/dev/null \
        && echo "hub: added origin from registry hub.remote" \
        || true
    fi
  fi
  commit_and_push "$HUB" "hub"

  if [ -d "$HUB/.git" ] && ! git -C "$HUB" remote | grep -q .; then
    echo "hub: still no private remote — journals/KS stay local only"
    echo "  tip: git remote add origin <private-url>  OR set hub.remote in registry.json"
  fi
fi

# --- enterprise company sync (no-op when not connected) --------------------
# While connected to the Enterprise Server, push the company/ tree so the
# box's daily compile includes this hub's company knowledge (spec §8).
if [ -x "$HUB/scripts/enterprise-sync.sh" ]; then
  bash "$HUB/scripts/enterprise-sync.sh" || echo "nightly: enterprise-sync failed (continuing)"
fi
