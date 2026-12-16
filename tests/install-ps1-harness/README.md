# install.ps1 harness — Windows installer tests without Windows

`install.ps1` (the Windows one-liner installer) can only truly run on Windows,
which no BizAgent development host has. This harness runs it inside Docker
under **pwsh** with the Windows-only pieces faked or mocked, so the failure
classes that used to surface as "the PowerShell window just closed" become
repeatable, assertable scenarios.

## What it reproduces

The original operator-reported bug: with WSL not installed, the installer
self-elevated, started the WSL install, and the window closed silently.

Root cause (confirmed empirically, see "Strict 5.1 mode" below): Windows
PowerShell 5.1 — the `powershell.exe` the one-liner runs under — turns every
stderr line of a native command into an error record, and with
`$ErrorActionPreference = 'Stop'` (set at the top of the installer) the first
stderr line of `wsl.exe ... 2>&1` / `2>$null` raises a terminating
`NativeCommandError`. `wsl.exe` writes progress/error text to stderr
routinely (including `wsl -l -q` on a machine where WSL is not enabled). The
unhandled terminating error killed the script, and because the elevated
relaunch runs in its own `powershell.exe -File` window, that window simply
closed — no `Die()` message, no pause.

pwsh 7.2+ removed that stderr/EAP coupling, so the bug only reproduces under
the strict-5.1 image (pwsh 6.2, the last engine with 5.1 semantics).

## Layout

- `Dockerfile` — pwsh 7.x image (default mode).
- `Dockerfile.strict51` — pwsh 6.2 image (5.1 stderr semantics; needed for `--old`).
- `run.sh` — builds the image and runs the harness; mounts the script under test.
- `harness/run-tests.ps1` — scenario matrix + assertions.
- `harness/driver.ps1` — child process: mocks Windows-only cmdlets, dot-sources the script under test.
- `harness/fake-wsl.ps1` — fake `wsl.exe` (deployed on PATH under that exact name) driven by `FAKE_WSL_*` env vars; emits real UTF-16LE for `-l -q` and logs every invocation.

## Scenarios

1. no-WSL + admin + `wsl --install` writes stderr → must complete (the bug).
2. no-WSL + admin + install needs reboot (3010) → explicit reboot instructions, exit 3010.
3. no-WSL + admin + install fails → clear error, exit 1.
4. same as 3 with `-PauseOnExit` → the window pauses before closing.
5. WSL + Ubuntu present → runs the Linux installer, success.
6. WSL present, Ubuntu missing → distro install path, completes.
7. no-WSL + non-admin → mocked UAC elevation relaunch completes.
8. Linux installer step fails → clear error + retry message, exit 1.
9. Windows 11 22H2+ (FAKE_WINDOWS_BUILD=22631) → `.wslconfig` written with
   `networking=mirrored`, output tells the user to run `wsl --shutdown`.
10. existing `.wslconfig` → `networking=mirrored` merged under `[wsl2]`,
    every pre-existing line/section preserved.
11. `.wslconfig` already has `networking=mirrored` → idempotent ok, file untouched.
12. `.wslconfig` pins `networking=nat` → left untouched with a plain-English note.
13. Windows 10 build (default 19045) → mirrored networking skipped with a note,
    no `.wslconfig` created.

## Usage

```bash
# fixed script, all scenarios (pwsh 7):
tests/install-ps1-harness/run.sh

# a specific copy of the script:
tests/install-ps1-harness/run.sh /path/to/install.ps1

# reproduce the original bug with the pre-fix script (needs strict51):
git show <rev>:install.ps1 > /tmp/old-install.ps1
tests/install-ps1-harness/run.sh --strict51 install.ps1 --old /tmp/old-install.ps1
```

`--strict51` runs everything under pwsh 6.2 (5.1 semantics); the fixed script
passes all scenarios there too, and the pre-fix script demonstrably dies on
`wsl.exe` stderr output.

## Harness-only seams in install.ps1

- `BIZAGENT_PS1_TEST_FORCE_ADMIN=1|0` — forces `Test-Admin` true/false.
- `BIZAGENT_PS1_TEST_PAUSE=1` (driver-side) — runs the script with `-PauseOnExit`.
- `FAKE_WINDOWS_BUILD` — Windows build number reported by the mocked
  `Get-CimInstance` (default 19045 = Windows 10 22H2; set 22631+ for the
  mirrored-networking scenarios). `USERPROFILE` is pointed at the scenario
  work dir so `.wslconfig` writes land there and can be asserted on.

Both are documented in the installer header and never set in real use.

## Known emulation limits

- pwsh 7 cannot reproduce 5.1's redirected-stderr termination; that is why
  `--strict51` exists. The fixed script is hardened against **both**
  mechanisms (`Invoke-Native`/`Invoke-NativeInteractive` relax EAP and clear
  `PSNativeCommandUseErrorActionPreference` around every native call).
- Exit codes are truncated to 8 bits on Linux (3010 → 194); the runner
  accounts for that.
- The driver dot-sources the script, where `exit` inside a `try` block ends
  only the script, not the process; the driver propagates `$LASTEXITCODE`.
  With `-File` (the real-world invocation) `exit` behaves normally — verified.
