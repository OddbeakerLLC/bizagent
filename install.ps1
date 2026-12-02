# BizAgent Windows bootstrap — installs WSL + Ubuntu, then runs the Linux
# installer inside Ubuntu.
#
# One-liner (PowerShell):
#   irm https://raw.githubusercontent.com/OddbeakerLLC/bizagent/main/install.ps1 | iex
#
# Requires Windows 10 2004+ (build 19041) or Windows 11.
#
# What it handles (idempotent — safe to re-run the same one-liner any time):
#   1. Fresh Windows, WSL never enabled  -> elevates (UAC), runs
#      `wsl --install -d Ubuntu`. If a reboot is required it says so and asks
#      you to re-run the same one-liner after rebooting.
#   2. WSL present, Ubuntu missing       -> installs the Ubuntu distro (no
#      admin needed when WSL is already working), runs first-launch setup.
#   3. Ubuntu present                    -> runs the BizAgent Linux installer
#      inside Ubuntu immediately.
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
function Die($m)  { Write-Host "[x] $m" -ForegroundColor Red; exit 1 }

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
        Info "WSL is not installed yet — admin rights are required. Relaunching elevated (accept the UAC prompt)..."
        $tmp = Join-Path $env:TEMP "bizagent-install.ps1"
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $ScriptUrl -OutFile $tmp
        } catch {
            Die "Could not download the installer for elevation: $($_.Exception.Message)"
        }
        try {
            $p = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tmp)
        } catch {
            Die "Elevation was cancelled — WSL cannot be installed without admin rights. Re-run the one-liner from an Administrator PowerShell."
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
    Die "Windows build $build is too old — BizAgent on Windows needs Windows 10 2004+ or Windows 11 (WSL2)."
}

Write-Host ""
Write-Host "BizAgent installer for Windows (WSL + $Distro)" -ForegroundColor White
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
        Warn "Windows must be REBOOTED to finish enabling WSL."
        Write-Host ""
        Write-Host "  1. Save your work and restart Windows." -ForegroundColor White
        Write-Host "  2. After the reboot, re-run this exact command in PowerShell:" -ForegroundColor White
        Write-Host ""
        Write-Host "     irm $ScriptUrl | iex" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  It will pick up where it left off (Ubuntu install + BizAgent setup)." -ForegroundColor White
        exit 3010
    }
    if ($code -ne 0) {
        Die "wsl --install failed (exit $code). See the output above. Common fix: enable virtualization in your BIOS/firmware, then re-run."
    }
    Ok "WSL + $Distro installed."
    $distros = Get-WslDistros
}

# --- 2. WSL present — make sure the Ubuntu distro exists ----------------------
$hasDistro = @($distros) | Where-Object { $_ -eq $Distro -or $_ -like "$Distro*" }

if (-not $hasDistro) {
    # --- Path 2: WSL works, distro missing (no admin needed on a working WSL)
    Info "WSL is installed but $Distro is not — installing the distro..."
    $out = (& wsl.exe --install -d $Distro 2>&1 | Out-String)
    Write-Host $out
    $code = $LASTEXITCODE
    if ($code -eq 3010 -or $out -match '(?i)(reboot|restart)') {
        Warn "A reboot is required. Reboot, then re-run: irm $ScriptUrl | iex"
        exit 3010
    }
    if ($code -ne 0) {
        if (-not (Test-Admin)) {
            Warn "Distro install failed without elevation (exit $code) — retrying elevated..."
            Invoke-Elevated   # exits; the elevated copy continues from the top
        }
        Die "wsl --install -d $Distro failed (exit $code). See the output above."
    }
    $distros = Get-WslDistros
    $hasDistro = @($distros) | Where-Object { $_ -eq $Distro -or $_ -like "$Distro*" }
    if (-not $hasDistro) { Die "$Distro did not register after install. Re-run the one-liner." }
    Ok "$Distro installed."
}

# --- 3. First-launch / user check --------------------------------------------
# A distro that was registered but never interactively launched still runs as
# root (OOBE never ran). The BizAgent installer should run as the normal user.
$who = (Clean-WslOut (& wsl.exe -d $Distro -e bash -lc 'id -un' 2>$null)) -join ''
if ($LASTEXITCODE -ne 0 -or $who -eq 'root') {
    Info "First launch of $Distro — create your UNIX username and password in the window/console below."
    Info "When setup finishes and you exit the shell, the BizAgent install continues automatically."
    & wsl.exe -d $Distro
    $who = (Clean-WslOut (& wsl.exe -d $Distro -e bash -lc 'id -un' 2>$null)) -join ''
    if ($who -eq 'root') {
        Warn "Still running as root — continuing anyway (the Linux installer handles sudo-less/root installs)."
    }
}

# --- 4. Run the BizAgent Linux installer inside Ubuntu ------------------------
Set-WslEnvPassthrough
Info "Running the BizAgent installer inside $Distro (interactive — answer its prompts here)..."
Write-Host ""

$linuxCmd = 'command -v curl >/dev/null 2>&1 || { sudo apt-get update -y && sudo apt-get install -y curl; }; ' +
            "curl -fsSL '$LinuxInstallerUrl' | bash"
& wsl.exe -d $Distro -e bash -lc $linuxCmd
$code = $LASTEXITCODE

Write-Host ""
if ($code -eq 0) {
    Ok "Done. The BizAgent control plane is running inside $Distro — open the URL the installer printed (usually http://localhost:8787)."
    Ok "It also auto-starts whenever you open a WSL shell."
} else {
    Die "The Linux installer exited with code $code — see the output above. Re-run the one-liner to retry."
}
