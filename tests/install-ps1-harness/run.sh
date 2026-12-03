#!/usr/bin/env bash
# run.sh — run the install.ps1 harness in Docker (no Windows or host pwsh needed).
#
# Usage:
#   tests/install-ps1-harness/run.sh                       # test ./install.ps1 (repo default)
#   tests/install-ps1-harness/run.sh /path/to/install.ps1  # test a specific copy
#   tests/install-ps1-harness/run.sh <script> --old <old-install.ps1>
#                                                          # also demonstrate the
#                                                          # pre-fix silent death
#   tests/install-ps1-harness/run.sh --strict51 ...        # run under pwsh 6.2
#                                                          # (Windows PowerShell 5.1
#                                                          # stderr semantics —
#                                                          # required for --old)
#
# Two images:
#   default   pwsh 7.x   — modern semantics; validates the installer's behavior.
#   strict51  pwsh 6.2   — last engine with Windows PowerShell 5.1's
#                          "redirected native stderr + $ErrorActionPreference=
#                          'Stop' throws" behavior; reproduces the original bug.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tag="bizagent-install-ps1-harness:latest"
dockerfile="$here/Dockerfile"

if [ "${1:-}" = "--strict51" ]; then
  shift
  tag="bizagent-install-ps1-harness:strict51"
  dockerfile="$here/Dockerfile.strict51"
fi

script="${1:-$here/../../install.ps1}"
script="$(cd "$(dirname "$script")" && pwd)/$(basename "$script")"

docker build -f "$dockerfile" -t "$tag" "$here" >&2

args=(--rm -v "$(dirname "$script")":/mnt/script:ro)
cmd=(-Script "/mnt/script/$(basename "$script")")

if [ "${2:-}" = "--old" ]; then
  old="${3:?--old requires a path}"
  old="$(cd "$(dirname "$old")" && pwd)/$(basename "$old")"
  args+=(-v "$(dirname "$old")":/mnt/old:ro)
  cmd+=(-OldScript "/mnt/old/$(basename "$old")")
fi

exec docker run "${args[@]}" "$tag" "${cmd[@]}"
