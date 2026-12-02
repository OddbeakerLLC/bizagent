# BizAgent Windows bootstrap — installs WSL + Ubuntu, then runs the Linux
# installer inside Ubuntu.
#
# One-liner (PowerShell):
#   irm https://raw.githubusercontent.com/OddbeakerLLC/bizagent/main/install.ps1 | iex
#
# Requires Windows 10 2004+ (build 19041) or Windows 11.
#
# What it handles (idempotent — safe to re-run the same one-liner any time):
#   1. Fresh Windows, WSL never enabled  -> asks for admin permission (UAC) and
#      re-runs itself elevated in a new window. If a reboot is required it
#      prints plain-English instructions and asks the user to re-run the same
#      one-liner after rebooting (it then resumes cleanly).
#   2. WSL present, Ubuntu missing       -> installs the Ubuntu distro (no
#      admin needed when WSL is already working), runs first-launch setup.
#   3. Ubuntu present                    -> runs the BizAgent Linux installer
#      inside Ubuntu immediately.
# All messaging is written for a first-time Windows user (no terminal jargon),
# and the elevated window pauses before closing so its output can be read.
#
# Env pass-through: any BIZAGENT_* variable set in the Windows environment
# (e.g. BIZAGENT_API_KEY, BIZAGENT_PROVIDER, BIZAGENT_MODEL,
# BIZAGENT_NONINTERACTIVE, BIZAGENT_SKIP_TTS, BIZAGENT_SKIP_STT) is forwarded
# into WSL via WSLENV so the Linux installer sees it.

$ErrorActionPreference = 'Stop'

$ScriptUrl         = 'https://raw.githubusercontent.com/OddbeakerLLC/bizagent/main/install.ps1'
$LinuxInstallerUrl = 'https://raw.githubusercontent.com/OddbeakerLLC/bizagent/main/install.sh'
$Distro            = 'Ubuntu'

function Info($m) { Write-Host "==> $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "  [ok] $m" -ForegroundColor Green }
function Warn($m) { Write-Host "  [!] $m" -ForegroundColor Yellow }

# When this script was relaunched in its own new window (the admin step), that
# window closes the moment the script ends — pause so a first-time user can
# read the result before it disappears.
$PauseOnExit = ($args -contains '-PauseOnExit')
function Die($m)  {
    Write-Host "[x] $m" -ForegroundColor Red
    if ($PauseOnExit) { Read-Host "Press Enter to close this window" | Out-Null }
    exit 1
}

# wsl.exe prints UTF-16LE; strip NULs and whitespace from captured lines.
function Clean-WslOut($lines) {
    @($lines) | ForEach-Object { ($_ -replace "\x00", "").Trim() } | Where-Object { $_ }
}

function Get-WslDistros {
    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) { return $null }
    $out = & wsl.exe -l -q 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    $distros = Clean-WslOut $out
    if (-not $distros) { return @() }
    return $distros
}

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Re-run this same script from an elevated PowerShell (downloads a fresh copy
# to a temp file — with `irm | iex` there is no script file to point at).
function Invoke-Elevated {
    if (-not (Test-Admin)) {
        Info "Setting up WSL needs administrator permission."
        Write-Host ""
        Write-Host "  Windows will now show a permission prompt asking:" -ForegroundColor White
        Write-Host "  'Do you want to allow this app to make changes to your device?'" -ForegroundColor White
        Write-Host "  Click Yes. A new blue window will open and do the rest." -ForegroundColor White
        Write-Host ""
        $tmp = Join-Path $env:TEMP "bizagent-install.ps1"
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $ScriptUrl -OutFile $tmp
        } catch {
            Die "Could not download the installer: $($_.Exception.Message). Check your internet connection and paste the install line again."
        }
        try {
            $p = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tmp, '-PauseOnExit')
        } catch {
            Die "You clicked No on the permission prompt, so setup cannot continue. Paste the install line again and click Yes when Windows asks."
        }
        Remove-Item $tmp -ErrorAction SilentlyContinue
        exit $p.ExitCode
    }
}

# Forward BIZAGENT_* Windows env vars into WSL for the Linux installer.
function Set-WslEnvPassthrough {
    $known = @(
        'BIZAGENT_API_KEY', 'BIZAGENT_PROVIDER', 'BIZAGENT_MODEL', 'BIZAGENT_DIR',
        'BIZAGENT_SOURCE', 'BIZAGENT_NONINTERACTIVE', 'BIZAGENT_AUTO_UPDATE',
        'BIZAGENT_SKIP_TTS', 'BIZAGENT_SKIP_STT', 'BIZAGENT_TEMPLATE', 'BIZAGENT_ANSWERS',
        'BIZAGENT_TTS_VOICE'
    )
    $pass = @($known | Where-Object { [Environment]::GetEnvironmentVariable($_) })
    if ($pass.Count -eq 0) { return }
    $flags = ($pass | ForEach-Object { "$_/u" }) -join ':'
    if ($env:WSLENV) { $env:WSLENV = "$($env:WSLENV):$flags" } else { $env:WSLENV = $flags }
    Ok "Forwarding into WSL: $($pass -join ', ')"
}

# --- 0. Windows version gate -------------------------------------------------
$build = [int](Get-CimInstance Win32_OperatingSystem).BuildNumber
if ($build -lt 19041) {
    Die "This version of Windows is too old for BizAgent's Windows installer — it needs Windows 10 (version 2004 or newer) or Windows 11. On older Windows, BizAgent can still be installed manually inside WSL — see the README's Manual install section."
}

Write-Host ""
Write-Host "BizAgent installer for Windows" -ForegroundColor White
Write-Host "This window will download and install everything automatically." -ForegroundColor White
Write-Host "It can take 10-20 minutes — please don't close it." -ForegroundColor White
Write-Host ""

# --- 1. Classify the machine's WSL state -------------------------------------
$distros = Get-WslDistros   # $null = WSL not usable/missing, @() = none installed

if ($null -eq $distros) {
    # --- Path 1: fresh Windows — WSL itself must be installed (admin + maybe reboot)
    Invoke-Elevated
    Info "Installing WSL + $Distro (this can take a few minutes)..."
    $out = (& wsl.exe --install -d $Distro 2>&1 | Out-String)
    Write-Host $out
    $code = $LASTEXITCODE

    $needsReboot = ($code -eq 3010) -or ($out -match '(?i)(reboot|restart)')
    if ($needsReboot) {
        Write-Host ""
        Warn "Windows needs to restart one time to finish setting up WSL. This is normal and happens only once."
        Write-Host ""
        Write-Host "  What to do now:" -ForegroundColor White
        Write-Host "  1. Save any open work and restart your PC." -ForegroundColor White
        Write-Host "  2. After the PC starts again, open PowerShell:" -ForegroundColor White
        Write-Host "     click the Start button, type PowerShell, click 'Windows PowerShell'." -ForegroundColor White
        Write-Host "  3. Paste this exact line and press Enter:" -ForegroundColor White
        Write-Host ""
        Write-Host "     irm $ScriptUrl | iex" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  Setup will pick up right where it left off — you don't lose anything." -ForegroundColor White
        if ($PauseOnExit) { Read-Host "Press Enter to close this window" | Out-Null }
        exit 3010
    }
    if ($code -ne 0) {
        Die "Installing WSL didn't work (error code $code). The most common cause is 'virtualization' being switched off in your PC's BIOS/firmware settings. Paste the install line again after fixing that, or search the web for 'wsl install virtualization' for help."
    }
    Ok "WSL + $Distro installed."
    $distros = Get-WslDistros
}

# --- 2. WSL present — make sure the Ubuntu distro exists ----------------------
$hasDistro = @($distros) | Where-Object { $_ -eq $Distro -or $_ -like "$Distro*" }

if (-not $hasDistro) {
    # --- Path 2: WSL works, distro missing (no admin needed on a working WSL)
    Info "Windows needs one more piece — the Ubuntu app. Downloading and installing it now..."
    $out = (& wsl.exe --install -d $Distro 2>&1 | Out-String)
    Write-Host $out
    $code = $LASTEXITCODE
    if ($code -eq 3010 -or $out -match '(?i)(reboot|restart)') {
        Warn "Windows needs to restart one time to finish setup. Save your work, restart the PC, then paste the install line again — setup continues automatically."
        if ($PauseOnExit) { Read-Host "Press Enter to close this window" | Out-Null }
        exit 3010
    }
    if ($code -ne 0) {
        if (-not (Test-Admin)) {
            Warn "That step needs administrator permission — trying again with permission..."
            Invoke-Elevated   # exits; the elevated copy continues from the top
        }
        Die "Installing Ubuntu didn't work (error code $code). Paste the install line again to retry."
    }
    $distros = Get-WslDistros
    $hasDistro = @($distros) | Where-Object { $_ -eq $Distro -or $_ -like "$Distro*" }
    if (-not $hasDistro) { Die "Ubuntu didn't finish installing. Paste the install line again to retry." }
    Ok "$Distro installed."
}

# --- 3. First-launch / user check --------------------------------------------
# A distro that was registered but never interactively launched still runs as
# root (OOBE never ran). The BizAgent installer should run as the normal user.
$who = (Clean-WslOut (& wsl.exe -d $Distro -e bash -lc 'id -un' 2>$null)) -join ''
if ($LASTEXITCODE -ne 0 -or $who -eq 'root') {
    Write-Host ""
    Info "Ubuntu is starting for its first-time setup. This happens once."
    Write-Host "  When it asks, do the following inside this window:" -ForegroundColor White
    Write-Host "  1. Pick a username — one word, small letters, no spaces (e.g. alex)." -ForegroundColor White
    Write-Host "  2. Pick a password and type it — the screen stays blank while you" -ForegroundColor White
    Write-Host "     type; that is normal. Type it again to confirm." -ForegroundColor White
    Write-Host "  3. When you see a prompt ending in ~`$, type:  exit  and press Enter." -ForegroundColor White
    Write-Host ""
    & wsl.exe -d $Distro
    $who = (Clean-WslOut (& wsl.exe -d $Distro -e bash -lc 'id -un' 2>$null)) -join ''
    if ($who -eq 'root') {
        Warn "No user account was created — continuing anyway (the installer handles this)."
    }
}

# --- 4. Run the BizAgent Linux installer inside Ubuntu ------------------------
Set-WslEnvPassthrough
Info "Now installing BizAgent inside Ubuntu — answer any questions it asks right here."
Write-Host ""

$linuxCmd = 'command -v curl >/dev/null 2>&1 || { sudo apt-get update -y && sudo apt-get install -y curl; }; ' +
            "curl -fsSL '$LinuxInstallerUrl' | bash"
& wsl.exe -d $Distro -e bash -lc $linuxCmd
$code = $LASTEXITCODE

Write-Host ""
if ($code -eq 0) {
    Ok "All done! BizAgent is installed and running."
    Write-Host ""
    Write-Host "  Next step: open your web browser (Edge or Chrome) and go to the" -ForegroundColor White
    Write-Host "  address the installer printed above — usually http://localhost:8787" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  BizAgent also starts automatically whenever you open Ubuntu." -ForegroundColor White
} else {
    Die "Something went wrong during the install (error code $code). Paste the install line again to retry — it will pick up where it left off."
}
if ($PauseOnExit) { Read-Host "Press Enter to close this window" | Out-Null }
