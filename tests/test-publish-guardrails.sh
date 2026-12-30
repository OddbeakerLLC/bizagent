#!/usr/bin/env bash
# test-publish-guardrails.sh — the public-repo privacy guardrails:
#   scripts/publish-check.sh        (content scan: manual/CI + pre-push range mode)
#   scripts/check-forbidden-paths.sh (forbidden operational paths in a tree)
#   hooks/pre-push                   (wires both into git push for the public remote)
#   scripts/check-drift.sh           (live-vs-public drift report, non-fatal)
#   .github/workflows/publish-check.yml, .gitignore hardening, docs/NEVER-PUBLIC.md
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.."
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "ok: $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# --- static: files exist and wire together -----------------------------------
check "CI workflow exists and runs both scans" \
  "grep -q 'publish-check.sh' .github/workflows/publish-check.yml && grep -q 'check-forbidden-paths.sh' .github/workflows/publish-check.yml"
check "hooks/pre-push invokes check-forbidden-paths.sh" \
  "grep -q 'check-forbidden-paths.sh' hooks/pre-push"
check "hooks/pre-push invokes publish-check.sh in pre-push mode" \
  "grep -q 'publish-check.sh\" --pre-push' hooks/pre-push"
check "hooks/pre-push guards only the public remote" \
  "grep -q 'github.com/OddbeakerLLC/bizagent' hooks/pre-push"
check "publish-check excludes its own pattern-text files" \
  "grep -q 'publish-check.patterns.example' scripts/publish-check.sh && grep -q 'test-publish-guardrails.sh' scripts/publish-check.sh"
check "publish-check has credential markers" \
  "grep -q 'BEGIN \[A-Z \]\*PRIVATE KEY' scripts/publish-check.sh"
check "publish-check scans for conflict-marker lines (unresolved-merge guard)" \
  "grep -q \"CONFLICT_PATTERN='\\^(<<<<<<<|>>>>>>>)'\" scripts/publish-check.sh"
check "publish-check fails on unmerged index state (git ls-files -u)" \
  "grep -q 'ls-files -u' scripts/publish-check.sh && grep -q 'fail_conflict' scripts/publish-check.sh"
check "nightly wires the drift check non-fatally" \
  "grep -q 'check-drift.sh' scripts/nightly.sh && grep -q 'non-fatal' scripts/nightly.sh"
check ".gitignore ignores operator patterns file" \
  "git check-ignore -q scripts/publish-check.patterns"
check ".gitignore ignores env variants and runtime artifacts" \
  "git check-ignore -q .env.production && git check-ignore -q x.pid && git check-ignore -q x.sock && git check-ignore -q x.session && git check-ignore -q secrets/k.txt"
check ".gitignore ignores hub runtime scratch (serve/)" \
  "git check-ignore -q serve/x"
check "never-public doc exists and lists enforcement layers" \
  "test -f docs/NEVER-PUBLIC.md && grep -q 'hooks/pre-push' docs/NEVER-PUBLIC.md && grep -q 'publish-check.yml' docs/NEVER-PUBLIC.md"
check "no operator-identifying defaults in migrate script" \
  "! grep -qE 'tmanso|sm00' scripts/migrate-to-bizagent-host.sh"
check "migrate script requires an explicit target" \
  "grep -q 'no migration target' scripts/migrate-to-bizagent-host.sh"
check "no /home/bizagent paths in tracked docs" \
  "! grep -rq '/home/bizagent' docs/"
check "gmail-watch module is not in the public tree (private-only overlay)" \
  "! test -e control-plane/lib/gmail-watch.js && ! test -e tests/test-gmail-watch.sh"
check "no gmail_watch settings/wiring references in tracked framework files" \
  "! grep -rq 'gmail_watch\|gmail-watch' control-plane/ scripts/ templates/ install/ agent-runtime/src/ docs/ README.md AGENT.md tests/ --exclude=test-publish-guardrails.sh --exclude=check-forbidden-paths.sh 2>/dev/null"
check "protocol-v2 sandbox spike is not in the public tree (private-only)" \
  "! test -e sandbox/protocol-v2 && ! test -e tests/test-sandbox-v2.sh"
check "server.js boots local overlay modules from .bizagent/overlay-modules.json" \
  "grep -q 'overlay-modules.json' control-plane/server.js && grep -q 'overlay_module_error' control-plane/server.js"
check "factory-reset repair preserves local overlay files (overlay-preserve.txt)" \
  "grep -q 'overlay-preserve.txt' scripts/factory-reset.sh && grep -q 'overlay_stash' scripts/factory-reset.sh && grep -q 'overlay_restore' scripts/factory-reset.sh"
check "check-drift excludes overlay-preserve paths from the drift report" \
  "grep -q 'overlay-preserve.txt' scripts/check-drift.sh"
check "never-public doc documents the private-only overlay arrangement" \
  "grep -q 'Private-only overlay modules' docs/NEVER-PUBLIC.md && grep -q 'overlay-modules.json' docs/NEVER-PUBLIC.md && grep -q 'overlay-preserve.txt' docs/NEVER-PUBLIC.md"

# --- functional: temp repo behavior ------------------------------------------
ROOT=$(pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
git init -q "$TMP/repo" && cd "$TMP/repo"
git config user.email t@example.com && git config user.name t
mkdir -p scripts docs
cp "$ROOT/scripts/publish-check.sh" scripts/
cp "$ROOT/scripts/check-forbidden-paths.sh" scripts/
cp "$ROOT/scripts/check-drift.sh" scripts/
chmod +x scripts/publish-check.sh scripts/check-forbidden-paths.sh
echo clean > README.md && git add -A && git commit -qm base

# 1. clean tree passes
bash scripts/publish-check.sh >/dev/null 2>&1 && ok "clean tree passes publish-check" || bad "clean tree passes publish-check"

# 2. planted credential is caught (tree mode)
echo 'token = sk-ABCDEFGHIJKLMNOPQRSTUVWXYZ123456' > leak.txt
git add leak.txt && git commit -qm leak
bash scripts/publish-check.sh >/dev/null 2>&1 && bad "planted sk- token caught (tree)" || ok "planted sk- token caught (tree)"
git reset -q --hard HEAD~1

# 3. operator-specific local patterns file is honored
echo 'myhost01' > scripts/publish-check.patterns
echo 'endpoint: http://myhost01:8787' > cfg.md
git add cfg.md && git commit -qm cfg
bash scripts/publish-check.sh >/dev/null 2>&1 && bad "operator marker from local patterns file caught" || ok "operator marker from local patterns file caught"
git reset -q --hard HEAD~1 && rm scripts/publish-check.patterns

# 4. forbidden-path check on a tree
mkdir -p .agent/journal company
echo secret-journal > .agent/journal/2026-01-01.md
echo company-data > company/x.md
git add -A -f && git commit -qm ops
bash scripts/check-forbidden-paths.sh HEAD >/dev/null 2>&1 && bad "forbidden paths caught in tree" || ok "forbidden paths caught in tree"
git reset -q --hard HEAD~1
bash scripts/check-forbidden-paths.sh HEAD >/dev/null 2>&1 && ok "clean tree passes forbidden-path check" || bad "clean tree passes forbidden-path check"

# 4b. private-only overlay module paths are forbidden (gmail-watch class)
mkdir -p control-plane/lib tests
echo 'private overlay module' > control-plane/lib/gmail-watch.js
echo 'private overlay test' > tests/test-gmail-watch.sh
git add -A -f && git commit -qm overlay
bash scripts/check-forbidden-paths.sh HEAD >/dev/null 2>&1 && bad "gmail-watch overlay paths caught in tree" || ok "gmail-watch overlay paths caught in tree"
git reset -q --hard HEAD~1

# 4c. private-only sandbox spike paths are forbidden (protocol-v2 class)
mkdir -p sandbox/protocol-v2 tests
echo 'private spike' > sandbox/protocol-v2/dispatch.js
echo 'private spike test' > tests/test-sandbox-v2.sh
git add -A -f && git commit -qm spike
bash scripts/check-forbidden-paths.sh HEAD >/dev/null 2>&1 && bad "protocol-v2 sandbox paths caught in tree" || ok "protocol-v2 sandbox paths caught in tree"
git reset -q --hard HEAD~1

# 5. pre-push range mode catches content committed earlier (not just tip)
echo 'venice_ABCDEFGHIJK' > old-leak.md
git add old-leak.md && git commit -qm oldleak
ZERO=0000000000000000000000000000000000000000
BASE=$(git rev-parse HEAD~1)
TIP=$(git rev-parse HEAD)
printf '%s %s refs/heads/main %s\n' "$ZERO" "$TIP" "$ZERO" | bash scripts/publish-check.sh --pre-push origin >/dev/null 2>&1 \
  && bad "pre-push range scan catches older leaking commit" || ok "pre-push range scan catches older leaking commit"
# a clean outgoing range passes
git reset -q --hard "$BASE"
echo more > README.md && git add README.md && git commit -qm tip
TIP=$(git rev-parse HEAD)
printf '%s %s refs/heads/main %s\n' "$BASE" "$TIP" "$BASE" | bash scripts/publish-check.sh --pre-push origin >/dev/null 2>&1 \
  && ok "pre-push range scan passes when range is clean" || bad "pre-push range scan passes when range is clean"
git reset -q --hard "$BASE"

# 5b. unresolved-merge guard: conflict markers in the tree are caught
cat > conflict.md <<'EOF'
start
<<<<<<< HEAD
ours
=======
theirs
>>>>>>> branch
end
EOF
git add conflict.md && git commit -qm markers
bash scripts/publish-check.sh >/dev/null 2>&1 && bad "conflict markers caught (tree)" || ok "conflict markers caught (tree)"
# pre-push range mode catches a marker commit too (the ship path)
ZERO=0000000000000000000000000000000000000000
MTIP=$(git rev-parse HEAD)
printf '%s %s refs/heads/main %s\n' "$ZERO" "$MTIP" "$ZERO" | bash scripts/publish-check.sh --pre-push origin >/dev/null 2>&1 \
  && bad "conflict markers caught (pre-push range)" || ok "conflict markers caught (pre-push range)"
git reset -q --hard HEAD~1
# mid-line marker text (test files grepping for '<<<<<<<') must NOT trip the guard
echo "grep -q '<<<<<<<' \"\$file\" && echo conflicted" > marker-grep.sh
git add marker-grep.sh && git commit -qm midline
bash scripts/publish-check.sh >/dev/null 2>&1 && ok "mid-line marker text passes (no false positive)" || bad "mid-line marker text passes (no false positive)"
git reset -q --hard HEAD~1

# 5c. unresolved-merge guard: unmerged index state is caught, resolved state passes
git checkout -qb side
echo side > conflict.txt && git add conflict.txt && git commit -qm side
git checkout -q main 2>/dev/null || git checkout -q master
echo main > conflict.txt && git add conflict.txt && git commit -qm main
git merge side >/dev/null 2>&1   # leaves unmerged index entries
u=$(git ls-files -u | head -n 1)
[ -n "$u" ] || bad "sandbox merge actually conflicted (test setup)"
bash scripts/publish-check.sh >/dev/null 2>&1 && bad "unmerged index state caught" || ok "unmerged index state caught"
echo resolved > conflict.txt && git add conflict.txt && git commit -qm merged
bash scripts/publish-check.sh >/dev/null 2>&1 && ok "resolved merge passes publish-check" || bad "resolved merge passes publish-check"

# 6. check-drift.sh: non-hub tree skips cleanly
bash scripts/check-drift.sh --hub "$TMP/repo" >/dev/null 2>&1 && ok "check-drift skips non-hub tree (exit 0)" || bad "check-drift skips non-hub tree (exit 0)"

echo "publish-guardrails: passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
