#!/usr/bin/env pwsh
# fake-wsl.ps1 — stand-in for Windows wsl.exe used by the install.ps1 harness.
#
# Deployed as an executable file literally named `wsl.exe` on the harness PATH
# (pwsh on Linux resolves and executes it via its shebang). Behavior is driven
# by environment variables set per scenario by run-tests.ps1:
#
#   FAKE_WSL_STATE          absent | present | present-nodistro
#                           absent  -> `wsl -l -q` fails (WSL not enabled)
#                           present -> distros listed from FAKE_WSL_DISTROS
#                           present-nodistro -> exit 0, empty list
#                           After a successful `--install` the fake flips to
#                           'present' by writing <state-dir>/wsl-installed.
#   FAKE_WSL_DISTROS        comma-separated distro list (default "Ubuntu")
#   FAKE_WSL_INSTALL_STDOUT / FAKE_WSL_INSTALL_STDERR / FAKE_WSL_INSTALL_EXIT
#                           what `wsl --install -d <distro>` prints / returns
#   FAKE_WSL_USER           answer for `bash -lc 'id -un'` (default "alex")
#   FAKE_WSL_LINUX_EXIT     exit code for the BizAgent Linux installer command
#   FAKE_WSL_STATE_DIR      where the invocation log + state file live
#
# Every invocation is appended to <state-dir>/wsl-invocations.log so tests can
# assert which commands the installer ran.

$stateDir = $env:FAKE_WSL_STATE_DIR
if ($stateDir) { Add-Content -Path (Join-Path $stateDir 'wsl-invocations.log') -Value ("INVOKED: " + ($args -join ' ')) -ErrorAction SilentlyContinue }

function Write-Utf16([string]$s) {
    # Real wsl.exe emits UTF-16LE (with NUL padding) — reproduce that so the
    # installer's Clean-WslOut path is exercised for real.
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($s)
    [Console]::OpenStandardOutput().Write($bytes, 0, $bytes.Length)
}

$distro = 'Ubuntu'
if ($args -contains '--install') {
    $i = [array]::IndexOf($args, '-d')
    if ($i -ge 0 -and $i -lt ($args.Count - 1)) { $distro = $args[$i + 1] }
    if ($env:FAKE_WSL_INSTALL_STDOUT) { Write-Host $env:FAKE_WSL_INSTALL_STDOUT }
    if ($env:FAKE_WSL_INSTALL_STDERR) { [Console]::Error.WriteLine($env:FAKE_WSL_INSTALL_STDERR) }
    $code = 0
    if ($env:FAKE_WSL_INSTALL_EXIT) { $code = [int]$env:FAKE_WSL_INSTALL_EXIT }
    if ($code -eq 0 -and $stateDir) {
        # Install succeeded: WSL + distro now exist for subsequent calls.
        Set-Content -Path (Join-Path $stateDir 'wsl-installed') -Value $distro
    }
    exit $code
}

if ($args -contains '-l') {
    $state = $env:FAKE_WSL_STATE
    if (Test-Path (Join-Path $stateDir 'wsl-installed')) { $state = 'present' }
    if ($state -eq 'absent') {
        [Console]::Error.WriteLine('Windows Subsystem for Linux is not installed (fake).')
        exit 1
    }
    if ($state -eq 'present-nodistro') { exit 0 }
    $distros = $env:FAKE_WSL_DISTROS
    if (-not $distros) { $distros = 'Ubuntu' }
    Write-Utf16 (($distros -split ',') -join "`n")
    exit 0
}

# wsl -d <distro> [-e bash -lc <cmd>]
$di = [array]::IndexOf($args, '-d')
if ($di -ge 0 -and $di -lt ($args.Count - 1)) { $distro = $args[$di + 1] }

$ei = [array]::IndexOf($args, '-e')
if ($ei -lt 0) {
    # Interactive first launch (OOBE) — nothing to do in the fake.
    Write-Host '(fake) Ubuntu first-launch OOBE complete.'
    exit 0
}

$li = [array]::IndexOf($args, '-lc')
$cmd = ''
if ($li -ge 0 -and $li -lt ($args.Count - 1)) { $cmd = $args[$li + 1] }

if ($cmd -match 'id -un') {
    $user = $env:FAKE_WSL_USER
    if (-not $user) { $user = 'alex' }
    Write-Output $user
    exit 0
}

# The BizAgent Linux installer command.
if ($env:FAKE_WSL_LINUX_STDOUT) { Write-Host $env:FAKE_WSL_LINUX_STDOUT }
else { Write-Host '(fake) BizAgent Linux installer ran.' }
$code = 0
if ($env:FAKE_WSL_LINUX_EXIT) { $code = [int]$env:FAKE_WSL_LINUX_EXIT }
exit $code
