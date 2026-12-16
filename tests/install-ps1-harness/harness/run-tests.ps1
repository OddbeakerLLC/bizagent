# run-tests.ps1 — install.ps1 harness scenario runner.
#
# Runs the Windows installer (install.ps1) inside pwsh with:
#   - a fake wsl.exe on PATH (fake-wsl.ps1) that can simulate "WSL absent",
#     "install needs reboot (3010)", install failures, distro presence, and
#     the Linux-installer step succeeding/failing;
#   - mocks for the Windows-only cmdlets (Get-CimInstance, UAC elevation via
#     Start-Process, Invoke-WebRequest re-download, Read-Host pauses);
#   - Windows PowerShell 5.1 native-stderr semantics forced on, which is the
#     mechanism that made the pre-fix installer die silently.
#
# Usage (usually via run.sh / Docker):
#   pwsh -NoProfile -File run-tests.ps1 [-Script <install.ps1>] [-OldScript <old-install.ps1>]
#
# -OldScript runs the "no-WSL + stderr" scenario against a pre-fix script and
# REQUIRES it to fail (demonstrates the bug being fixed).

param(
    [string]$Script = '/mnt/script/install.ps1',
    [string]$OldScript = ''
)

$ErrorActionPreference = 'Stop'
$script:Passes = 0
$script:Failures = 0

function New-WorkDir {
    $d = Join-Path ([System.IO.Path]::GetTempPath()) ("bizagent-harness-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $d | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $d 'bin') | Out-Null
    $fake = Join-Path $d 'bin/wsl.exe'
    Copy-Item (Join-Path $PSScriptRoot 'fake-wsl.ps1') $fake -Force
    & chmod +x $fake
    return $d
}

function Base-Env {
    param([string]$WorkDir)
    return @{
        FAKE_WSL_STATE_DIR = $WorkDir
        FAKE_WSL_DISTROS   = 'Ubuntu'
        FAKE_WSL_USER      = 'alex'
        USERPROFILE        = $WorkDir   # .wslconfig lands here (mirrored-networking step)
    }
}

function Invoke-Child {
    param([string]$ScriptPath, [string]$WorkDir, [hashtable]$Scenario, [hashtable]$Base, [string[]]$ScriptArgs = @())
    $envVars = $Base + $Scenario
    $bin = Join-Path $WorkDir 'bin'
    foreach ($k in $envVars.Keys) { Set-Item -Path "env:$k" -Value $envVars[$k] }
    # Scenario knobs the caller did not set must not leak from a previous run.
    foreach ($k in @('BIZAGENT_PS1_TEST_FORCE_ADMIN', 'BIZAGENT_PS1_TEST_PAUSE',
                     'FAKE_WSL_INSTALL_STDOUT',
                     'FAKE_WSL_INSTALL_STDERR', 'FAKE_WSL_INSTALL_EXIT',
                     'FAKE_WSL_LINUX_EXIT', 'FAKE_WSL_USER', 'FAKE_WINDOWS_BUILD')) {
        if (-not $envVars.ContainsKey($k)) { Remove-Item "env:$k" -ErrorAction SilentlyContinue }
    }
    Set-Item -Path 'env:TEMP' -Value $WorkDir
    Set-Item -Path 'env:BIZAGENT_PS1_TEST_SCRIPT' -Value $ScriptPath
    Set-Item -Path 'env:PATH' -Value ("${bin}:" + $env:PATH)

    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'   # the child may legitimately write stderr
    try {
        $out = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'driver.ps1') -ScriptPath $ScriptPath @ScriptArgs 2>&1
    } finally {
        $ErrorActionPreference = $prev
    }
    $code = $LASTEXITCODE
    $text = (@($out) | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.ToString() } else { "$_" }
    }) -join "`n"
    return [pscustomobject]@{ ExitCode = $code; Output = $text; WorkDir = $WorkDir }
}

function Test-Run {
    param([string]$Name, [object]$Run, [hashtable]$Expect)
    $ok = $true
    $notes = @()
    if ($Expect.ContainsKey('ExitCode') -and $Run.ExitCode -ne $Expect.ExitCode) {
        $ok = $false; $notes += "exit code $($Run.ExitCode) != expected $($Expect.ExitCode)"
    }
    foreach ($rx in @($Expect['Match'])) {
        if ($rx -and $Run.Output -notmatch $rx) { $ok = $false; $notes += "output missing /$rx/" }
    }
    foreach ($rx in @($Expect['NotMatch'])) {
        if ($rx -and $Run.Output -match $rx) { $ok = $false; $notes += "output must not contain /$rx/ but does" }
    }
    $logPath = Join-Path $Run.WorkDir 'bizagent-install.log'
    if ($Expect.ContainsKey('LogExists') -and $Expect.LogExists -and -not (Test-Path $logPath)) {
        $ok = $false; $notes += "step log file missing: $logPath"
    }
    foreach ($rx in @($Expect['LogMatch'])) {
        if ($rx) {
            $logText = ''
            if (Test-Path $logPath) { $logText = (Get-Content $logPath -Raw) }
            if ($logText -notmatch $rx) { $ok = $false; $notes += "log missing /$rx/" }
        }
    }
    foreach ($fileSpec in @($Expect['Files'])) {
        if (-not $fileSpec) { continue }
        $fp = Join-Path $Run.WorkDir $fileSpec.Path
        if ($fileSpec.MustExist -and -not (Test-Path $fp)) {
            $ok = $false; $notes += "expected file missing: $($fileSpec.Path)"; continue
        }
        if ($fileSpec.MustNotExist -and (Test-Path $fp)) {
            $ok = $false; $notes += "unexpected file exists: $($fileSpec.Path)"; continue
        }
        if ((Test-Path $fp) -and ($fileSpec.Match -or $fileSpec.NotMatch)) {
            $ftext = Get-Content $fp -Raw
            foreach ($rx in @($fileSpec.Match)) {
                if ($rx -and $ftext -notmatch $rx) { $ok = $false; $notes += "$($fileSpec.Path) missing /$rx/" }
            }
            foreach ($rx in @($fileSpec.NotMatch)) {
                if ($rx -and $ftext -match $rx) { $ok = $false; $notes += "$($fileSpec.Path) must not contain /$rx/ but does" }
            }
        }
    }
    $invLog = Join-Path $Run.WorkDir 'wsl-invocations.log'
    foreach ($rx in @($Expect['InvocationsMatch'])) {
        if ($rx) {
            $invText = ''
            if (Test-Path $invLog) { $invText = (Get-Content $invLog -Raw) }
            if ($invText -notmatch $rx) { $ok = $false; $notes += "wsl invocations missing /$rx/" }
        }
    }
    if ($ok) {
        $script:Passes++
        Write-Host "  PASS  $Name" -ForegroundColor Green
    } else {
        $script:Failures++
        Write-Host "  FAIL  $Name" -ForegroundColor Red
        foreach ($n in $notes) { Write-Host "        - $n" -ForegroundColor Yellow }
        Write-Host "        (kept work dir for debugging: $($Run.WorkDir))" -ForegroundColor Yellow
        Write-Host "        --- output tail ---" -ForegroundColor Yellow
        ($Run.Output -split "`n" | Select-Object -Last 25) | ForEach-Object { Write-Host "        $_" -ForegroundColor DarkYellow }
    }
}

Write-Host "install.ps1 harness — script under test: $Script"
if (-not (Test-Path $Script)) { Write-Host "  script not found: $Script"; exit 1 }

# Linux truncates process exit codes to 8 bits; real Windows keeps 3010 intact.
$rebootExit = if ($IsWindows) { 3010 } else { 3010 -band 0xFF }

# --- Scenario 1: THE BUG — WSL absent, elevated, wsl --install writes stderr --
# The pre-fix script died silently here (Windows PowerShell 5.1 turns the first
# redirected stderr line into a terminating NativeCommandError under
# $ErrorActionPreference='Stop'). The fixed script must ride through the stderr
# output and complete.
$d = New-WorkDir
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE          = 'absent'
    BIZAGENT_PS1_TEST_FORCE_ADMIN = '1'
    FAKE_WSL_INSTALL_STDOUT = 'Installing: Virtual Machine Platform.'
    FAKE_WSL_INSTALL_STDERR = 'Progress: fetching the WSL kernel from the internet.'
    FAKE_WSL_INSTALL_EXIT   = '0'
} -Base (Base-Env $d)
Test-Run 'no-wsl + admin + wsl --install writes stderr -> completes' $r @{
    ExitCode         = 0
    Match            = @('All done!', 'Installing WSL \+ Ubuntu')
    NotMatch         = @('(?i)nativecommanderror')
    LogExists        = $true
    LogMatch         = @('wsl --install exit code: 0', 'Linux installer exit code: 0')
    InvocationsMatch = @('curl -fsSL .*install\.sh')
}

# --- Scenario 2: WSL absent, install says a reboot is needed (exit 3010) ------
$d = New-WorkDir
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE          = 'absent'
    BIZAGENT_PS1_TEST_FORCE_ADMIN = '1'
    FAKE_WSL_INSTALL_STDOUT = 'The requested operation is successful. Changes will not be effective until the system is rebooted.'
    FAKE_WSL_INSTALL_EXIT   = '3010'
} -Base (Base-Env $d)
Test-Run 'no-wsl + admin + reboot required -> explicit reboot instructions, exit 3010' $r @{
    ExitCode  = $rebootExit
    Match     = @('restart your PC', 'irm .* \| iex', 'pick up right where it left off')
    LogExists = $true
    LogMatch  = @('Reboot required')
}

# --- Scenario 3: WSL absent, wsl --install fails ------------------------------
$d = New-WorkDir
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE          = 'absent'
    BIZAGENT_PS1_TEST_FORCE_ADMIN = '1'
    FAKE_WSL_INSTALL_STDERR = 'WSL_E_VIRTUALIZATION_DISABLED'
    FAKE_WSL_INSTALL_EXIT   = '1'
} -Base (Base-Env $d)
Test-Run 'no-wsl + admin + install fails -> clear error, exit 1' $r @{
    ExitCode  = 1
    Match     = @('error code 1', '(?i)virtualization')
    LogExists = $true
    LogMatch  = @('wsl --install exit code: 1', 'DIE:')
}

# --- Scenario 8: same failure with -PauseOnExit -> window pauses before closing
$d = New-WorkDir
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE          = 'absent'
    BIZAGENT_PS1_TEST_FORCE_ADMIN = '1'
    BIZAGENT_PS1_TEST_PAUSE = '1'
    FAKE_WSL_INSTALL_STDERR = 'WSL_E_VIRTUALIZATION_DISABLED'
    FAKE_WSL_INSTALL_EXIT   = '1'
} -Base (Base-Env $d)
Test-Run 'no-wsl + install fails + PauseOnExit -> pauses before the window closes' $r @{
    ExitCode = 1
    Match    = @('error code 1', 'harness mock Read-Host')
}

# --- Scenario 4: WSL present, Ubuntu present, normal user -> full run ----------
$d = New-WorkDir
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE = 'present'
} -Base (Base-Env $d)
Test-Run 'wsl + ubuntu present -> runs Linux installer, success' $r @{
    ExitCode         = 0
    Match            = @('All done!', 'http://localhost:8787')
    LogExists        = $true
    InvocationsMatch = @('INVOKED: -d Ubuntu -e bash -lc id -un', 'curl -fsSL .*install\.sh')
}

# --- Scenario 5: WSL present, Ubuntu missing -> distro install path ------------
$d = New-WorkDir
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE          = 'present-nodistro'
    FAKE_WSL_INSTALL_STDOUT = 'Downloading: Ubuntu'
    FAKE_WSL_INSTALL_EXIT   = '0'
} -Base (Base-Env $d)
Test-Run 'wsl present + ubuntu missing -> installs distro, completes' $r @{
    ExitCode         = 0
    Match            = @('All done!', 'Ubuntu app')
    LogExists        = $true
    LogMatch         = @('wsl --install .distro. exit code: 0')
    InvocationsMatch = @('INVOKED: --install -d Ubuntu')
}

# --- Scenario 6: WSL absent, NOT admin -> UAC elevation relaunch path ----------
$d = New-WorkDir
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE          = 'absent'
    BIZAGENT_PS1_TEST_FORCE_ADMIN = '0'
    FAKE_WSL_INSTALL_STDERR = 'Progress: fetching the WSL kernel from the internet.'
    FAKE_WSL_INSTALL_EXIT   = '0'
} -Base (Base-Env $d)
Test-Run 'no-wsl + non-admin -> elevates (mocked UAC), elevated copy completes' $r @{
    ExitCode = 0
    Match    = @('administrator permission', 'harness mock Start-Process', 'All done!')
}

# --- Scenario 7: Linux installer step fails -> clear retry message -------------
$d = New-WorkDir
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE      = 'present'
    FAKE_WSL_LINUX_EXIT = '2'
} -Base (Base-Env $d)
Test-Run 'linux installer fails -> clear error + retry message, exit 1' $r @{
    ExitCode  = 1
    Match     = @('error code 2', 'paste the install line again')
    LogExists = $true
    LogMatch  = @('Linux installer exit code: 2')
}

# --- Scenario 9: Windows 11 22H2+ -> .wslconfig created with mirrored ----------
$d = New-WorkDir
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE     = 'present'
    FAKE_WINDOWS_BUILD = '22631'
} -Base (Base-Env $d)
Test-Run 'win11 22H2+ -> writes .wslconfig networking=mirrored + wsl --shutdown instructions' $r @{
    ExitCode = 0
    Match    = @('Phone access enabled', 'wsl --shutdown', 'All done!')
    Files    = @(@{ Path = '.wslconfig'; MustExist = $true;
                    Match = @('(?m)^\[wsl2\]', '(?m)^networking=mirrored') })
}

# --- Scenario 10: existing .wslconfig -> merged, nothing clobbered -------------
$d = New-WorkDir
Set-Content -Path (Join-Path $d '.wslconfig') -Value "[wsl2]`r`nmemory=8GB`r`nprocessors=4`r`n`r`n[experimental]`r`nautoMemoryReclaim=gradual`r`n"
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE     = 'present'
    FAKE_WINDOWS_BUILD = '22631'
} -Base (Base-Env $d)
Test-Run 'existing .wslconfig -> networking=mirrored merged in, existing settings kept' $r @{
    ExitCode = 0
    Match    = @('Phone access enabled')
    Files    = @(@{ Path = '.wslconfig'; MustExist = $true;
                    Match = @('(?m)^memory=8GB', '(?m)^processors=4', '(?m)^autoMemoryReclaim=gradual',
                              '(?m)^\[experimental\]', '(?m)^networking=mirrored');
                    # exactly one [wsl2] section: the setting must be INSERTED
                    # under the existing header, not appended as a duplicate.
                    NotMatch = @('(?s)\[wsl2\][\s\S]*\[wsl2\]') })
}

# --- Scenario 11: already configured -> idempotent, no duplicate ---------------
$d = New-WorkDir
Set-Content -Path (Join-Path $d '.wslconfig') -Value "[wsl2]`r`nnetworking=mirrored`r`nmemory=4GB`r`n"
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE     = 'present'
    FAKE_WINDOWS_BUILD = '22631'
} -Base (Base-Env $d)
Test-Run 'already configured -> idempotent ok, file untouched' $r @{
    ExitCode = 0
    Match    = @('already enabled')
    Files    = @(@{ Path = '.wslconfig'; MustExist = $true;
                    Match = @('(?m)^networking=mirrored', '(?m)^memory=4GB') })
}

# --- Scenario 12: user pinned a different networking mode -> not clobbered -----
$d = New-WorkDir
Set-Content -Path (Join-Path $d '.wslconfig') -Value "[wsl2]`r`nnetworking=nat`r`n"
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE     = 'present'
    FAKE_WINDOWS_BUILD = '22631'
} -Base (Base-Env $d)
Test-Run 'user pinned networking=nat -> left alone with a plain-English note' $r @{
    ExitCode = 0
    Match    = @('left it alone')
    Files    = @(@{ Path = '.wslconfig'; MustExist = $true;
                    Match = @('(?m)^networking=nat'); NotMatch = @('mirrored') })
}

# --- Scenario 13: Windows 10 (build < 22621) -> graceful skip, no file ---------
$d = New-WorkDir
$r = Invoke-Child $Script $d -Scenario @{
    FAKE_WSL_STATE = 'present'
} -Base (Base-Env $d)
Test-Run 'windows 10 -> mirrored networking skipped with a note, no .wslconfig written' $r @{
    ExitCode = 0
    Match    = @('Windows 11 22H2', 'All done!')
    Files    = @(@{ Path = '.wslconfig'; MustNotExist = $true })
}

# --- Demonstration: the pre-fix script must fail scenario 1's conditions -------
# Only meaningful under the strict51 image (pwsh 6.x = Windows PowerShell 5.1
# stderr semantics). pwsh 7.2+ removed that behavior, so the old script
# legitimately survives there.
if ($OldScript) {
    Write-Host "Demonstrating the pre-fix failure with: $OldScript"
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        Write-Host "  SKIP  pwsh 7+ no longer throws on redirected native stderr, so the" -ForegroundColor Yellow
        Write-Host "        pre-fix bug cannot reproduce here — re-run with: run.sh --strict51 ... --old ..."
    } else {
        if (-not (Test-Path $OldScript)) { Write-Host "  old script not found: $OldScript"; exit 1 }
        $d = New-WorkDir
        # Dot-sourcing requires a .ps1 name — copy the old script into the work dir.
        $oldLocal = Join-Path $d 'install-old.ps1'
        Copy-Item $OldScript $oldLocal -Force
        $r = Invoke-Child $oldLocal $d -Scenario @{
            FAKE_WSL_STATE          = 'absent'
            BIZAGENT_PS1_TEST_FORCE_ADMIN = '1'
            FAKE_WSL_INSTALL_STDOUT = 'Installing: Virtual Machine Platform.'
            FAKE_WSL_INSTALL_STDERR = 'Progress: fetching the WSL kernel from the internet.'
            FAKE_WSL_INSTALL_EXIT   = '0'
        } -Base (Base-Env $d)
        # Expected: the old script dies on a stderr line (terminating error) and
        # never reaches the success message.
        $died = ($r.ExitCode -ne 0) -and ($r.Output -notmatch 'All done!')
        if ($died) {
            $script:Passes++
            Write-Host "  PASS  pre-fix script dies on wsl.exe stderr output (bug reproduced)" -ForegroundColor Green
            # The 5.1/6.x mechanism surfaces the stderr line itself as the
            # terminating error message (RemoteException/NativeCommandError).
            if ($r.Output -match '(?i)nativecommanderror|remoteexception|not installed') {
                Write-Host "        (confirmed: terminating error raised on wsl.exe stderr — the 5.1 mechanism)" -ForegroundColor DarkGray
            } else {
                Write-Host "        (died, but not via the stderr mechanism — inspect output)" -ForegroundColor Yellow
                ($r.Output -split "`n" | Select-Object -Last 10) | ForEach-Object { Write-Host "        $_" -ForegroundColor DarkYellow }
            }
        } else {
            $script:Failures++
            Write-Host "  FAIL  pre-fix script did not reproduce the silent death (exit $($r.ExitCode))" -ForegroundColor Red
        }
    }
}

Write-Host ""
Write-Host "-------------------------------"
Write-Host "harness: passed $script:Passes   failed $script:Failures"
if ($script:Failures -gt 0) { exit 1 }
exit 0
