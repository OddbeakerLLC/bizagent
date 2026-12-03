#!/usr/bin/env bash
# test-install-ps1-harness.sh — run the install.ps1 Docker harness
# (tests/install-ps1-harness/) against the repo's install.ps1.
#
# Skips (exit 0, not fail) when Docker is unavailable or the harness image
# cannot be built — the harness needs network on first use to pull the pwsh
# base image. See tests/install-ps1-harness/README.md.
#
# The one-time pre-fix bug demonstration (--old, strict51 mode) is documented
# in the README and is not part of the suite: after the fix commit there is no
# pre-fix script at HEAD to point it at.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fail() { echo "  FAIL: $1"; exit 1; }

if ! command -v docker >/dev/null 2>&1; then
  echo "  SKIP: docker not available — install.ps1 harness not run"
  exit 0
fi

if ! bash "$ROOT/tests/install-ps1-harness/run.sh" "$ROOT/install.ps1"; then
  fail "install.ps1 harness scenarios failed (pwsh 7 mode)"
fi

# Strict 5.1 mode (pwsh 6.2 = Windows PowerShell 5.1 stderr semantics): the
# fixed script must pass every scenario under 5.1 rules too. Only when that
# image is already available locally — never pull a second base image from
# the test suite.
if docker image inspect bizagent-install-ps1-harness:strict51 >/dev/null 2>&1; then
  if ! bash "$ROOT/tests/install-ps1-harness/run.sh" --strict51 "$ROOT/install.ps1"; then
    fail "install.ps1 harness scenarios failed (strict-5.1 mode)"
  fi
else
  echo "  SKIP: strict51 image not built locally — 5.1-semantics mode not run (see tests/install-ps1-harness/README.md)"
fi

echo "  ok: install.ps1 harness green"
