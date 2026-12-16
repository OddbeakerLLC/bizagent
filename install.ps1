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
# Diagnostics: every major step is logged to the console and to
#   %TEMP%\bizagent-install.log
# so a run that ends badly can be diagnosed afterwards. Any unexpected
# (non-Die) error is caught, logged, explained in plain English, and the
# window pauses before closing — the installer never just vanishes.
#
# Test harness: tests/install-ps1-harness/ runs this script in a Docker
# container (pwsh + a fake wsl.exe) against the failure scenarios below.
# The BIZAGENT_PS1_TEST_FORCE_ADMIN env var is a harness-only seam that forces
# Test-Admin to return true; it is never set in real use.
#
# Env pass-through: any BIZAGENT_* variable set in the Windows environment
# (e.g. BIZAGENT_API_KEY, BIZAGENT_PROVIDER, BIZAGENT_MODEL,
# BIZAGENT_NONINTERACTIVE, BIZAGENT_SKIP_TTS, BIZAGENT_SKIP_STT) is forwarded
# into WSL via WSLENV so the Linux installer sees it.
#
# Phone/tablet access: after a successful install the installer also enables
# WSL "mirrored" networking (Windows-side .wslconfig) so a phone or tablet on
# the same Wi-Fi/LAN can reach the BizAgent console — see
# Set-WslMirroredNetworking below.

$ErrorActionPreference = 'Stop'

$ScriptUrl         = 'https://raw.githubusercontent.com/OddbeakerLLC/bizagent/main/install.ps1'
$LinuxInstallerUrl = 'https://raw.githubusercontent.com/OddbeakerLLC/bizagent/main/install.sh'
$Distro            = 'Ubuntu'

# --- logging -----------------------------------------------------------------
$logDir = $env:TEMP
if (-not $logDir) { $logDir = $env:TMPDIR }
if (-not $logDir) { $logDir = '/tmp' }
$LogPath = Join-Path $logDir 'bizagent-install.log'

function Log($m) {
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
    try { Add-Content -Path $LogPath -Value $line -ErrorAction SilentlyContinue } catch { }
}

function Info($m) { Log $m; Write-Host "==> $m" -ForegroundColor Cyan }
function Ok($m)   { Log $m; Write-Host "  [ok] $m" -ForegroundColor Green }
function Warn($m) { Log $m; Write-Host "  [!] $m" -ForegroundColor Yellow }

# When this script was relaunched in its own new window (the admin step), that
# window closes the moment the script ends — pause so a first-time user can
# read the result before it disappears.
$PauseOnExit = ($args -contains '-PauseOnExit')
function Die($m)  {
    Log "DIE: $m"
    Write-Host "[x] $m" -ForegroundColor Red
    if ($PauseOnExit) { Read-Host "Press Enter to close this window" | Out-Null }
    exit 1
}

# Run a native command and capture stdout+stderr as plain text.
#
# Why not plain `& wsl.exe ... 2>&1`: Windows PowerShell 5.1 (the powershell.exe
# this installer runs under) converts every stderr line of a native command
# into an error record, and with $ErrorActionPreference='Stop' the FIRST stderr
# line throws a terminating NativeCommandError. wsl.exe writes progress and
# error text to stderr routinely, so the old code died mid-install with an
# unhandled error — and because the elevated relaunch runs in its own window,
# that window simply closed. Relaxing EAP around the call (and stringifying
# error records ourselves) makes stderr capture safe on PowerShell 5.1; the
# $PSNativeCommandUseErrorActionPreference guard covers the equivalent (and
# stricter: it also fires on non-zero exit codes) behavior of pwsh 7.3+.
function Invoke-Native {
    param([string]$Executable, [string[]]$Arguments)
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $hadNativeFlag = $false
    $prevNativeFlag = $false
    if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
        $hadNativeFlag = $true
        $prevNativeFlag = $PSNativeCommandUseErrorActionPreference
        $PSNativeCommandUseErrorActionPreference = $false
    }
    try {
        $raw = & $Executable @Arguments 2>&1
        $code = $LASTEXITCODE
        $text = (@($raw) | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.ToString() } else { "$_" }
        }) -join "`r`n"
        return [pscustomobject]@{ Output = $text; ExitCode = $code }
    } finally {
        $ErrorActionPreference = $prevEap
        if ($hadNativeFlag) { $PSNativeCommandUseErrorActionPreference = $prevNativeFlag }
    }
}

# Run a native command interactively — output streams straight to the console
# (and stdin stays attached) so the user can answer prompts, with the same
# error-semantics guards as Invoke-Native. The exit code is returned through
# the -ExitCode [ref] so the command's live output never touches the function's
# pipeline output.
function Invoke-NativeInteractive {
    param([string[]]$Arguments, [ref]$ExitCode)
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $hadNativeFlag = $false
    $prevNativeFlag = $false
    if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
        $hadNativeFlag = $true
        $prevNativeFlag = $PSNativeCommandUseErrorActionPreference
        $PSNativeCommandUseErrorActionPreference = $false
    }
    try {
        & wsl.exe @Arguments
        $ExitCode.Value = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
        if ($hadNativeFlag) { $PSNativeCommandUseErrorActionPreference = $prevNativeFlag }
    }
}

# wsl.exe prints UTF-16LE; strip NULs and whitespace from captured lines.
function Clean-WslOut($text) {
    @("$text" -split "`r?`n") | ForEach-Object { ($_ -replace "\x00", "").Trim() } | Where-Object { $_ }
}

function Get-WslDistros {
    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) { return $null }
    $r = Invoke-Native 'wsl.exe' @('-l', '-q')
    Log "wsl -l -q exit code: $($r.ExitCode)"
    if ($r.ExitCode -ne 0) { return $null }
    $distros = Clean-WslOut $r.Output
    # `return @()` would unwrap to $null at the call site (PowerShell pipeline
    # semantics), conflating "WSL present, no distros" with "WSL missing" —
    # the comma preserves the empty array.
    if (-not $distros) { return ,@() }
    return $distros
}

function Test-Admin {
    # Harness-only seams (tests/install-ps1-harness): force the admin answer so
    # both the elevated and non-elevated paths can be exercised in a container.
    # Never set in real use.
    if ($env:BIZAGENT_PS1_TEST_FORCE_ADMIN -eq '1') { return $true }
    if ($env:BIZAGENT_PS1_TEST_FORCE_ADMIN -eq '0') { return $false }
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Re-run this same script from an elevated PowerShell (downloads a fresh copy
# to a temp file — with `irm | iex` there is no script file to point at).
function Invoke-Elevated {
    if (-not (Test-Admin)) {
        Log "Not elevated — relaunching self with admin permission (UAC)."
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
        Log "Elevated copy exited with code $($p.ExitCode)."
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

# Enable WSL mirrored networking so a phone or tablet on the same Wi-Fi/LAN
# can reach the BizAgent console (with the default NAT mode, WSL is only
# reachable from the PC itself). Writes networking=mirrored into the
# Windows-side %USERPROFILE%\.wslconfig, merging with whatever is already
# there — existing settings are never removed, and a file that explicitly
# pins a different networking= mode is left untouched (the user chose it).
# Mirrored mode needs Windows 11 22H2 (build 22621) or newer; on older
# Windows the step is skipped with a plain-English note. The change takes
# effect the next time WSL starts (wsl --shutdown, or a reboot) — the
# installer never shuts WSL down itself, because the install it just ran
# depends on WSL staying up.
function Set-WslMirroredNetworking {
    param([int]$WindowsBuild)
    if ($WindowsBuild -lt 22621) {
        Log "Mirrored networking skipped: Windows build $WindowsBuild is older than 22621 (Windows 11 22H2)."
        Warn "Skipping phone access setup: mirrored WSL networking needs Windows 11 22H2 or newer. BizAgent still works on this PC — open http://localhost:8787 in the browser."
        return 'skipped-old-windows'
    }
    if (-not $env:USERPROFILE) {
        Log "Mirrored networking skipped: USERPROFILE is not set, cannot locate .wslconfig."
        Warn "Could not find your Windows user profile folder, so phone access was not configured. You can enable it later: add networking=mirrored under [wsl2] in the .wslconfig file in your user folder, then run wsl --shutdown."
        return 'skipped-no-profile'
    }
    $path = Join-Path $env:USERPROFILE '.wslconfig'
    # Read line-by-line (ReadAllLines handles CRLF and LF and drops the line
    # endings), so the checks and the merge below work on files written by
    # Notepad (CRLF) and by hand (LF) alike.
    $lines = @()
    if (Test-Path $path) { $lines = [System.IO.File]::ReadAllLines($path) }
    $hasMirrored = $false
    $hasOtherNetworking = $false
    foreach ($line in $lines) {
        if ($line -match '^[ \t]*networking[ \t]*=[ \t]*mirrored[ \t]*$') { $hasMirrored = $true }
        elseif ($line -match '^[ \t]*networking[ \t]*=') { $hasOtherNetworking = $true }
    }
    if ($hasMirrored) {
        Ok "Phone access is already enabled (networking=mirrored in .wslconfig)."
        Log "Mirrored networking already present in $path."
        return 'already'
    }
    if ($hasOtherNetworking) {
        Log "Mirrored networking not set: $path already pins networking= to another mode."
        Warn "Your .wslconfig already chooses a different networking mode, so BizAgent left it alone. To let a phone on the same Wi-Fi reach BizAgent, edit $path and set networking=mirrored under [wsl2], then run wsl --shutdown."
        return 'skipped-user-setting'
    }
    # Merge: insert networking=mirrored directly under the existing [wsl2]
    # header; if there is none, append a [wsl2] section. Every other line is
    # kept exactly as it was.
    $out = New-Object System.Collections.Generic.List[string]
    $inserted = $false
    foreach ($line in $lines) {
        $out.Add($line)
        if (-not $inserted -and $line -match '^[ \t]*\[wsl2\][ \t]*$') {
            $out.Add('networking=mirrored')
            $inserted = $true
        }
    }
    if (-not $inserted) {
        $out.Add('[wsl2]')
        $out.Add('networking=mirrored')
    }
    $updated = ($out -join "`r`n") + "`r`n"
    try {
        # BOM-less UTF-8: a byte-order mark at the start of .wslconfig can make
        # WSL fail to parse the file.
        [System.IO.File]::WriteAllText($path, $updated, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Log "Mirrored networking write failed: $($_.Exception.Message)"
        Warn "BizAgent could not update $path, so phone access was not configured. You can enable it later: add networking=mirrored under [wsl2] in that file, then run wsl --shutdown."
        return 'skipped-write-failed'
    }
    Ok "Phone access enabled: set networking=mirrored in $path"
    Log "Wrote networking=mirrored to $path"
    return 'written'
}

try {
    # --- 0. Windows version gate ---------------------------------------------
    $build = [int](Get-CimInstance Win32_OperatingSystem).BuildNumber
    Log "Windows build: $build"
    if ($build -lt 19041) {
        Die "This version of Windows is too old for BizAgent's Windows installer — it needs Windows 10 (version 2004 or newer) or Windows 11. On older Windows, BizAgent can still be installed manually inside WSL — see the README's Manual install section."
    }

    Write-Host ""
    Write-Host "BizAgent installer for Windows" -ForegroundColor White
    Write-Host "This window will download and install everything automatically." -ForegroundColor White
    Write-Host "It can take 10-20 minutes — please don't close it." -ForegroundColor White
    Write-Host ""
    Log "Installer started (log file: $LogPath)."

    # --- 1. Classify the machine's WSL state ---------------------------------
    $distros = Get-WslDistros   # $null = WSL not usable/missing, @() = none installed
    Log "WSL state: $(if ($null -eq $distros) { 'WSL missing or not usable' } else { "installed distros: $($distros -join ', ')" })"

    if ($null -eq $distros) {
        # --- Path 1: fresh Windows — WSL itself must be installed (admin + maybe reboot)
        Invoke-Elevated
        Info "Installing WSL + $Distro (this can take a few minutes)..."
        $r = Invoke-Native 'wsl.exe' @('--install', '-d', $Distro)
        Write-Host $r.Output
        Log "wsl --install exit code: $($r.ExitCode)"
        $code = $r.ExitCode

        $needsReboot = ($code -eq 3010) -or ($r.Output -match '(?i)(reboot|restart)')
        if ($needsReboot) {
            Log "Reboot required to finish the WSL install — telling the user and exiting 3010."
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

    # --- 2. WSL present — make sure the Ubuntu distro exists ------------------
    if ($null -eq $distros) {
        Warn "WSL is installed but not responding yet. If this keeps happening, restart the PC and paste the install line again — trying to continue anyway."
        Log "WSL present but 'wsl -l -q' still fails after install; continuing to the distro install path."
    }
    $hasDistro = @($distros) | Where-Object { $_ -eq $Distro -or $_ -like "$Distro*" }

    if (-not $hasDistro) {
        # --- Path 2: WSL works, distro missing (no admin needed on a working WSL)
        Info "Windows needs one more piece — the Ubuntu app. Downloading and installing it now..."
        $r = Invoke-Native 'wsl.exe' @('--install', '-d', $Distro)
        Write-Host $r.Output
        Log "wsl --install (distro) exit code: $($r.ExitCode)"
        $code = $r.ExitCode
        if ($code -eq 3010 -or $r.Output -match '(?i)(reboot|restart)') {
            Log "Reboot required after distro install — telling the user and exiting 3010."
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

    # --- 3. First-launch / user check ----------------------------------------
    # A distro that was registered but never interactively launched still runs as
    # root (OOBE never ran). The BizAgent installer should run as the normal user.
    $whoR = Invoke-Native 'wsl.exe' @('-d', $Distro, '-e', 'bash', '-lc', 'id -un')
    $who = (Clean-WslOut $whoR.Output) -join ''
    Log "Distro user check: exit $($whoR.ExitCode), user '$who'."
    if ($whoR.ExitCode -ne 0 -or $who -eq 'root') {
        Write-Host ""
        Info "Ubuntu is starting for its first-time setup. This happens once."
        Write-Host "  When it asks, do the following inside this window:" -ForegroundColor White
        Write-Host "  1. Pick a username — one word, small letters, no spaces (e.g. alex)." -ForegroundColor White
        Write-Host "  2. Pick a password and type it — the screen stays blank while you" -ForegroundColor White
        Write-Host "     type; that is normal. Type it again to confirm." -ForegroundColor White
        Write-Host "  3. When you see a prompt ending in ~`$, type:  exit  and press Enter." -ForegroundColor White
        Write-Host ""
        # Interactive (OOBE prompts need the real console) — stream, don't capture.
        $firstLaunchCode = 0
        Invoke-NativeInteractive @('-d', $Distro) -ExitCode ([ref]$firstLaunchCode)
        Log "Interactive first launch exit code: $firstLaunchCode."
        $whoR = Invoke-Native 'wsl.exe' @('-d', $Distro, '-e', 'bash', '-lc', 'id -un')
        $who = (Clean-WslOut $whoR.Output) -join ''
        if ($who -eq 'root') {
            Warn "No user account was created — continuing anyway (the installer handles this)."
        }
    }

    # --- 4. Run the BizAgent Linux installer inside Ubuntu --------------------
    Set-WslEnvPassthrough
    Info "Now installing BizAgent inside Ubuntu — answer any questions it asks right here."
    Write-Host ""

    $linuxCmd = 'command -v curl >/dev/null 2>&1 || { sudo apt-get update -y && sudo apt-get install -y curl; }; ' +
                "curl -fsSL '$LinuxInstallerUrl' | bash"
    # Interactive (the Linux installer asks questions on the console) — stream,
    # don't capture.
    $code = 0
    Invoke-NativeInteractive @('-d', $Distro, '-e', 'bash', '-lc', $linuxCmd) -ExitCode ([ref]$code)
    Log "Linux installer exit code: $code"

    Write-Host ""
    if ($code -eq 0) {
        $mirrored = Set-WslMirroredNetworking -WindowsBuild $build
        Ok "All done! BizAgent is installed and running."
        Write-Host ""
        Write-Host "  Next step: open your web browser (Edge or Chrome) and go to the" -ForegroundColor White
        Write-Host "  address the installer printed above — usually http://localhost:8787" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  BizAgent also starts automatically whenever you open Ubuntu." -ForegroundColor White
        if ($mirrored -eq 'written' -or $mirrored -eq 'already') {
            Write-Host ""
            Write-Host "  To open BizAgent from a phone or tablet on the same Wi-Fi network:" -ForegroundColor White
            Write-Host "  1. In this PowerShell window, type:  wsl --shutdown  and press Enter." -ForegroundColor White
            Write-Host "  2. Reopen Ubuntu from the Start menu — BizAgent starts with it." -ForegroundColor White
            Write-Host "  3. On the phone, go to this PC's address, e.g. http://192.168.1.20:8787" -ForegroundColor White
            Write-Host "     (type  ipconfig  here and use the IPv4 address it prints)." -ForegroundColor White
            if ($mirrored -eq 'written') {
                Write-Host "  (BizAgent set this up in your Windows .wslconfig file; the change" -ForegroundColor White
                Write-Host "  takes effect at the restart in step 1 — until then everything" -ForegroundColor White
                Write-Host "  keeps working exactly as it is now.)" -ForegroundColor White
            }
        }
    } else {
        Die "Something went wrong during the install (error code $code). Paste the install line again to retry — it will pick up where it left off."
    }
} catch {
    # Safety net: an unexpected terminating error must never close the window
    # silently. Explain it, log it, and pause so the user can read it.
    Log "UNHANDLED ERROR: $($_.Exception.GetType().FullName): $($_.Exception.Message)"
    if ($_.ScriptStackTrace) { Log "at: $($_.ScriptStackTrace)" }
    Write-Host ""
    Write-Host "[x] The installer hit an unexpected error and had to stop." -ForegroundColor Red
    Write-Host "    What happened: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host ""
    Write-Host "    A technical log was saved to: $LogPath" -ForegroundColor White
    Write-Host "    Nothing is broken — paste the install line again to retry;" -ForegroundColor White
    Write-Host "    setup picks up where it left off." -ForegroundColor White
    if ($PauseOnExit) { Read-Host "Press Enter to close this window" | Out-Null }
    exit 1
}
if ($PauseOnExit) { Read-Host "Press Enter to close this window" | Out-Null }
