#Requires -Version 5.1
<#
.SYNOPSIS
    Regression suite for capture-boot-evidence.ps1 (EmberbirdOS M2).

.DESCRIPTION
    Exercises the X3-X5 evidence capture end to end with NO QEMU, NO guest and NO
    real adb: a stub adb (stub-adb.ps1 behind a .cmd/bourne shim) answers version /
    connect / devices / getprop / reboot / screencap from a controlled state, and a
    stub launcher reports the revision, prints a resolved argv and stays "up" until
    the capture asks the guest to power off.

    It asserts what the evidence must guarantee:
      * -Check is a preflight: exit 0, no artifacts written; a missing image exits 2;
      * a full run writes all seven artifacts and a manifest whose result is pass,
        with the PNG byte-identical to the guest's screencap (width/height parsed
        from IHDR), the measured release/sdk recorded, adbState 'device' and a
        graceful poweroff;
      * existing evidence is never overwritten without -Force (exit 2, bytes intact);
      * a launcher revision other than -ExpectRevision stops before the boot, with
        only the -Check transcript written; -ExpectRevision can be set deliberately
        (nothing is hardcoded to m0-r1);
      * a failed -Check exits 1 without booting;
      * a boot that never reaches sys.boot_completed, an offline adb device, a
        non-PNG screencap and a release/sdk mismatch each exit 1, write a manifest
        with result 'fail', and RECORD the observed value instead of a verdict of
        pass.

    Exits 0 when every assertion passes, 1 otherwise. Leaves nothing behind outside
    its own temp workspace and never writes into the repo.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\qemu\tests\Test-CaptureEvidence.ps1
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Capture = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\capture-boot-evidence.ps1')).Path
$script:PsHost = (Get-Process -Id $PID).Path
$script:OnWindows = ($env:OS -eq 'Windows_NT')
$script:Work = Join-Path ([System.IO.Path]::GetTempPath()) ("emberbird-capture-tests-" + $PID)
if (Test-Path -LiteralPath $script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force }
New-Item -ItemType Directory -Path $script:Work -Force | Out-Null

$script:Pass = 0
$script:Fail = 0
$script:SectionStartFail = 0
$script:SectionStarted = $null
$script:LastLog = $null
function Assert([string] $Label, [bool] $Ok, [string] $Detail = '') {
    if ($Ok) { $script:Pass++; $tag = 'PASS' } else { $script:Fail++; $tag = 'FAIL' }
    $color = if ($Ok) { 'Green' } else { 'Red' }
    Write-Host ('  {0} {1}{2}' -f $tag, $Label, $(if ($Detail) { "  ($Detail)" } else { '' })) -ForegroundColor $color
}
function Section([string] $t) {
    if ($script:SectionStartFail -lt $script:Fail -and $script:LastLog -and (Test-Path -LiteralPath $script:LastLog)) {
        Write-Host '  --- capture log (tail) ---' -ForegroundColor Yellow
        Get-Content -LiteralPath $script:LastLog -Tail 25 | ForEach-Object { Write-Host "  | $_" }
    }
    if ($script:SectionStarted) {
        Write-Host ('  ({0:N1}s)' -f ((Get-Date) - $script:SectionStarted).TotalSeconds) -ForegroundColor DarkGray
    }
    $script:SectionStartFail = $script:Fail
    $script:SectionStarted = Get-Date
    Write-Host ''; Write-Host "== $t ==" -ForegroundColor Cyan
}

# --- fixtures --------------------------------------------------------------
$stubLauncher = Join-Path $script:Work 'stub-launcher.ps1'
$stubAdbPs    = Join-Path $script:Work 'stub-adb.ps1'
$image        = Join-Path $script:Work 'guest.iso'
$pngSource    = Join-Path $script:Work 'guest-screen.png'

# A 40x80 PNG, embedded so the suite needs no image tooling. The IHDR width and
# height are asserted against 40/80 below: the manifest's dimensions come from the
# bytes the stub adb actually streamed, not from anything the script was told.
$pngBase64 = 'iVBORw0KGgoAAAANSUhEUgAAACgAAABQCAIAAADk7aCWAAAAIGNIUk0AAHomAACAhAAA+gAAAIDoAAB1MAAA6mAAADqYAAAXcJy6UTwAAAAGYktHRAD/AP8A/6C9p5MAAAAldEVYdGRhdGU6Y3JlYXRlADIwMjYtMTEtMjlUMDU6MzU6MzUrMDA6MDB7/C9nAAAAJXRFWHRkYXRlOm1vZGlmeQAyMDI2LTExLTI5VDA1OjM1OjM1KzAwOjAwCqGX2wAAACh0RVh0ZGF0ZTp0aW1lc3RhbXAAMjAyNi0xMS0yOVQwNTozNTozNSswMDowMF20tgQAAAA+SURBVGje7c1BAQAABASwI7noYvDYCqySyYU+WcVisVgsFovFYrFYLBaLxWKxWCwWi8VisVgsFovFYrH4bbzfEgEgRzX1tAAAAABJRU5ErkJggg=='
[System.IO.File]::WriteAllBytes($pngSource, [System.Convert]::FromBase64String($pngBase64))
[System.IO.File]::WriteAllText($image, 'EMBERBIRD-TEST-GUEST-IMAGE')

@'
param([string]$Image, [string]$AdbPort = '58526', [switch]$Check, [switch]$DryRun, [int]$Cores = 4)
$rev = if ($env:LAUNCHER_REV) { $env:LAUNCHER_REV } else { 'm0-r1' }
if ($Check) {
    Write-Host 'EmberbirdOS launcher readiness (stub)'
    Write-Host "  launcher revision: $rev"
    if ($env:CHECK_EXIT) { exit [int] $env:CHECK_EXIT }
    exit 0
}
if ($DryRun) {
    Write-Host 'resolved command line:'
    if ($env:LAUNCHER_DRYRUN_STYLE -eq 'space') {
        Write-Host '  C:\Program Files\qemu\qemu-system-x86_64.exe -name EmberBirdOS -accel whpx'
    }
    else {
        Write-Host '  C:\qemu\qemu-system-x86_64.exe -m 4096 -machine q35,accel=whpx -device virtio-gpu-gfxstream-vulkan -netdev user,hostfwd=tcp::58526-:5555'
    }
    exit 0
}
Write-Output "boot: image=$Image adbport=$AdbPort"
$start = Get-Date
$exitAfter = if ($env:BOOT_EXIT_AFTER) { [int] $env:BOOT_EXIT_AFTER } else { 0 }
$deadline = $start.AddSeconds(180)
while ((Get-Date) -lt $deadline) {
    if ($env:STOP_FILE -and (Test-Path -LiteralPath $env:STOP_FILE)) { break }
    if ($exitAfter -gt 0 -and ((Get-Date) - $start).TotalSeconds -ge $exitAfter) { break }
    Start-Sleep -Milliseconds 200
}
Write-Output 'boot: exiting'
exit 0
'@ | Set-Content -LiteralPath $stubLauncher -Encoding ASCII

# One stub implementation, two platform shims: adb is invoked as an executable,
# so the shim is what the capture script resolves through -Adb.
@'
$a = $args
$state = if ($env:STUB_STATE) { $env:STUB_STATE } else { 'ok' }
function Out([string] $t) { [Console]::Out.Write($t + "`n") }
if ($a.Count -eq 0) { Out 'stub adb: no arguments'; exit 1 }
if ($a[0] -eq 'version') { Out 'Android Debug Bridge version 1.0.41 (stub)'; exit 0 }
if ($a[0] -eq 'connect') { Out "connected to $($a[1])"; exit 0 }
if ($a[0] -eq 'devices') {
    Out 'List of devices attached'
    if ($state -eq 'offline') { Out "127.0.0.1:58526`toffline" } else { Out "127.0.0.1:58526`tdevice product:arcadia model:Emberbird" }
    exit 0
}
if ($a[0] -eq '-s' -and $a.Count -ge 4) {
    $serial = $a[1]; $verb = $a[2]; $sub = $a[3]
    if ($verb -eq 'shell' -and $sub -eq 'getprop') {
        $value = switch ($a[4]) {
            'sys.boot_completed'          { if ($state -eq 'noboot') { '0' } else { '1' } }
            'ro.build.version.release'    { if ($state -eq 'wrongver') { '12' } else { '13' } }
            'ro.build.version.sdk'        { if ($state -eq 'wrongver') { '32' } else { '33' } }
            'ro.build.fingerprint'        { 'BlissOS/arcadia-x86/x86_64:13/TQ3A.230805/eng:userdebug/test-keys' }
            'ro.product.model'            { 'Emberbird x86_64' }
            default                       { '' }
        }
        Out $value
        exit 0
    }
    if ($verb -eq 'shell' -and $sub -eq 'reboot') {
        if ($env:STOP_FILE) { New-Item -ItemType File -Path $env:STOP_FILE -Force | Out-Null }
        Out 'rebooting'
        exit 0
    }
    if ($verb -eq 'exec-out' -and $sub -eq 'screencap' -and $a.Contains('-p')) {
        if ($state -eq 'badpng') { Out 'not a png'; exit 0 }
        $bytes = [System.IO.File]::ReadAllBytes($env:PNG_FILE)
        $stdout = [Console]::OpenStandardOutput()
        $stdout.Write($bytes, 0, $bytes.Length)
        $stdout.Flush()
        exit 0
    }
    Out "stub adb: unexpected -s $($a[1..($a.Count - 1)] -join ' ')"; exit 1
}
Out "stub adb: unexpected $($a -join ' ')"; exit 1
'@ | Set-Content -LiteralPath $stubAdbPs -Encoding ASCII

if ($script:OnWindows) {
    $stubAdb = Join-Path $script:Work 'adb.cmd'
    @'
@echo off
"%PSHOST%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0stub-adb.ps1" %*
exit /b %ERRORLEVEL%
'@ | Set-Content -LiteralPath $stubAdb -Encoding ASCII
}
else {
    $stubAdb = Join-Path $script:Work 'adb'
    @'
#!/usr/bin/env bash
exec "${PSHOST:?PSHOST must point at the PowerShell host}" -NoProfile -File "$(dirname "$0")/stub-adb.ps1" "$@"
'@ | Set-Content -LiteralPath $stubAdb -Encoding ASCII
    & chmod +x $stubAdb
}

$env:PSHOST    = $script:PsHost
$env:PNG_FILE  = $pngSource
$env:STOP_FILE = Join-Path $script:Work 'stop.flag'

# --- helpers ---------------------------------------------------------------
function Reset-StubState {
    Remove-Item Env:STUB_STATE -ErrorAction SilentlyContinue
    Remove-Item Env:LAUNCHER_REV -ErrorAction SilentlyContinue
    Remove-Item Env:CHECK_EXIT -ErrorAction SilentlyContinue
    Remove-Item Env:BOOT_EXIT_AFTER -ErrorAction SilentlyContinue
    Remove-Item Env:LAUNCHER_DRYRUN_STYLE -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $env:STOP_FILE) { Remove-Item -LiteralPath $env:STOP_FILE -Force }
}
function New-EvidenceDir([string] $Name) {
    $dir = Join-Path $script:Work $Name
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    return $dir
}
function Invoke-Capture {
    param([string] $Dir, [string[]] $Extra = @(), [string] $LogName = 'capture.log', [string] $ImagePath = '')
    $log = Join-Path $script:Work $LogName
    $img = if ($ImagePath) { $ImagePath } else { $image }
    $base = @('-Image', $img, '-Adb', $stubAdb, '-LauncherPath', $stubLauncher,
              '-EvidenceDir', $Dir, '-BootTimeoutMinutes', '1')
    & $script:PsHost -NoProfile -ExecutionPolicy Bypass -File $script:Capture @base @Extra *> $log
    $code = $LASTEXITCODE
    $script:LastLog = $log
    $text = ''
    if (Test-Path -LiteralPath $log) { $text = (Get-Content -LiteralPath $log -Raw) }
    return [pscustomobject]@{ ExitCode = $code; Text = $text }
}
function Get-Manifest([string] $Dir) {
    $path = Join-Path $Dir 'x3-x5-evidence.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
}
function Get-FileSha([string] $Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}
function Get-ArtifactNames([string] $Dir) {
    if (-not (Test-Path -LiteralPath $Dir)) { return @() }
    return @(Get-ChildItem -LiteralPath $Dir -File | ForEach-Object { $_.Name } | Sort-Object)
}

try {
    # --- 1. preflight ------------------------------------------------------
    Section 'Preflight (-Check)'
    $dir = New-EvidenceDir 'ev-preflight'
    $r = Invoke-Capture -Dir $dir -Extra @('-Check') -LogName 'preflight.log'
    Assert '-Check exits 0 when adb, image and revision are in place' ($r.ExitCode -eq 0) "exit $($r.ExitCode)"
    Assert '-Check reports the revision and the preflight verdict' `
        (($r.Text -match 'launcher revision: m0-r1') -and ($r.Text -match 'Preflight OK'))
    Assert '-Check writes no evidence' ((@(Get-ArtifactNames $dir)).Count -eq 0)

    Section 'Preflight with a missing image'
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-noimage') -Extra @('-Check') -LogName 'noimage.log' `
        -ImagePath (Join-Path $script:Work 'does-not-exist.iso')
    # A precondition the script can check itself: exit 2, nothing booted, nothing
    # written. (A missing -Image value is refused by parameter binding instead.)
    Assert 'a missing image is refused with exit 2' ($r.ExitCode -eq 2) "exit $($r.ExitCode)"
    Assert 'it says the image is missing' ($r.Text -match 'guest image not found')

    # --- 2. happy path -----------------------------------------------------
    Section 'Full capture (X3-X5)'
    $dir = New-EvidenceDir 'ev-happy'
    $r = Invoke-Capture -Dir $dir -LogName 'happy.log'
    Assert 'a complete run exits 0' ($r.ExitCode -eq 0) "exit $($r.ExitCode)"
    $names = Get-ArtifactNames $dir
    $expectedNames = @('x3-launcher-check.txt', 'x3-resolved-argv.txt', 'x3-x5-evidence.json',
                       'x4-getprop.txt', 'x4-home.png', 'x4-serial.err.log', 'x4-serial.log', 'x5-adb.txt')
    $missing = @($expectedNames | Where-Object { $names -notcontains $_ })
    Assert 'all eight artifacts are written' ($missing.Count -eq 0) ($missing -join ', ')
    $m = Get-Manifest $dir
    Assert 'the manifest reports result pass' ($null -ne $m -and $m.result -eq 'pass')
    Assert 'the manifest names the launcher revision and the resolved argv' `
        ($null -ne $m -and $m.launcher.revision -eq 'm0-r1' -and $m.launcher.argv -match 'qemu-system')
    Assert 'the screenshot is byte-identical to the guest screencap' `
        ($null -ne $m -and $m.guest.screenshot.isPng -and
         (Get-FileSha (Join-Path $dir 'x4-home.png')) -eq (Get-FileSha $pngSource))
    Assert 'the IHDR dimensions are parsed from those bytes (40x80)' `
        ($null -ne $m -and $m.guest.screenshot.width -eq 40 -and $m.guest.screenshot.height -eq 80) `
        "got $($m.guest.screenshot.width)x$($m.guest.screenshot.height)"
    Assert 'the measured release and sdk are recorded' `
        ($null -ne $m -and $m.guest.properties.'ro.build.version.release' -eq '13' -and
         $m.guest.properties.'ro.build.version.sdk' -eq '33')
    Assert 'adb is recorded in the device state and the guest powered off cleanly' `
        ($null -ne $m -and $m.guest.adbState -eq 'device' -and $m.guest.shutdown -eq 'powered-off') `
        "$($m.guest.adbState)/$($m.guest.shutdown)"
    Assert 'the manifest has no findings' ($null -ne $m -and @($m.findings).Count -eq 0)
    Assert 'the image hash is recorded' ($null -ne $m -and $m.guest.imageSha256 -eq (Get-FileSha $image))
    $getprop = Get-Content -LiteralPath (Join-Path $dir 'x4-getprop.txt') -Raw
    Assert 'the getprop transcript keeps the raw reads' `
        (($getprop -match 'sys.boot_completed=1') -and ($getprop -match 'ro.build.version.sdk=33'))

    # --- 2b. a QEMU path with spaces (C:\Program Files) --------------------
    Section 'Resolved argv with spaces in the QEMU path'
    $dir = New-EvidenceDir 'ev-spaced'
    $env:LAUNCHER_DRYRUN_STYLE = 'space'
    $r = Invoke-Capture -Dir $dir -LogName 'spaced.log'
    $m = Get-Manifest $dir
    Assert 'the capture still succeeds' ($r.ExitCode -eq 0) "exit $($r.ExitCode)"
    Assert 'the argv with a spaced path is recorded, not dropped' `
        ($null -ne $m -and $m.launcher.argv -match 'Program Files\\qemu\\qemu-system-x86_64\.exe') `
        $(if ($null -ne $m) { $m.launcher.argv } else { '<no manifest>' })
    Reset-StubState

    # --- 3. evidence is never silently replaced -----------------------------
    Section 'Overwrite protection'
    $sentinel = Join-Path $dir 'x4-home.png'
    $before = Get-FileSha $sentinel
    $r = Invoke-Capture -Dir $dir -LogName 'nooverwrite.log'
    Assert 'a second run without -Force exits 2' ($r.ExitCode -eq 2) "exit $($r.ExitCode)"
    Assert 'the existing screenshot is untouched' ((Get-FileSha $sentinel) -eq $before)
    $r = Invoke-Capture -Dir $dir -Extra @('-Force') -LogName 'force.log'
    Assert 'a second run with -Force replaces it (exit 0)' ($r.ExitCode -eq 0) "exit $($r.ExitCode)"

    # --- 4. the revision gate ----------------------------------------------
    Section 'Launcher revision gate'
    $dir = New-EvidenceDir 'ev-rev'
    $env:LAUNCHER_REV = 'm0-r0'
    $r = Invoke-Capture -Dir $dir -LogName 'rev.log'
    Assert 'a revision other than -ExpectRevision exits 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'it stops before booting: only the -Check transcript is written' `
        (((Get-ArtifactNames $dir) -join ',') -eq 'x3-launcher-check.txt') ((Get-ArtifactNames $dir) -join ',')
    Assert 'it says why' ($r.Text -match 'is not the expected')
    $dir = New-EvidenceDir 'ev-rev-ok'
    $r = Invoke-Capture -Dir $dir -Extra @('-ExpectRevision', 'm0-r0') -LogName 'rev-ok.log'
    Assert '-ExpectRevision is honoured rather than hardcoded' ($r.ExitCode -eq 0) "exit $($r.ExitCode)"
    Reset-StubState

    # --- 5. a host that is not ready ---------------------------------------
    Section 'Failed launcher -Check'
    $dir = New-EvidenceDir 'ev-checkfail'
    $env:CHECK_EXIT = '1'
    $r = Invoke-Capture -Dir $dir -LogName 'checkfail.log'
    Assert 'a failed -Check exits 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'no manifest is written for a boot that never happened' `
        (-not (Test-Path -LiteralPath (Join-Path $dir 'x3-x5-evidence.json')))
    Reset-StubState

    # --- 6. boots that must fail closed ------------------------------------
    Section 'Boot never completes'
    $dir = New-EvidenceDir 'ev-noboot'
    $env:STUB_STATE = 'noboot'
    $env:BOOT_EXIT_AFTER = '3'
    $r = Invoke-Capture -Dir $dir -LogName 'noboot.log'
    $m = Get-Manifest $dir
    Assert 'exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'the manifest records result fail and boot_completed 0' `
        ($null -ne $m -and $m.result -eq 'fail' -and $m.guest.properties.'sys.boot_completed' -eq '0')
    Assert 'the finding names the missing boot signal' ($null -ne $m -and (@($m.findings) -join ' ') -match 'sys.boot_completed')

    Section 'Release/sdk mismatch'
    $dir = New-EvidenceDir 'ev-wrongver'
    Remove-Item Env:BOOT_EXIT_AFTER -ErrorAction SilentlyContinue
    $env:STUB_STATE = 'wrongver'
    $r = Invoke-Capture -Dir $dir -LogName 'wrongver.log'
    $m = Get-Manifest $dir
    Assert 'exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'the MEASURED release/sdk are recorded (12/32), not the expected ones' `
        ($null -ne $m -and $m.result -eq 'fail' -and
         $m.guest.properties.'ro.build.version.release' -eq '12' -and $m.guest.properties.'ro.build.version.sdk' -eq '32')

    Section 'adb device offline'
    $dir = New-EvidenceDir 'ev-offline'
    $env:STUB_STATE = 'offline'
    $r = Invoke-Capture -Dir $dir -LogName 'offline.log'
    $m = Get-Manifest $dir
    Assert 'exit 1 with adbState offline' ($r.ExitCode -eq 1 -and $null -ne $m -and $m.guest.adbState -eq 'offline')
    Assert 'the finding distinguishes offline from absent' ($null -ne $m -and (@($m.findings) -join ' ') -match 'offline')

    Section 'Screencap is not a PNG'
    $dir = New-EvidenceDir 'ev-badpng'
    $env:STUB_STATE = 'badpng'
    $r = Invoke-Capture -Dir $dir -LogName 'badpng.log'
    $m = Get-Manifest $dir
    Assert 'exit 1 with isPng false' ($r.ExitCode -eq 1 -and $null -ne $m -and $m.guest.screenshot.isPng -eq $false)

    Reset-StubState
}
finally {
    Reset-StubState
    Remove-Item Env:PSHOST -ErrorAction SilentlyContinue
    Remove-Item Env:PNG_FILE -ErrorAction SilentlyContinue
    Remove-Item Env:STOP_FILE -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force }
}

Write-Host ''
Write-Host ("  {0} passed, {1} failed" -f $script:Pass, $script:Fail) -ForegroundColor $(if ($script:Fail -eq 0) { 'Green' } else { 'Red' })
if ($script:Fail -gt 0) { exit 1 }
exit 0
