# driver.ps1 — harness child process: mocks the Windows-only pieces of
# install.ps1's environment, then runs the script under test in this session
# (dot-sourced, so the script's `exit` codes become this process's exit code
# and run-tests.ps1 can assert on them).
#
# Emulates Windows PowerShell 5.1 native-stderr semantics: real powershell.exe
# 5.1 turns every stderr line of a native command into an error record subject
# to $ErrorActionPreference — pwsh 7.3+ is lenient by default, so the harness
# turns the strict behavior on explicitly. This is exactly the mechanism that
# made the pre-fix installer die silently on `wsl --install` stderr output.
param(
    [Parameter(Mandatory = $true)][string]$ScriptPath,
    [switch]$ForceAdmin
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

if ($ForceAdmin) { $env:BIZAGENT_PS1_TEST_FORCE_ADMIN = '1' }

$script:PauseCalls = 0
$script:ElevationCalls = 0

# Windows build gate: FAKE_WINDOWS_BUILD overrides the reported build (default
# 19045 = Windows 10 22H2, so the mirrored-networking step takes its skip path;
# scenarios that need Windows 11 set e.g. 22631).
function Get-CimInstance {
    param($ClassName)
    $build = 19045
    if ($env:FAKE_WINDOWS_BUILD) { $build = [int]$env:FAKE_WINDOWS_BUILD }
    [pscustomobject]@{ BuildNumber = $build }
}

# Pause-on-exit prompts: record that they fired, don't block.
function Read-Host {
    param([object]$Prompt)
    $script:PauseCalls++
    Write-Host "[harness mock Read-Host] $Prompt"
    return ''
}

# Elevation re-download: hand back the script under test instead of fetching
# from GitHub.
function Invoke-WebRequest {
    param([switch]$UseBasicParsing, [string]$Uri, [string]$OutFile)
    Write-Host "[harness mock Invoke-WebRequest] $Uri -> $OutFile"
    Copy-Item $env:BIZAGENT_PS1_TEST_SCRIPT $OutFile -Force
    return [pscustomobject]@{ StatusCode = 200 }
}

# UAC elevation: simulate the elevated child by re-running the driver with
# admin forced on, in a separate pwsh process (as the real relaunch does).
function Start-Process {
    param(
        [Parameter(Position = 0)][string]$FilePath,
        [string]$Verb, [switch]$Wait, [switch]$PassThru, [string[]]$ArgumentList
    )
    $script:ElevationCalls++
    $tmp = $ArgumentList[4]   # ... -File <tmp> -PauseOnExit
    Write-Host "[harness mock Start-Process] simulating elevated relaunch of $tmp"
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'   # the child may legitimately write stderr
    try {
        $out = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'driver.ps1') -ScriptPath $tmp -ForceAdmin 2>&1
    } finally {
        $ErrorActionPreference = $prev
    }
    foreach ($line in @($out)) {
        if ($line -is [System.Management.Automation.ErrorRecord]) { Write-Host $line.ToString() }
        else { Write-Host "$line" }
    }
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE }
}

# Any extra args for the script under test come via the harness env (CLI args
# that look like parameters would fail driver binding): when
# BIZAGENT_PS1_TEST_PAUSE=1, run it with -PauseOnExit.
$scriptArgs = @()
if ($env:BIZAGENT_PS1_TEST_PAUSE -eq '1') { $scriptArgs = @('-PauseOnExit') }
. $ScriptPath @scriptArgs

# PowerShell quirk: when the dot-sourced script calls `exit` from inside its
# try block, the exit only ends the script — control returns here with the
# exit code left in $LASTEXITCODE. Propagate it as this process's exit code
# (with -File, the real-world invocation, `exit` works normally).
if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
    Write-Host "[harness] result: script-exited code=$LASTEXITCODE  pause-calls=$script:PauseCalls  elevation-calls=$script:ElevationCalls"
    exit $LASTEXITCODE
}
# Reached only when the script completed without `exit` (the success path).
Write-Host "[harness] result: completed  pause-calls=$script:PauseCalls  elevation-calls=$script:ElevationCalls"
exit 0
