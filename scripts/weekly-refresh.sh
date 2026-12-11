#!/usr/bin/env bash
# weekly-refresh.sh
#
# Orchestrates the weekly Knowledge Stack refresh with minimal LLM usage.
# Mechanical steps (timestamp read, company-change detection, per-agent messaging,
# router run, agent spawn/collect, source-doc copy, manifest write, journal bullet)
# are scripted. Only the two judgment steps invoke LLM:
#   1. PTL synthesizing company docs (if changes detected)
#   2. Each product agent deciding "no update vs update" and returning overview
#
# This script replaces the previous approach of running the PTL agent for the
# entire WEEKLY.md flow, which could exceed MAX_ITERATIONS with many products.
#
# Exit codes:
#   0 - success
#   1 - knowledge_stack disabled
#   2 - missing registry or other config error
#   3 - agent spawn/collect failure (continues with remaining agents)
#   4 - company synthesis failure
#
set -u

HUB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$HUB"

# shellcheck source=lib/log-ts.sh
. "$HUB/scripts/lib/log-ts.sh"

# Timestamp for this run
RUN_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
RUN_DATE="$(date -u +%Y-%m-%d)"
STACK="$HUB/knowledge-stack"

# Provenance tracking (source paths + revisions, removal reconciliation,
# overview revision stamping). Best-effort: never fails the refresh.
# shellcheck source=lib/ks-provenance.sh
. "$HUB/scripts/lib/ks-provenance.sh"

# --- Helper functions -------------------------------------------------------

log() { printf '%s [weekly-refresh] %s\n' "$(bizagent_ts)" "$*"; }
err() { printf '%s [weekly-refresh] ERROR: %s\n' "$(bizagent_ts)" "$*" >&2; }

# Read a value from registry.json using node
registry_get() {
  local path="$1"
  node -e "
    const data = require('./registry.json');
    const parts = '$path'.split('.');
    let val = data;
    for (const p of parts) { val = val?.[p]; }
    console.log(val ?? '');
  " 2>/dev/null
}

# Get list of product slugs from registry
get_product_slugs() {
  node -e "
    const reg = require('./registry.json');
    (reg.products || []).forEach(p => console.log(p.slug));
  " 2>/dev/null
}

# Get last refresh timestamp from MANIFEST.md (or epoch if missing)
get_last_refresh() {
  local manifest="$HUB/knowledge-stack/MANIFEST.md"
  if [[ ! -f "$manifest" ]]; then
    echo "1970-01-01T00:00:00Z"
    return
  fi
  # Extract timestamp from header line
  local ts
  ts="$(grep -m1 '^Last refresh:' "$manifest" 2>/dev/null | sed 's/^Last refresh: //' || true)"
  if [[ -z "$ts" ]]; then
    echo "1970-01-01T00:00:00Z"
  else
    echo "$ts"
  fi
}

# Check if company/ has files newer than last refresh
company_has_newer_files() {
  local last_ts="$1"
  local company_dir="$HUB/company"
  
  if [[ ! -d "$company_dir" ]]; then
    return 1
  fi
  
  # Check for files newer than last_ts
  find "$company_dir" -type f -newermt "$last_ts" 2>/dev/null | head -1 | grep -q .
}

# Check for [Company] journal bullets since last refresh
company_journal_has_changes() {
  local last_ts="$1"
  local journal_dir="$HUB/journal"
  
  if [[ ! -d "$journal_dir" ]]; then
    return 1
  fi
  
  # Convert last_ts to date for comparison
  local last_date
  last_date="$(date -d "$last_ts" +%Y-%m-%d 2>/dev/null || echo "1970-01-01")"
  
  # Find journal files since last_date and check for [Company] bullets
  local found=1
  while IFS= read -r file; do
    [[ -z "$file" ]] && continue
    local file_date
    file_date="$(basename "$file" .md)"
    if [[ "$file_date" > "$last_date" ]] || [[ "$file_date" == "$last_date" ]]; then
      if grep -q '\[Company\]' "$file" 2>/dev/null; then
        found=0
        break
      fi
    fi
  done < <(find "$journal_dir" -name "*.md" -type f 2>/dev/null | sort)
  
  return $found
}

# Write a message to an agent's inbox (via the format-aware mail writer +
# router). Goes through writeOutboxMessage so the filename/body conform to the
# active mail format — legacy frontmatter today, v2 filename-is-the-envelope
# (single hub-wide outbox) when settings.mail_v2 is on. Hand-writing outbox
# files here would be quarantined unread under v2.
write_agent_request() {
  local slug="$1"
  local subject="$2"
  local body="$3"

  local body_file
  body_file="$(mktemp "${TMPDIR:-/tmp}/weekly-refresh-body.XXXXXX")"
  printf '%s\n' "$body" > "$body_file"
  if ! node "$HUB/scripts/bizagent-control-plane.js" write-message \
      --hub "$HUB" --from hub --to "$slug" --subject "$subject" \
      --body-file "$body_file"; then
    rm -f "$body_file"
    err "Could not queue refresh request to $slug"
    return 1
  fi
  rm -f "$body_file"
  log "Queued refresh request to $slug (outbox -> router)"
}

# Write a message to hub's inbox for company synthesis (same format-aware
# path: hub outbox -> router -> hub inbox).
write_hub_request() {
  local subject="$1"
  local body="$2"

  local body_file
  body_file="$(mktemp "${TMPDIR:-/tmp}/weekly-refresh-body.XXXXXX")"
  printf '%s\n' "$body" > "$body_file"
  if ! node "$HUB/scripts/bizagent-control-plane.js" write-message \
      --hub "$HUB" --from hub --to hub --subject "$subject" \
      --body-file "$body_file"; then
    rm -f "$body_file"
    err "Could not queue company synthesis request"
    return 1
  fi
  rm -f "$body_file"
  log "Queued company synthesis request (outbox -> router)"
}

# Run router to move outbox messages to inboxes
run_router() {
  log "Running router..."
  if ! "$HUB/scripts/router.sh" 2>&1; then
    err "Router failed"
    return 1
  fi
  log "Router completed"
  return 0
}

# Spawn an agent and wait for it to complete
# Uses run-agent.sh with a focused prompt
spawn_agent_for_ks() {
  local slug="$1"
  
  log "Spawning agent: $slug"
  
  # The agent's .dispatch.md already tells it to check inbox and process messages
  # We just need to run the agent with a focused prompt
  local prompt="Process your inbox. You have a Knowledge Stack refresh request. Follow the instructions in that message. After processing, archive the message."
  
  if ! "$HUB/scripts/run-agent.sh" "$prompt" 2>&1; then
    err "Agent $slug failed"
    return 1
  fi
  
  log "Agent $slug completed"
  return 0
}

# Spawn hub agent for company synthesis
spawn_hub_for_ks() {
  log "Spawning hub agent for company synthesis..."
  
  local prompt="Process your inbox. You have a weekly company synthesis request. Follow the instructions in that message. After processing, archive the message."
  
  if ! "$HUB/scripts/run-agent.sh" "$prompt" 2>&1; then
    err "Hub agent failed during company synthesis"
    return 1
  fi
  
  log "Hub agent completed"
  return 0
}

# Check if agent replied with "no update"
# Sets REPLY_FILE (path of the reply used) for downstream provenance parsing.
check_agent_no_update() {
  local slug="$1"

  local outbox="$HUB/agents/$slug/outbox"
  # v2 mail layout (scripts audit 2026-12-08): one hub-wide outbox — agent
  # replies land there as <utc-stamp>--<slug>--hub.md and the per-agent outbox
  # is not scanned. Search both; the pattern-filtered hub outbox is empty
  # noise under the legacy layout (legacy filenames use single hyphens).
  local hub_outbox="$HUB/outbox"

  # Find the most recent reply in the agent's outbox
  local reply_file
  reply_file="$( { find "$outbox" -name "*.md" -type f -newermt "$RUN_DATE" 2>/dev/null; \
                   find "$hub_outbox" -maxdepth 1 -name "*--$slug--hub.md" -type f -newermt "$RUN_DATE" 2>/dev/null; } | sort | tail -1)"

  if [[ -z "$reply_file" ]]; then
    # Fall back to any recent file
    reply_file="$( { find "$outbox" -name "*.md" -type f -mmin -10 2>/dev/null; \
                     find "$hub_outbox" -maxdepth 1 -name "*--$slug--hub.md" -type f -mmin -10 2>/dev/null; } | sort | tail -1)"
  fi

  REPLY_FILE="$reply_file"

  if [[ -z "$reply_file" ]]; then
    return 1  # No reply found, assume update needed
  fi
  
  # Check for "no update" in the reply
  if grep -qi "no update" "$reply_file" 2>/dev/null; then
    return 0  # No update
  fi
  
  return 1  # Has update
}

# Archive a message from inbox to inbox/archive
archive_inbox_message() {
  local slug="$1"
  
  local inbox="$HUB/agents/$slug/inbox"
  local archive="$inbox/archive"
  
  # Find and archive the KS refresh request. Legacy filename carries the
  # subject slug (*ks-refresh*); v2 filename-is-the-envelope is
  # <utc-stamp>--hub--<slug>.md (subject lives in the body, not the name).
  local msg_file
  msg_file="$(find "$inbox" -maxdepth 1 \( -name "*ks-refresh*.md" -o -name "*--hub--$slug.md" \) -type f 2>/dev/null | head -1)"
  
  if [[ -z "$msg_file" ]]; then
    # Fall back to any recent message
    msg_file="$(find "$inbox" -maxdepth 1 -name "*.md" -type f -mmin -10 2>/dev/null | head -1)"
  fi
  
  if [[ -n "$msg_file" ]]; then
    mkdir -p "$archive"
    mv "$msg_file" "$archive/"
    log "Archived $slug inbox message: $(basename "$msg_file")"
  fi
}

# Archive hub inbox message
archive_hub_inbox_message() {
  local inbox="$HUB/inbox"
  local archive="$inbox/archive"
  
  local msg_file
  # Legacy filename carries the subject slug; v2 filename-is-the-envelope for
  # the hub->hub synthesis request is <utc-stamp>--hub--hub.md (subject in body).
  msg_file="$(find "$inbox" -maxdepth 1 \( -name "*company-synthesis*.md" -o -name "*--hub--hub.md" \) -type f 2>/dev/null | head -1)"
  
  if [[ -n "$msg_file" ]]; then
    mkdir -p "$archive"
    mv "$msg_file" "$archive/"
    log "Archived hub inbox message: $(basename "$msg_file")"
  fi
}

# Write MANIFEST.md
write_manifest() {
  local stack="$HUB/knowledge-stack"
  local manifest="$stack/MANIFEST.md"
  
  mkdir -p "$stack"
  
  log "Writing MANIFEST.md..."
  
  {
    echo "# Knowledge Stack Manifest"
    echo ""
    echo "Last refresh: $RUN_TS"
    echo ""
    echo "## Files"
    echo ""
    
    # List all files in knowledge-stack with their metadata
    for file in "$stack"/*; do
      [[ -f "$file" ]] || continue
      local basename
      basename="$(basename "$file")"
      
      # Skip MANIFEST.md itself
      [[ "$basename" == "MANIFEST.md" ]] && continue
      
      # Determine owner
      local owner="hub"
      if [[ "$basename" =~ ^([a-z0-9-]+)- ]]; then
        owner="${BASH_REMATCH[1]}"
        # Check if this is a company file
        if [[ "$basename" =~ ^00-company ]]; then
          owner="hub"
        fi
      fi
      
      # Get file date (use file mtime)
      local file_date
      file_date="$(date -r "$file" +%Y-%m-%d 2>/dev/null || echo "$RUN_DATE")"
      
      # Determine source type
      local source="synthesized"
      if [[ "$basename" =~ \.pdf$ ]] || [[ "$basename" =~ \.txt$ ]]; then
        source="copied"
      fi
      
      # Provenance suffix (empty for files without recorded provenance)
      local prov
      prov="$(ks_prov_manifest_field "$basename")"
      
      echo "- $basename | owner: $owner | source: $source | date: $file_date$prov"
    done
  } > "$manifest"
  
  # Removals from this run's provenance reconciliation (visibility for PTL)
  if [[ -n "${KS_REMOVED_LIST:-}" ]]; then
    {
      echo ""
      echo "## Removed this refresh"
      echo ""
      for rf in $KS_REMOVED_LIST; do
        echo "- $rf (source document deleted from repo)"
      done
    } >> "$manifest"
  fi
  
  log "MANIFEST.md written"
}

# Append journal bullet
append_journal() {
  local message="$1"
  
  local journal_dir="$HUB/journal"
  local journal_file="$journal_dir/$RUN_DATE.md"
  
  mkdir -p "$journal_dir"
  
  if [[ ! -f "$journal_file" ]]; then
    echo "# $RUN_DATE" > "$journal_file"
    echo "" >> "$journal_file"
  fi
  
  echo "- [Maintenance] $message" >> "$journal_file"
  log "Appended journal bullet"
}

# --- Main flow -------------------------------------------------------------

# 1. Enablement check
ENABLED="$(registry_get 'knowledge_stack.enabled')"
if [[ "$ENABLED" != "true" ]]; then
  log "knowledge_stack disabled, exiting"
  exit 0
fi

# Enterprise lock (spec 2026-10-03, decision 4): while this hub is connected
# to the Enterprise Server, the enterprise daily job owns the company KS
# compile — the weekly refresh must not run here.
if grep -qs '"connected"[[:space:]]*:[[:space:]]*true' "$HUB/.bizagent/enterprise-server.json" 2>/dev/null; then
  log "connected to Enterprise Server — weekly KS refresh disabled (enterprise daily job owns compile)"
  exit 0
fi

# Run the existing weekly.sh for orphan cleanup
log "Running weekly.sh for orphan cleanup..."
"$HUB/scripts/weekly.sh" 2>&1 || err "weekly.sh had errors (continuing)"

# 2b. Removal reconciliation: stack copies whose recorded source document was
# deleted from the product repo are removed here (before agents run), so a
# stale copy can no longer answer questions as if current. Files without
# resolved provenance (legacy stacks) are never touched.
log "Reconciling Knowledge Stack removals (provenance)..."
KS_REMOVED_LIST=""
while IFS= read -r line; do
  [[ -z "$line" ]] && continue
  log "$line"
  if [[ "$line" == "REMOVED "* ]]; then
    local_name="${line#REMOVED }"
    local_name="${local_name%% (*}"
    KS_REMOVED_LIST="$KS_REMOVED_LIST $local_name"
  fi
done < <(ks_prov_reconcile)
if [[ -n "$KS_REMOVED_LIST" ]]; then
  log "Removed stale stack copies:$KS_REMOVED_LIST"
fi

# 2. Get last refresh timestamp
LAST_REFRESH="$(get_last_refresh)"
log "Last refresh: $LAST_REFRESH"

# 3. Check for company changes
NEEDS_COMPANY_SYNTHESIS="false"
if company_has_newer_files "$LAST_REFRESH"; then
  NEEDS_COMPANY_SYNTHESIS="true"
  log "Company has newer files"
elif company_journal_has_changes "$LAST_REFRESH"; then
  NEEDS_COMPANY_SYNTHESIS="true"
  log "Journal has [Company] changes"
fi

# 4. Company synthesis (if needed) - invoke PTL agent
if [[ "$NEEDS_COMPANY_SYNTHESIS" == "true" ]]; then
  log "Company changes detected, invoking PTL for synthesis..."
  
  # Write a message to hub's inbox for company synthesis
  write_hub_request "Weekly company synthesis" "Synthesize company Knowledge Stack contribution.

Last refresh: $LAST_REFRESH

Check company/ for files newer than the last refresh and scan journal/ for [Company] bullets since the last refresh.

If there are changes:
- Write 00-company-overview.md to knowledge-stack/
- Write topical files (00-company-mission.md, 00-company-news.md, etc.) as appropriate
- Overwrite prior versions

If no changes, leave existing 00-company-*.md files untouched.

This is a weekly maintenance task. Do not start any product work."
  
  # Spawn hub agent
  if spawn_hub_for_ks; then
    log "Company synthesis completed"
  else
    err "Company synthesis failed (continuing)"
  fi
  
  # Archive the synthesis message
  archive_hub_inbox_message
fi

# 5. Per-agent refresh
UPDATED_SLUGS=""
NO_UPDATE_SLUGS=""
FAILED_SLUGS=""

while IFS= read -r slug; do
  [[ -z "$slug" ]] && continue
  
  log "Processing product: $slug"
  
  # Write request message to agent's outbox
  write_agent_request "$slug" "Refresh your Knowledge Stack contribution. Last refresh: $RUN_DATE." \
    "Review your project(s) for changes since the last Knowledge Stack refresh ($LAST_REFRESH).

If there are meaningful updates:
- Write an overview file (<slug>-overview.md) to knowledge-stack/ with your contribution
- Copy any source documents (PDFs, specs, etc.) to knowledge-stack/ as <slug>-<basename>.<ext>
- Under a 'Source docs:' heading at the end of your reply, list the repo-relative path of every file you copied. These paths are recorded as provenance (with the source revision); on later refreshes, any stack copy whose source document no longer exists in your repo is removed automatically, so an accurate list keeps the stack trustworthy.

Keep checkable claims verifiable: in your overview, list factual claims under a 'Claims:' heading, one bullet per claim, each ending with a source reference in brackets — e.g. '- Login rewrite is finished [src: widgets-api/docs/auth.md]' or '- v2.1 shipped on 2026-10-01 [src: widgets-api@a1b2c3d]'. The ref is a <project>/<file path> or <project>@<commit>. Claims without a ref are recorded but cannot be mechanically re-verified.

If no meaningful updates since last refresh, reply with 'no update' — your existing files will be preserved, and the refresh will spot-check a few of your carried-over claims against your repo and record which ones you re-verified.

This is a weekly maintenance task. Do not start any product work."
  
  # Run router to move message to agent's inbox
  run_router || true
  
  # Spawn the agent
  if spawn_agent_for_ks "$slug"; then
    # Check if agent replied with "no update"
    REPLY_FILE=""
    if check_agent_no_update "$slug"; then
      log "Agent $slug: no update"
      NO_UPDATE_SLUGS="$NO_UPDATE_SLUGS $slug"
      # Quiet-week spot-check: instead of letting carried-over claims age
      # unexamined, re-verify a few against their recorded sources and stamp
      # which claims were checked (and when) into the overview footer.
      ks_prov_spot_check "$slug" | while IFS= read -r pl; do
        [[ -n "$pl" ]] && log "$pl"
      done
      ks_prov_stamp_claims "$slug"
    else
      log "Agent $slug: updated"
      UPDATED_SLUGS="$UPDATED_SLUGS $slug"
      # Provenance: record source path + revision for the docs the agent just
      # copied (parsed from its reply's "Source docs:" list), then stamp the
      # overview with the revisions it summarizes. Best-effort.
      ks_prov_record_for_slug "$slug" "$REPLY_FILE" | while IFS= read -r pl; do
        [[ -n "$pl" ]] && log "$pl"
      done
      ks_prov_stamp_overview "$slug"
      # Claim-level provenance: record the overview's "Claims:" block (text +
      # source ref per claim) and stamp the checked/unchecked footer.
      ks_prov_record_claims "$slug" "$STACK/$slug-overview.md" | while IFS= read -r pl; do
        [[ -n "$pl" ]] && log "$pl"
      done
      ks_prov_stamp_claims "$slug"
    fi
    
    # Archive the request message
    archive_inbox_message "$slug"
  else
    err "Failed to spawn agent $slug"
    FAILED_SLUGS="$FAILED_SLUGS $slug"
  fi
  
done < <(get_product_slugs)

# 6. Write MANIFEST.md
write_manifest

# 7. Append journal bullet
JOURNAL_MSG="Refreshed Knowledge Stack."
if [[ -n "$UPDATED_SLUGS" ]]; then
  JOURNAL_MSG="$JOURNAL_MSG Updated:$UPDATED_SLUGS."
fi
if [[ -n "$NO_UPDATE_SLUGS" ]]; then
  JOURNAL_MSG="$JOURNAL_MSG No update:$NO_UPDATE_SLUGS."
fi
if [[ -n "$FAILED_SLUGS" ]]; then
  JOURNAL_MSG="$JOURNAL_MSG Failed:$FAILED_SLUGS."
fi
if [[ -n "$KS_REMOVED_LIST" ]]; then
  JOURNAL_MSG="$JOURNAL_MSG Removed stale copies:$KS_REMOVED_LIST."
fi

append_journal "$JOURNAL_MSG"

log "Weekly refresh completed"
exit 0