#Requires -Version 5.1
<#
.SYNOPSIS
    Capture the M2 X3-X5 boot evidence in one run (EmberbirdOS).

.DESCRIPTION
    Docs/M2-GUEST-BOOT-PROOF.md section 4.3 (X3, the exact boot recipe) and
    section 4.4 (X4 usable UI, X5 ADB liveness) used to be a list of commands an
    operator had to run by hand and copy out. Hand-run evidence is where a proof
    quietly stops being reproducible: a typed command line, a screenshot from a
    different boot, a getprop read taken by eye. This script performs exactly
    those steps against a provisioned Windows host and writes the artifacts into
    docs/evidence/M2/ in one pass:

      x3-launcher-check.txt   launcher -Check output (proves the revision)
      x3-resolved-argv.txt    launcher -DryRun output (the resolved QEMU argv)
      x4-serial.log           the launcher's stdout/stderr for the boot
      x4-getprop.txt          the raw getprop reads used by X4/X5
      x4-home.png             screencap of the guest UI (X4), byte-for-byte
      x5-adb.txt              adb connect / adb devices transcripts (X5)
      x3-x5-evidence.json     everything above, hashed, with the verdict

    It fails closed. Anything it cannot prove is recorded as a failure in the
    JSON with the observed value, never written up as a pass: a boot that never
    reaches sys.boot_completed, an adb device that is offline, a screenshot that
    is not a PNG, or a launcher revision other than -ExpectRevision all end in
    exit 1 with the measured values kept as evidence.

    It does not modify the launcher. M0 is frozen (revision m0-r1); this script
    only drives it. The VM it starts is stopped at the end - gracefully first
    (adb shell reboot -p), forcefully only if the guest does not power off, and
    which of the two happened is recorded.

.PARAMETER Image
    The guest image to boot (passed to the launcher's -Image).

.PARAMETER EvidenceDir
    Where the artifacts land. Default: <repo>/docs/evidence/M2. Existing
    artifacts are never overwritten without -Force, so a second run cannot
    silently replace the evidence of a first.

.PARAMETER Adb
    adb executable. Default: adb on PATH, else <repo>/tools/platform-tools/adb.exe
    (where provision-host.ps1 -FetchPlatformTools puts it).

.PARAMETER LauncherPath
    Default: launch-emberbird.ps1 next to this script.

.PARAMETER BootTimeoutMinutes
    How long to wait for sys.boot_completed == 1. Default 25 (software rendering).

.PARAMETER AdbPort
    Host port forwarded to the guest's :5555. Default 58526, the launcher default;
    passed to the launcher as -AdbPort so the two cannot disagree.

.PARAMETER ExpectRevision
    The launcher revision the boot must record. Default m0-r1, the approved M2
    revision; M2 evidence must name it (docs/M2-GUEST-BOOT-PROOF.md section 4.3).

.PARAMETER ExpectRelease / ExpectSdk
    The Android version X5 asserts. Defaults 13 / 33. A mismatch is recorded as a
    failure with the measured value, because it is a finding for the plan, not a
    value to paper over.

.PARAMETER LauncherArgs
    Extra arguments for the launcher, e.g. -LauncherArgs '-Cores','6'.

.PARAMETER Check
    Preflight only: resolve adb, check the image, run the launcher's -Check and
    verify the revision. Starts no VM and writes nothing.

.PARAMETER Force
    Overwrite existing artifacts in -EvidenceDir.

.PARAMETER KeepRunning
    Leave the VM running when the capture ends (for inspection after a failure).

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\qemu\capture-boot-evidence.ps1 -Image C:\images\bliss_arcadia-x86.iso -Check

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\qemu\capture-boot-evidence.ps1 -Image C:\images\bliss_arcadia-x86.iso
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string] $Image,

    [string] $EvidenceDir,
    [string] $Adb,
    [string] $LauncherPath,
    [int]    $BootTimeoutMinutes = 25,
    [int]    $AdbPort = 58526,
    [string] $ExpectRevision = 'm0-r1',
    [string] $ExpectRelease = '13',
    [string] $ExpectSdk = '33',
    [string[]] $LauncherArgs = @(),
    [switch] $Check,
    [switch] $Force,
    [switch] $KeepRunning
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
if (-not $EvidenceDir) { $EvidenceDir = Join-Path $script:RepoRoot 'docs\evidence\M2' }
if (-not $LauncherPath) { $LauncherPath = Join-Path $PSScriptRoot 'launch-emberbird.ps1' }

$script:Findings = New-Object System.Collections.ArrayList
$script:Failures = 0

function Section([string] $Text) { Write-Host ''; Write-Host "== $Text ==" -ForegroundColor Cyan }
function Info    ([string] $Text) { Write-Host "  [INFO] $Text" }
function Ok      ([string] $Text) { Write-Host "  [ OK ] $Text" -ForegroundColor Green }
function Warn    ([string] $Text) { Write-Host "  [WARN] $Text" -ForegroundColor Yellow }
function Fail    ([string] $Text) {
    $script:Failures++
    Write-Host "  [FAIL] $Text" -ForegroundColor Red
    [void] $script:Findings.Add($Text)
}

# --- preconditions ---------------------------------------------------------
function Resolve-AdbExecutable {
    if ($Adb) {
        if (-not (Test-Path -LiteralPath $Adb)) { throw "adb not found at -Adb '$Adb'." }
        return (Resolve-Path -LiteralPath $Adb).Path
    }
    $cmd = Get-Command 'adb' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    $local = Join-Path $script:RepoRoot 'tools\platform-tools\adb.exe'
    if (Test-Path -LiteralPath $local) { return $local }
    throw 'adb not found: put it on PATH, pass -Adb <path>, or run tools/qemu/provision-host.ps1 -FetchPlatformTools.'
}

function Invoke-Adb {
    param([string] $AdbExe, [string[]] $Arguments, [int] $TimeoutSeconds = 60)
    # adb writes progress to stderr; both streams belong in the transcript, and a
    # non-zero exit is data (the caller decides), not an abort.
    $out = & $AdbExe @Arguments 2>&1 | Out-String
    return [pscustomobject]@{ Text = (($out -replace "`r", '')).Trim(); ExitCode = $LASTEXITCODE }
}

function Get-Prop {
    param([string] $AdbExe, [string] $Serial, [string] $Name)
    # adb on Windows terminates lines with CRLF; the value is compared exactly, so
    # the transcript is normalized before comparison rather than matched loosely.
    $r = Invoke-Adb -AdbExe $AdbExe -Arguments @('-s', $Serial, 'shell', 'getprop', $Name)
    return $r.Text.Trim()
}

function Write-EvidenceText {
    param([string] $Path, [string] $Text)
    # UTF-8 without BOM, LF line endings: the artifacts are committed, and a CRLF
    # transcript would make every diff look total.
    $normalized = ($Text -replace "`r`n", "`n") -replace "`r", "`n"
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $normalized, $utf8)
}

function Get-Executable {
    # The PowerShell host that is running this script, so the launcher is started
    # the same way the operator starts it (5.1 on Windows, pwsh where this is
    # exercised in CI).
    return (Get-Process -Id $PID).Path
}

function Quote-Arg([string] $Value) {
    if ($Value -match '[\s"]') { return '"' + $Value + '"' }
    return $Value
}

function Stop-ProcessTree {
    param([int] $ProcessId)
    $taskkill = Get-Command 'taskkill.exe' -ErrorAction SilentlyContinue
    if ($taskkill) {
        & taskkill.exe /PID $ProcessId /T /F 2>&1 | Out-Null
        return
    }
    Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
}

# --- screenshot ------------------------------------------------------------
function Save-Screenshot {
    param([string] $AdbExe, [string] $Serial, [string] $Path)

    # exec-out screencap -p is a binary stream. PowerShell would decode it as text
    # and corrupt every 0x0A/0x0D it meets, so the child's raw stdout is copied.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $AdbExe
    $psi.Arguments = ('-s {0} exec-out screencap -p' -f (Quote-Arg $Serial))
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = [System.Diagnostics.Process]::Start($psi)
    $fs = [System.IO.File]::Create($Path)
    try {
        $proc.StandardOutput.BaseStream.CopyTo($fs)
    }
    finally {
        $fs.Dispose()
    }
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; Stderr = $stderr }
}

function Get-PngFacts {
    param([string] $Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $magic = @(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
    $isPng = $bytes.Length -ge 33
    if ($isPng) {
        for ($i = 0; $i -lt $magic.Count; $i++) {
            if ($bytes[$i] -ne $magic[$i]) { $isPng = $false; break }
        }
    }
    $width = 0; $height = 0
    if ($isPng) {
        # Multiplication, not -shl: PowerShell keeps [byte] through a shift, so
        # 1 -shl 8 wraps to 0 and a 400-pixel-wide capture reads as 144.
        $width  = ([int] $bytes[16] * 16777216) + ([int] $bytes[17] * 65536) + ([int] $bytes[18] * 256) + [int] $bytes[19]
        $height = ([int] $bytes[20] * 16777216) + ([int] $bytes[21] * 65536) + ([int] $bytes[22] * 256) + [int] $bytes[23]
    }
    return [pscustomobject]@{ IsPng = $isPng; Width = $width; Height = $height; Size = $bytes.Length }
}

# --- main ------------------------------------------------------------------
$artifacts = [ordered]@{
    'x3-launcher-check'  = Join-Path $EvidenceDir 'x3-launcher-check.txt'
    'x3-resolved-argv'   = Join-Path $EvidenceDir 'x3-resolved-argv.txt'
    'x4-serial-log'      = Join-Path $EvidenceDir 'x4-serial.log'
    'x4-serial-err'      = Join-Path $EvidenceDir 'x4-serial.err.log'
    'x4-getprop'         = Join-Path $EvidenceDir 'x4-getprop.txt'
    'x4-home'            = Join-Path $EvidenceDir 'x4-home.png'
    'x5-adb'             = Join-Path $EvidenceDir 'x5-adb.txt'
    'manifest'           = Join-Path $EvidenceDir 'x3-x5-evidence.json'
}

Section 'Preconditions'
$imagePath = $null
try {
    $imagePath = (Resolve-Path -LiteralPath $Image).Path
    Ok "guest image: $imagePath"
}
catch {
    Fail "guest image not found: '$Image'."
}
if (-not (Test-Path -LiteralPath $LauncherPath)) {
    Fail "launcher not found at '$LauncherPath'."
}
$adbExe = $null
try {
    $adbExe = Resolve-AdbExecutable
    $adbVer = (Invoke-Adb -AdbExe $adbExe -Arguments @('version')).Text
    $adbFirst = ($adbVer -split "`n")[0]
    Ok "adb: $adbExe ($adbFirst)"
}
catch {
    Fail $_.Exception.Message
}
if ($script:Failures -gt 0) {
    Write-Host ''
    Write-Host "  Preconditions failed; nothing was booted and no evidence was written." -ForegroundColor Red
    exit 2
}

$expected = @($artifacts.Values)
if (-not $Force) {
    $existing = @($expected | Where-Object { Test-Path -LiteralPath $_ })
    if ($existing.Count -gt 0) {
        Write-Host ''
        Write-Host '  Evidence already exists; refusing to overwrite it:' -ForegroundColor Red
        $existing | ForEach-Object { Write-Host "    $_" }
        Write-Host '  Move it aside, or pass -Force to replace it deliberately.' -ForegroundColor Red
        exit 2
    }
}
if (-not (Test-Path -LiteralPath $EvidenceDir)) {
    New-Item -ItemType Directory -Path $EvidenceDir -Force | Out-Null
}

$hostExe = Get-Executable
$launcherFull = (Resolve-Path -LiteralPath $LauncherPath).Path

# --- X3: launcher -Check (the revision the evidence is tied to) ------------
Section 'X3 launcher readiness (-Check)'
$checkArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $launcherFull, '-Check')
$checkOut = (& $hostExe @checkArgs 2>&1 | Out-String)
$checkText = ($checkOut -replace "`r`n", "`n").Trim()
$checkExit = $LASTEXITCODE
$revision = ''
if ($checkText -match 'launcher revision:\s*(\S+)') { $revision = $Matches[1] }

Info "launcher revision: $(if ($revision) { $revision } else { '<not reported>' })"
if (-not $revision) {
    Fail 'the launcher did not report its revision; the evidence cannot be tied to a M0 revision.'
}
elseif ($revision -ne $ExpectRevision) {
    Fail "launcher revision '$revision' is not the expected '$ExpectRevision' (M2 evidence must record the approved revision)."
}
else {
    Ok "revision matches -ExpectRevision ($ExpectRevision)"
}
if ($checkExit -ne 0) {
    # -Check exits non-zero when a host prerequisite is missing (QEMU, OVMF, WHPX).
    # A boot cannot succeed without them, so this is a failure, not a warning.
    Fail "launcher -Check exited $checkExit. A host prerequisite is missing (see the transcript); the boot would fail."
}

if ($Check) {
    Section 'Preflight only'
    Info 'artifacts that a full run would write:'
    $expected | ForEach-Object { Info "  $_" }
    Write-Host ''
    if ($script:Failures -gt 0) { Write-Host "  $($script:Failures) problem(s) found; a full run would fail." -ForegroundColor Red; exit 1 }
    Write-Host '  Preflight OK: adb, image and launcher revision are in place.' -ForegroundColor Green
    exit 0
}

Write-EvidenceText -Path $artifacts['x3-launcher-check'] -Text $checkText
if ($script:Failures -gt 0) {
    Write-Host ''
    Write-Host '  X3 cannot be tied to the approved revision; stopping before the boot. The -Check transcript above is the evidence.' -ForegroundColor Red
    exit 1
}

# --- X3: resolved QEMU argv (-DryRun) ---------------------------------------
Section 'X3 resolved QEMU command line (-DryRun)'
$dryArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $launcherFull,
             '-Image', $imagePath, '-AdbPort', "$AdbPort", '-DryRun') + $LauncherArgs
$dryOut = (& $hostExe @dryArgs 2>&1 | Out-String)
$dryText = ($dryOut -replace "`r`n", "`n").Trim()
$dryExit = $LASTEXITCODE
$argv = ''
foreach ($line in ($dryText -split "`n")) {
    $t = $line.Trim()
    # The launcher prints "$QemuExe $pretty" unquoted, so the path may contain spaces
    # (C:\Program Files\qemu\...). Match the exe name plus at least one flag rather
    # than anchoring on a space-free token, and take the first such line.
    if ($t -match 'qemu-system[\w.-]*\.exe\s' -and $t -match '\s-[\w-]') { $argv = $t; break }
}
if ($dryExit -ne 0) { Fail "launcher -DryRun exited $dryExit; no resolved command line was produced." }
if (-not $argv) {
    Fail 'launcher -DryRun printed no qemu-system command line (X3 has no evidence without it).'
}
else {
    Ok 'resolved QEMU command line captured'
    if ($script:Findings.Count -eq 0) { Info ($argv.Substring(0, [Math]::Min(160, $argv.Length)) + '...') }
}
Write-EvidenceText -Path $artifacts['x3-resolved-argv'] -Text $dryText
if ($script:Failures -gt 0) {
    Write-Host ''
    Write-Host '  X3 could not be captured; stopping before the boot.' -ForegroundColor Red
    exit 1
}

# --- boot ------------------------------------------------------------------
Section 'Boot'
$serial = "127.0.0.1:$AdbPort"
$logOut = $artifacts['x4-serial-log']
$logErr = $artifacts['x4-serial-err']
$bootArgv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Quote-Arg $launcherFull),
              '-Image', (Quote-Arg $imagePath), '-AdbPort', "$AdbPort") + $LauncherArgs
$launcherProc = Start-Process -FilePath $hostExe -ArgumentList ($bootArgv -join ' ') -PassThru `
    -RedirectStandardOutput $logOut -RedirectStandardError $logErr
Info "launcher pid $($launcherProc.Id); transcript: $logOut"
Info "waiting up to $BootTimeoutMinutes min for sys.boot_completed on $serial"

$bootCompleted = ''
$connectText = ''
$getpropLines = New-Object System.Collections.ArrayList
$deadline = (Get-Date).AddMinutes($BootTimeoutMinutes)
$lastConnectAt = [datetime]::MinValue
while ((Get-Date) -lt $deadline) {
    if ($launcherProc.HasExited) { break }
    if (((Get-Date) - $lastConnectAt).TotalSeconds -ge 30) {
        $connectText = (Invoke-Adb -AdbExe $adbExe -Arguments @('connect', $serial)).Text
        $lastConnectAt = Get-Date
    }
    $bootCompleted = Get-Prop -AdbExe $adbExe -Serial $serial -Name 'sys.boot_completed'
    [void] $getpropLines.Add(('sys.boot_completed={0}  ({1:HH:mm:ss})' -f $bootCompleted, (Get-Date)))
    if ($bootCompleted -eq '1') { break }
    Start-Sleep -Seconds 5
}

# --- X4/X5: probe ----------------------------------------------------------
$props = [ordered]@{}
$propNames = @('sys.boot_completed', 'ro.build.version.release', 'ro.build.version.sdk',
               'ro.build.fingerprint', 'ro.product.model')
Section 'X4/X5 guest probes'
if ($bootCompleted -eq '1') {
    Ok 'sys.boot_completed == 1'
}
elseif ($launcherProc.HasExited) {
    Fail "the launcher exited (code $($launcherProc.ExitCode)) before the guest reported sys.boot_completed=1."
}
else {
    Fail "sys.boot_completed did not become 1 within $BootTimeoutMinutes min (last value: '$bootCompleted')."
}
foreach ($name in $propNames) {
    $value = Get-Prop -AdbExe $adbExe -Serial $serial -Name $name
    $props[$name] = $value
    [void] $getpropLines.Add(("{0}={1}" -f $name, $value))
}
$devicesText = (Invoke-Adb -AdbExe $adbExe -Arguments @('devices', '-l')).Text

$release = $props['ro.build.version.release']
$sdk = $props['ro.build.version.sdk']
if ($release -ne $ExpectRelease) { Fail "ro.build.version.release is '$release', expected '$ExpectRelease'." }
else { Ok "ro.build.version.release == $release" }
if ($sdk -ne $ExpectSdk) { Fail "ro.build.version.sdk is '$sdk', expected '$ExpectSdk'." }
else { Ok "ro.build.version.sdk == $sdk" }

# `adb devices` must list this serial in the `device` state; `offline` or
# `unauthorized` is a reachable adb server with no usable guest, which is the
# failure X5 exists to distinguish from a dead one.
$serialState = ''
foreach ($line in ($devicesText -split "`n")) {
    if ($line -match ('^' + [regex]::Escape($serial) + '\s+(\S+)')) { $serialState = $Matches[1] }
}
if ($serialState -eq 'device') { Ok "adb devices: $serial device" }
else { Fail "adb devices does not list $serial as 'device' (state: '$(if ($serialState) { $serialState } else { 'absent' })')." }

# --- X4: screenshot --------------------------------------------------------
Section 'X4 screenshot'
$pngFacts = $null
$shot = Save-Screenshot -AdbExe $adbExe -Serial $serial -Path $artifacts['x4-home']
if ($shot.ExitCode -ne 0) { Warn "screencap exited $($shot.ExitCode): $($shot.Stderr.Trim())" }
$pngFacts = Get-PngFacts -Path $artifacts['x4-home']
if (-not $pngFacts.IsPng) {
    Fail "screencap did not produce a PNG ($($pngFacts.Size) byte(s)); the UI is not captured."
}
else {
    Ok "screenshot: $($pngFacts.Width)x$($pngFacts.Height), $($pngFacts.Size) bytes"
}

# --- stop the VM -----------------------------------------------------------
$shutdown = 'not-started'
if (-not $KeepRunning) {
    Section 'Shutdown'
    $r = Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $serial, 'shell', 'reboot', '-p')
    $shutdown = 'poweroff-requested'
    $until = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $until -and -not $launcherProc.HasExited) { Start-Sleep -Seconds 1 }
    if (-not $launcherProc.HasExited) {
        Warn 'guest did not power off within 90 s; stopping launcher pid tree.'
        Stop-ProcessTree -ProcessId $launcherProc.Id
        $shutdown = 'forced'
        Start-Sleep -Seconds 3
    }
    else {
        $shutdown = 'powered-off'
        Ok "guest powered off (launcher exit $($launcherProc.ExitCode))"
    }
}
else {
    Warn "VM left running (pid $($launcherProc.Id)) because -KeepRunning was given."
}

Write-EvidenceText -Path $artifacts['x4-getprop'] -Text (($getpropLines -join "`n"))
Write-EvidenceText -Path $artifacts['x5-adb'] -Text (@(
    ('# adb connect {0}' -f $serial), $connectText, '',
    '# adb devices -l', $devicesText, '',
    ('# adb shell reboot -p  ->  shutdown: {0}' -f $shutdown)
) -join "`n")

# --- manifest --------------------------------------------------------------
Section 'Evidence manifest'
function Get-FileFacts([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    return [ordered]@{
        path   = $Path
        bytes  = (Get-Item -LiteralPath $Path).Length
        sha256 = $hash
    }
}

$result = 'pass'
$verdict = 'X3-X5 captured'
if ($script:Failures -gt 0) {
    $result = 'fail'
    $verdict = "$($script:Failures) check(s) failed; see findings"
}

$manifest = [ordered]@{
    schemaVersion  = 1
    milestone      = 'M2'
    criteria       = 'X3, X4, X5'
    capturedAtUtc  = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    host           = [ordered]@{
        os     = [System.Environment]::OSVersion.VersionString
        psHost = $hostExe
        pwsh   = $PSVersionTable.PSVersion.ToString()
        adb    = $adbExe
    }
    launcher       = [ordered]@{
        path             = $launcherFull
        revision         = $revision
        expectedRevision = $ExpectRevision
        argv             = $argv
    }
    guest          = [ordered]@{
        imagePath   = $imagePath
        imageSha256 = (Get-FileHash -LiteralPath $imagePath -Algorithm SHA256).Hash.ToLowerInvariant()
        adbSerial   = $serial
        properties  = $props
        expected    = [ordered]@{ release = $ExpectRelease; sdk = $ExpectSdk }
        adbState    = $serialState
        screenshot  = [ordered]@{
            width  = $pngFacts.Width
            height = $pngFacts.Height
            isPng  = $pngFacts.IsPng
        }
        shutdown    = $shutdown
    }
    artifacts      = [ordered]@{
        'x3-launcher-check' = Get-FileFacts $artifacts['x3-launcher-check']
        'x3-resolved-argv'  = Get-FileFacts $artifacts['x3-resolved-argv']
        'x4-serial-log'     = Get-FileFacts $artifacts['x4-serial-log']
        'x4-getprop'        = Get-FileFacts $artifacts['x4-getprop']
        'x4-home'           = Get-FileFacts $artifacts['x4-home']
        'x5-adb'            = Get-FileFacts $artifacts['x5-adb']
    }
    result         = $result
    verdict        = $verdict
    findings       = @($script:Findings)
}
$manifestPath = $artifacts['manifest']
Write-EvidenceText -Path $manifestPath -Text ($manifest | ConvertTo-Json -Depth 8)
Ok "manifest: $manifestPath"

Write-Host ''
if ($script:Failures -gt 0) {
    Write-Host "  RESULT: FAIL - $($script:Failures) check(s) failed. The observed values are recorded; X3-X5 are not satisfied." -ForegroundColor Red
    exit 1
}
Write-Host '  RESULT: PASS - X3-X5 captured. Record them in docs/M2-GUEST-BOOT-PROOF.md section 8.' -ForegroundColor Green
exit 0
