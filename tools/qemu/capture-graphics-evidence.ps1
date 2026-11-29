#Requires -Version 5.1
<#
.SYNOPSIS
    Capture the M3a graphics evidence (A1-A5) from a running guest (EmberbirdOS).

.DESCRIPTION
    Docs/M3-GRAPHICS-GATE.md section 1 defines five deliverables for M3a, the gate
    that closes Graphics Proof: a stable home screen (A1), two freeform windows
    composited at once (A2), 60 fps at 1080p while the guest UI scrolls (A3), no
    rendering errors over a 10-minute idle soak (A4), and host CPU headroom (A5).
    Its own words for A3 are "the latency histogram, not a screenshot": the number
    has to come from SurfaceFlinger's own frame timestamps, and it has to be the
    number the bytes say, not a value typed into a report.

    This script attaches to an already booted guest over adb (it never starts or
    stops a VM - the frozen M0 launcher and capture-boot-evidence.ps1 own that) and
    writes, in one pass:

      a1-boot-properties.txt  sys.boot_completed, release, sdk, fingerprint
      a1-surfaceflinger.txt   dumpsys SurfaceFlinger (the GLES line decides A1)
      a1-home.png             screencap of the home screen
      a2-layers.txt           dumpsys SurfaceFlinger --list (the layer inventory)
      a2-windows.png          screencap with the two freeform windows up
      a3-latency.txt          the raw --latency dump the fps is computed from
      a4-logcat.txt           the soak transcript, with the rendering matches
      a5-host-cpu.txt         per-core host CPU, idle and under the scroll burst
      a1-a5-evidence.json     everything above, hashed, with the verdict

    It fails closed. Every criterion is compared against the measured value, and a
    criterion that cannot be measured is a finding, not a warning: an adb device
    that is gone, a dump that is empty, a latency sample with fewer frames than
    -MinFrames, a non-monotonic timestamp series, a screencap that is not a PNG at
    the expected resolution, a window inventory with fewer than -MinFreeformWindows
    distinct app layers, a GLES vendor other than -ExpectGlesVendor, a rendering
    error in the soak logcat, or a device that drops off adb during the soak all
    end in exit 1 with the measured values kept as evidence.

    A3's fps is computed from the sample itself: SurfaceFlinger's --latency output
    is a refresh period followed by up to 128 rows of desired/actual/frame-ready
    nanoseconds, padded with INT64_MAX. The fps is (frames - 1) over the span
    between the first and last valid present timestamp, so an idle screen with a
    handful of frames cannot be reported as a fast one.

.PARAMETER Serial
    The adb serial of the running guest, e.g. 127.0.0.1:58526.

.PARAMETER EvidenceDir
    Where the artifacts land. Default: <repo>/docs/evidence/M3a. Existing
    artifacts are never overwritten without -Force.

.PARAMETER Adb
    adb executable. Default: adb on PATH, else <repo>/tools/platform-tools/adb.exe.

.PARAMETER Layer
    The SurfaceFlinger layer to measure for A3, as printed by
    `dumpsys SurfaceFlinger --list`. When omitted, -App selects it, and an
    ambiguous match is a finding that lists the candidates rather than a guess.

.PARAMETER App
    The package whose layer is measured when -Layer is omitted.

.PARAMETER MinFps
    A3 pass threshold. Default 55 (M3a asks for 60 fps "for UI scrolling"; 55
    admits a 60 Hz guest's jitter while still failing a 30 fps path).

.PARAMETER MinFrames
    The smallest credible A3 sample. Default 30.

.PARAMETER ExpectWidth / ExpectHeight
    The A1/A3 resolution. Default 1920x1080; the transposed portrait capture is
    accepted as the same 1080p scanout.

.PARAMETER MinFreeformWindows
    Distinct app packages required in the layer inventory. Default 2 (A2).

.PARAMETER ExpectGlesVendor
    The GLES driver M3a is proving: guest mesa on virtio-gpu. Default Mesa. The
    dump is recorded either way; a mismatch is a finding.

.PARAMETER SoakMinutes
    A4 soak length. Default 10 (the gate's number).

.PARAMETER ScrollBurst
    Number of input swipes performed before the A3 latency read and during the A5
    scroll sample. Default 6.

.PARAMETER Check
    Preflight only: resolve adb, prove the device is online and booted, list the
    layers. Starts nothing and writes nothing.

.PARAMETER Force
    Overwrite existing artifacts in -EvidenceDir.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\qemu\capture-graphics-evidence.ps1 127.0.0.1:58526 -Check

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\qemu\capture-graphics-evidence.ps1 127.0.0.1:58526 -App com.example.app
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string] $Serial,

    [string] $EvidenceDir,
    [string] $Adb,
    [string] $Layer,
    [string] $App,
    [int]    $MinFps = 55,
    [int]    $MinFrames = 30,
    [int]    $ExpectWidth = 1920,
    [int]    $ExpectHeight = 1080,
    [int]    $MinFreeformWindows = 2,
    [string] $ExpectGlesVendor = 'Mesa',
    [double] $SoakMinutes = 10,
    [int]    $ScrollBurst = 6,
    [switch] $Check,
    [switch] $Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
if (-not $EvidenceDir) { $EvidenceDir = Join-Path $script:RepoRoot 'docs\evidence\M3a' }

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

# --- process helpers -------------------------------------------------------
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
    param([string] $AdbExe, [string[]] $Arguments)
    # adb writes progress to stderr; both streams belong in the transcript, and a
    # non-zero exit is data (the caller decides), not an abort.
    $out = & $AdbExe @Arguments 2>&1 | Out-String
    return [pscustomobject]@{ Text = (($out -replace "`r", '')).Trim(); ExitCode = $LASTEXITCODE }
}

function Write-EvidenceText {
    param([string] $Path, [string] $Text)
    # UTF-8 without BOM, LF line endings: the artifacts are committed, and a CRLF
    # transcript would make every diff look total.
    $normalized = ($Text -replace "`r`n", "`n") -replace "`r", "`n"
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $normalized, $utf8)
}

function Get-FileFacts {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    return [ordered]@{
        path   = $Path
        bytes  = (Get-Item -LiteralPath $Path).Length
        sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    }
}

# --- screenshot ------------------------------------------------------------
function Save-Screencap {
    param([string] $AdbExe, [string] $SerialArg, [string] $Path)
    # exec-out screencap -p is a binary stream. PowerShell would decode it as text
    # and corrupt every 0x0A/0x0D it meets, so the child's raw stdout is copied.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $AdbExe
    $psi.Arguments = ('-s {0} exec-out screencap -p' -f $SerialArg)
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $fs = [System.IO.File]::Create($Path)
    try { $proc.StandardOutput.BaseStream.CopyTo($fs) }
    finally { $fs.Dispose() }
    [void] $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return $proc.ExitCode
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

function Test-Mp4 {
    param([string] $Path)
    # MP4 is a box stream: bytes 4-7 are "ftyp", bytes 8-11 the brand. Checking
    # that, plus a size floor, is what separates a real recording from an empty
    # file adb created when screenrecord was rejected.
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $isMp4 = $bytes.Length -ge 12
    $brand = ''
    if ($isMp4) {
        $tag = [System.Text.Encoding]::ASCII.GetString($bytes, 4, 4)
        if ($tag -ne 'ftyp') { $isMp4 = $false }
        else { $brand = [System.Text.Encoding]::ASCII.GetString($bytes, 8, 4) }
    }
    return [pscustomobject]@{ IsMp4 = $isMp4; Brand = $brand; Size = $bytes.Length }
}

# --- SurfaceFlinger --latency ----------------------------------------------
function Get-LatencyStats {
    param([string] $Text)
    # Output: one refresh-period line, then up to 128 rows of
    # "desired actual frame-ready" nanoseconds. Unused rows are padded with
    # INT64_MAX (newer) or zeros (older). A row counts only when its actual
    # present timestamp is a real time, and the fps is derived from those
    # timestamps alone: (frames - 1) over (last - first).
    $max = [int64]::MaxValue
    $valid = New-Object System.Collections.ArrayList
    $nonMonotonic = $false
    $invalidRows = 0
    $refresh = [int64]0
    $sawRow = $false
    $last = [int64]0
    foreach ($line in (($Text -replace "`r", '') -split "`n")) {
        $t = $line.Trim()
        if ($t -eq '') { continue }
        $parts = @($t -split '\s+')
        if (-not $sawRow -and $parts.Count -eq 1) {
            [int64] $period = 0
            if ([int64]::TryParse($parts[0], [ref] $period) -and $period -gt 0) {
                $refresh = $period
                continue
            }
        }
        if ($parts.Count -ne 3) { continue }
        $sawRow = $true
        [int64] $desired = 0; [int64] $actual = 0; [int64] $ready = 0
        if (-not [int64]::TryParse($parts[0], [ref] $desired) -or
            -not [int64]::TryParse($parts[1], [ref] $actual) -or
            -not [int64]::TryParse($parts[2], [ref] $ready)) {
            $invalidRows++
            continue
        }
        if ($actual -le 0 -or $actual -eq $max) { continue }
        if ($valid.Count -gt 0 -and $actual -lt $last) { $nonMonotonic = $true }
        $last = $actual
        [void] $valid.Add($actual)
    }
    $first = [int64]0
    $spanNs = [int64]0
    if ($valid.Count -gt 0) { $first = [int64] $valid[0] }
    if ($valid.Count -gt 1) { $spanNs = $last - $first }
    $fps = 0.0
    if ($valid.Count -ge 2 -and $spanNs -gt 0) {
        $fps = [math]::Round((($valid.Count - 1) * 1000000000.0) / $spanNs, 1)
    }
    return [pscustomobject]@{
        RefreshNs    = $refresh
        Frames       = $valid.Count
        FirstNs      = $first
        LastNs       = $last
        SpanSeconds  = [math]::Round($spanNs / 1000000000.0, 3)
        Fps          = $fps
        NonMonotonic = $nonMonotonic
        InvalidRows  = $invalidRows
    }
}

function Get-AppPackages {
    param([string] $LayerList)
    # "SurfaceView[com.app/com.app.Main]#0" -> com.app. SystemUI and the
    # wallpaper are not app windows, and counting them would let A2 pass with a
    # single app open.
    $seen = New-Object System.Collections.ArrayList
    foreach ($line in (($LayerList -replace "`r", '') -split "`n")) {
        if ($line -match '^SurfaceView\[([A-Za-z0-9_.]+)/') {
            $pkg = $Matches[1]
            if ($pkg -eq 'com.android.systemui') { continue }
            if (-not $seen.Contains($pkg)) { [void] $seen.Add($pkg) }
        }
    }
    return @($seen)
}

function Get-PropMap {
    param([string] $Text)
    # `getprop` with no arguments prints "[name]: [value]" for every property.
    $map = @{}
    foreach ($line in (($Text -replace "`r", '') -split "`n")) {
        if ($line -match '^\[([^\]]+)\]:\s*\[(.*)\]$') { $map[$Matches[1]] = $Matches[2] }
    }
    return $map
}

# --- host CPU --------------------------------------------------------------
function Read-ProcStat {
    if ($env:OS -eq 'Windows_NT') {
        # Raw counters, not the "FormattedData" classes: the raw values are the
        # cumulative 100 ns clocks, so two reads around the scroll burst give the
        # usage of exactly that window instead of a rolling average.
        $rows = @{}
        foreach ($p in (Get-CimInstance Win32_PerfRawData_PerfOS_Processor -ErrorAction Stop)) {
            if ($p.Name -eq '_Total') { continue }
            $rows[$p.Name] = [pscustomobject]@{
                Busy  = [int64] $p.PercentProcessorTime
                Clock = [int64] $p.Timestamp_Sys100NS
            }
        }
        return $rows
    }
    $rows = @{}
    foreach ($line in (Get-Content -LiteralPath '/proc/stat')) {
        if ($line -notmatch '^cpu(\d+)\s+(.+)$') { continue }
        $core = $Matches[1]
        $fields = @($Matches[2].Trim() -split '\s+' | ForEach-Object { [int64] $_ })
        # user nice system idle iowait irq softirq steal; busy is the whole clock
        # minus idle (and iowait), which is the same quantity the counter reports.
        $idle = $fields[3] + $fields[4]
        $clock = [int64]0
        foreach ($f in $fields) { $clock += $f }
        $rows[$core] = [pscustomobject]@{ Busy = $clock - $idle; Clock = $clock }
    }
    return $rows
}

function Get-HostCpu {
    param([int] $SampleSeconds = 2, [scriptblock] $DuringSample = $null)
    # M3a A5 is host-side, so it is measured on the host. The sample window is
    # defined by the two reads, and -DuringSample runs inside it so "under scroll"
    # means the swipes happened while the counters were open.
    $before = Read-ProcStat
    if ($before.Count -eq 0) { throw 'no per-core counters were readable.' }
    $started = Get-Date
    if ($DuringSample) { & $DuringSample | Out-Null }
    $remaining = $SampleSeconds - ((Get-Date) - $started).TotalSeconds
    if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int] ($remaining * 1000)) }
    $after = Read-ProcStat

    $perCore = [ordered]@{}
    $sum = 0.0
    foreach ($core in @($before.Keys | Sort-Object)) {
        if (-not $after.ContainsKey($core)) { continue }
        $dBusy = $after[$core].Busy - $before[$core].Busy
        $dClock = $after[$core].Clock - $before[$core].Clock
        $usage = 0.0
        if ($dClock -gt 0) { $usage = [math]::Round(($dBusy * 100.0) / $dClock, 1) }
        $perCore[$core] = $usage
        $sum += $usage
    }
    if ($perCore.Count -eq 0) { throw 'no per-core CPU deltas were readable.' }
    $source = 'Win32_PerfRawData_PerfOS_Processor deltas'
    if ($env:OS -ne 'Windows_NT') { $source = '/proc/stat deltas' }
    return [pscustomobject]@{
        Source = $source
        Cores  = $perCore
        Total  = [math]::Round($sum / $perCore.Count, 1)
    }
}

function Format-Cpu($Cpu) {
    if ($null -eq $Cpu) { return '  <not measured>' }
    $lines = New-Object System.Collections.ArrayList
    [void] $lines.Add("# source: $($Cpu.Source)")
    [void] $lines.Add(('# average across cores: {0:N1}%' -f $Cpu.Total))
    foreach ($k in @($Cpu.Cores.Keys)) {
        [void] $lines.Add(('# {0}: {1:N1}%' -f $k, $Cpu.Cores[$k]))
    }
    return ($lines -join "`n")
}

# --- main ------------------------------------------------------------------
$artifacts = [ordered]@{
    'a1-boot-properties'  = Join-Path $EvidenceDir 'a1-boot-properties.txt'
    'a1-boot-log'         = Join-Path $EvidenceDir 'a1-boot-log.txt'
    'a1-surfaceflinger'   = Join-Path $EvidenceDir 'a1-surfaceflinger.txt'
    'a1-home'             = Join-Path $EvidenceDir 'a1-home.png'
    'a2-layers'           = Join-Path $EvidenceDir 'a2-layers.txt'
    'a2-windows'          = Join-Path $EvidenceDir 'a2-windows.png'
    'a2-recording'        = Join-Path $EvidenceDir 'a2-windows.mp4'
    'a3-latency'          = Join-Path $EvidenceDir 'a3-latency.txt'
    'a4-logcat'           = Join-Path $EvidenceDir 'a4-logcat.txt'
    'a5-host-cpu'         = Join-Path $EvidenceDir 'a5-host-cpu.txt'
    'manifest'            = Join-Path $EvidenceDir 'a1-a5-evidence.json'
}

Section 'Preconditions'
$adbExe = $null
$deviceState = ''
try {
    $adbExe = Resolve-AdbExecutable
    $adbVer = (Invoke-Adb -AdbExe $adbExe -Arguments @('version')).Text
    Ok "adb: $adbExe ($(($adbVer -split "`n")[0]))"
    $state = Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'get-state')
    $deviceState = $state.Text.Trim()
    if ($state.ExitCode -ne 0 -or $deviceState -ne 'device') {
        Fail "adb reports '$deviceState' for $Serial (exit $($state.ExitCode)); M3a evidence needs a running, booted guest."
    }
    else {
        Ok "device: $Serial ($deviceState)"
    }
}
catch {
    Fail $_.Exception.Message
}

$propNames = @('sys.boot_completed', 'ro.build.version.release', 'ro.build.version.sdk', 'ro.build.fingerprint', 'ro.product.model')
$propValues = @{}
$bootCompleted = ''
if ($script:Failures -eq 0) {
    # One getprop returns every property; asking for them one at a time is five
    # extra round trips to a guest whose adb bridge is the slow part of this tool.
    $all = Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'shell', 'getprop')
    if ($all.ExitCode -ne 0 -or -not $all.Text.Trim()) {
        Fail "getprop returned nothing (exit $($all.ExitCode)); the guest's property service is not answering."
    }
    else {
        $propValues = Get-PropMap $all.Text
        $bootCompleted = [string] $propValues['sys.boot_completed']
        if ($bootCompleted -eq '1') { Ok 'sys.boot_completed=1' }
        else { Fail "sys.boot_completed is '$bootCompleted', not '1'; the guest is not booted." }
    }
}
if ($script:Failures -gt 0) {
    Write-Host ''
    Write-Host '  Preconditions failed; nothing was captured and no evidence was written.' -ForegroundColor Red
    exit 2
}

if ($Check) {
    Section 'Preflight (-Check)'
    $list = Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'shell', 'dumpsys', 'SurfaceFlinger', '--list')
    if ($list.ExitCode -ne 0 -or -not $list.Text.Trim()) {
        Fail "the layer list is empty (exit $($list.ExitCode)); SurfaceFlinger is not answering."
    }
    else {
        $apps = @(Get-AppPackages $list.Text)
        Ok "layers: $(@(($list.Text -split "`n") | Where-Object { $_.Trim() }).Count) line(s), $($apps.Count) app package(s)"
        if ($apps.Count -gt 0) { Info ("apps: " + ($apps -join ', ')) }
        if (-not $Layer -and -not $App) {
            Warn 'neither -Layer nor -App is set, so A3 has no layer to measure yet.'
        }
    }
    Write-Host ''
    if ($script:Failures -gt 0) {
        Write-Host "  Preflight FAILED - $($script:Failures) problem(s). The report above is the evidence." -ForegroundColor Red
        exit 1
    }
    Write-Host '  Preflight OK - the device is online, booted and answering SurfaceFlinger.' -ForegroundColor Green
    exit 0
}

$existing = @(@($artifacts.Values) | Where-Object { Test-Path -LiteralPath $_ })
if (-not $Force -and $existing.Count -gt 0) {
    Write-Host ''
    Write-Host '  Evidence already exists; refusing to overwrite it:' -ForegroundColor Red
    $existing | ForEach-Object { Write-Host "    $_" }
    Write-Host '  Move it aside, or pass -Force to replace it deliberately.' -ForegroundColor Red
    exit 2
}
if (-not (Test-Path -LiteralPath $EvidenceDir)) {
    New-Item -ItemType Directory -Path $EvidenceDir -Force | Out-Null
}

# --- A1: stable home screen ------------------------------------------------
Section 'A1 boot state and home screen'
# The boot transcript is A1's "boot log": every buffer, as the guest wrote it.
$bootLog = Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'shell', 'logcat', '-b', 'all', '-d')
Write-EvidenceText -Path $artifacts['a1-boot-log'] -Text $bootLog.Text
if ($bootLog.ExitCode -ne 0 -or -not $bootLog.Text.Trim()) {
    Fail "the boot log is empty (exit $($bootLog.ExitCode)); A1 has no boot transcript."
}
else { Ok "boot transcript: $(@(($bootLog.Text -split "`n") | Where-Object { $_.Trim() }).Count) line(s)" }
$propLines = New-Object System.Collections.ArrayList
$props = [ordered]@{}
foreach ($name in $propNames) {
    $value = [string] $propValues[$name]
    $props[$name] = $value
    [void] $propLines.Add(('# {0}={1}' -f $name, $value))
}
Write-EvidenceText -Path $artifacts['a1-boot-properties'] -Text ($propLines -join "`n")
if ($props['sys.boot_completed'] -ne '1') {
    Fail "sys.boot_completed is '$($props['sys.boot_completed'])' during the capture; A1 has no stable home screen."
}

$sf = Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'shell', 'dumpsys', 'SurfaceFlinger')
Write-EvidenceText -Path $artifacts['a1-surfaceflinger'] -Text $sf.Text
$glesLine = ''
foreach ($line in ($sf.Text -split "`n")) {
    if ($line -match '^\s*GLES:\s*(.+)$') { $glesLine = $Matches[1].Trim(); break }
}
if ($sf.ExitCode -ne 0 -or -not $sf.Text.Trim()) {
    Fail "dumpsys SurfaceFlinger returned nothing (exit $($sf.ExitCode)); A1 has no compositor evidence."
}
elseif (-not $glesLine) {
    Fail 'the SurfaceFlinger dump has no GLES line, so the rendering path is unidentified.'
}
else {
    Info "GLES: $glesLine"
    if ($ExpectGlesVendor -and $glesLine -notmatch [regex]::Escape($ExpectGlesVendor)) {
        Fail "the GLES vendor is '$glesLine', not '$ExpectGlesVendor'; M3a proves guest mesa on virtio-gpu."
    }
    else { Ok "GLES vendor matches '$ExpectGlesVendor'" }
}

$capExit = Save-Screencap -AdbExe $adbExe -SerialArg $Serial -Path $artifacts['a1-home']
$png = Get-PngFacts $artifacts['a1-home']
$scanoutOk = $false
if ($png.IsPng) {
    $landscape = ($png.Width -eq $ExpectWidth -and $png.Height -eq $ExpectHeight)
    $portrait  = ($png.Width -eq $ExpectHeight -and $png.Height -eq $ExpectWidth)
    $scanoutOk = ($landscape -or $portrait)
}
if ($capExit -ne 0 -or -not $png.IsPng) {
    Fail "screencap did not produce a PNG ($($png.Size) byte(s), exit $capExit); A1 has no home screen."
}
elseif (-not $scanoutOk) {
    Fail "the screencap is $($png.Width)x$($png.Height), not $($ExpectWidth)x$($ExpectHeight) (either orientation)."
}
else {
    Ok "home screen: $($png.Width)x$($png.Height), $($png.Size) bytes"
}

# --- A2: two freeform windows ----------------------------------------------
Section 'A2 window inventory'
$list = Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'shell', 'dumpsys', 'SurfaceFlinger', '--list')
Write-EvidenceText -Path $artifacts['a2-layers'] -Text $list.Text
$appPackages = @()
if ($list.ExitCode -ne 0 -or -not $list.Text.Trim()) {
    Fail "the layer list is empty (exit $($list.ExitCode)); A2 cannot see any window."
}
else {
    $appPackages = @(Get-AppPackages $list.Text)
    Info ('app packages: ' + $(if ($appPackages.Count -gt 0) { $appPackages -join ', ' } else { '<none>' }))
    if ($appPackages.Count -lt $MinFreeformWindows) {
        Fail "$($appPackages.Count) distinct app layer(s) in the inventory, $MinFreeformWindows required; A2 needs two windows up at once."
    }
    else { Ok "$($appPackages.Count) distinct app layers composited" }
}
$capExit = Save-Screencap -AdbExe $adbExe -SerialArg $Serial -Path $artifacts['a2-windows']
$png2 = Get-PngFacts $artifacts['a2-windows']
if ($capExit -ne 0 -or -not $png2.IsPng) {
    Fail "the A2 screencap is not a PNG ($($png2.Size) byte(s), exit $capExit)."
}

# A2's proof is a recording, not a still: the two freeform windows have to be
# composited at the same time, and a video is what shows it.
$remoteRec = '/sdcard/m3a-a2.mp4'
$rec = Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'shell', 'screenrecord', '--time-limit', '10', '--bit-rate', '4000000', $remoteRec)
$recFacts = $null
if ($rec.ExitCode -ne 0) {
    Fail "screenrecord exited $($rec.ExitCode); A2 has no recording. $($rec.Text)"
}
else {
    $pull = Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'pull', $remoteRec, $artifacts['a2-recording'])
    if ($pull.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $artifacts['a2-recording'])) {
        Fail "the recording could not be pulled (exit $($pull.ExitCode)); A2 has no video."
    }
    else {
        $recFacts = Test-Mp4 $artifacts['a2-recording']
        if (-not $recFacts.IsMp4 -or $recFacts.Size -lt 1024) {
            Fail "the pulled recording is not an MP4 ($($recFacts.Size) byte(s)); A2 has no video evidence."
        }
        else { Ok "recording: $($recFacts.Size) bytes, published $($recFacts.Brand)" }
    }
    [void] (Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'shell', 'rm', '-f', $remoteRec))
}

# --- A3: 60 fps at 1080p while scrolling -----------------------------------
Section 'A3 scroll latency'
$chosenLayer = $Layer
if (-not $chosenLayer) {
    if (-not $App) {
        Fail 'A3 needs -Layer (or -App to select it); no layer was named, so no latency sample can exist.'
    }
    else {
        $appHits = @($appPackages | Where-Object { $_ -eq $App })
        if ($appHits.Count -eq 0) {
            $candidates = @(($list.Text -split "`n") | Where-Object { $_ -match [regex]::Escape($App) })
            Fail "-App '$App' is not in the layer inventory; A3 has no layer to measure. Candidate lines: $(if ($candidates.Count -gt 0) { $candidates -join ' | ' } else { '<none>' })"
        }
        else {
            $candidateLayers = @(($list.Text -split "`n") | Where-Object { $_ -match ('^SurfaceView\[' + [regex]::Escape($App) + '/') })
            if ($candidateLayers.Count -eq 1) {
                $chosenLayer = $candidateLayers[0].Trim()
                Ok "layer from -App: $chosenLayer"
            }
            else {
                Fail "-App '$App' matches $($candidateLayers.Count) layers; pass -Layer explicitly. Candidates: $($candidateLayers -join ' | ')"
            }
        }
    }
}

$centerX = [int] ($ExpectWidth / 2)
$centerY = [int] ($ExpectHeight / 2)
for ($i = 0; $i -lt $ScrollBurst; $i++) {
    [void] (Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'shell', 'input', 'swipe',
        ([string] ($centerX - 200)), ([string] $centerY), ([string] ($centerX + 200)), ([string] $centerY), '120'))
}
Info "scroll burst: $ScrollBurst swipe(s)"

$latencyText = ''
$latencyExit = 1
if ($chosenLayer) {
    $lat = Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'shell', 'dumpsys', 'SurfaceFlinger', '--latency', $chosenLayer)
    $latencyText = $lat.Text
    $latencyExit = $lat.ExitCode
    Write-EvidenceText -Path $artifacts['a3-latency'] -Text $latencyText
}
$stats = $null
if ($chosenLayer) {
    $stats = Get-LatencyStats -Text $latencyText
    Info ("latency: {0} frame(s), span {1}s, {2} fps, refresh {3} ns" -f $stats.Frames, $stats.SpanSeconds, $stats.Fps, $stats.RefreshNs)
    if ($latencyExit -ne 0) {
        Fail "dumpsys SurfaceFlinger --latency exited $latencyExit; no histogram was produced."
    }
    elseif ($stats.NonMonotonic) {
        Fail 'the latency sample is not monotonic; the timestamps are not one continuous series and the fps would be meaningless.'
    }
    elseif ($stats.Frames -lt $MinFrames) {
        Fail "$($stats.Frames) frame(s) in the sample, $MinFrames required; an idle screen is not a scrolling frame rate."
    }
    elseif ($stats.Fps -lt $MinFps) {
        Fail "measured $($stats.Fps) fps over $($stats.SpanSeconds)s, below the $MinFps fps gate."
    }
    else {
        Ok "measured $($stats.Fps) fps over $($stats.SpanSeconds)s ($($stats.Frames) frames)"
    }
}

# --- A4: 10-minute idle soak ----------------------------------------------
Section "A4 idle soak ($SoakMinutes min)"
$soakSeconds = [double] $SoakMinutes * 60.0
$pollSeconds = [math]::Max(1, [int] ($soakSeconds / 10))
$soakStart = Get-Date
$drops = 0
$polls = 0
while (((Get-Date) - $soakStart).TotalSeconds -lt $soakSeconds) {
    $s = Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'get-state')
    $polls++
    if ($s.ExitCode -ne 0 -or $s.Text.Trim() -ne 'device') { $drops++ }
    # Sleep only as long as the soak still needs: a fixed poll interval would make
    # a short soak (the test uses 0.02 min) overshoot its own deadline.
    $left = $soakSeconds - ((Get-Date) - $soakStart).TotalSeconds
    $nap = [math]::Min([double] $pollSeconds, $left)
    if ($nap -gt 0) { Start-Sleep -Milliseconds ([int] ($nap * 1000)) }
}
$soaked = [math]::Round(((Get-Date) - $soakStart).TotalSeconds, 1)
$logcat = Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'shell', 'logcat', '-d', '-v', 'brief')
$renderErrors = @(($logcat.Text -split "`n") | Where-Object {
    $_ -match 'EGL_BAD_[A-Z_]+' -or $_ -match '(?i)gralloc[^\n]{0,80}(fail|error)'
})
$logHeader = @(
    ('# soak: {0}s requested, {1}s observed, {2} poll(s), {3} device drop(s)' -f $soakSeconds, $soaked, $polls, $drops),
    ('# rendering errors: {0}' -f $renderErrors.Count)
)
Write-EvidenceText -Path $artifacts['a4-logcat'] -Text ((@($logHeader) + @($logcat.Text)) -join "`n")
Info "soak: $soaked s, $polls poll(s), $drops drop(s); rendering errors: $($renderErrors.Count)"
if ($soaked -lt $soakSeconds) {
    Fail "the soak ran $soaked s, short of the $soakSeconds s requested."
}
if ($drops -gt 0) {
    Fail "the device left adb $drops time(s) during the soak; the idle result is not continuous."
}
if ($renderErrors.Count -gt 0) {
    Fail "$($renderErrors.Count) rendering error line(s) in the soak logcat; A4 requires zero EGL_BAD_*/gralloc failures."
}
else { Ok 'zero EGL_BAD_*/gralloc failures in the soak logcat' }

# --- A5: host CPU headroom -------------------------------------------------
Section 'A5 host CPU'
$cpuIdle = $null
$cpuScroll = $null
try {
    $cpuIdle = Get-HostCpu -SampleSeconds 2
    Ok ("idle: {0:N1}% average across {1} core(s)" -f $cpuIdle.Total, $cpuIdle.Cores.Count)
}
catch { Fail "the idle CPU sample failed: $($_.Exception.Message)" }
try {
    $scrollSample = {
        for ($i = 0; $i -lt $ScrollBurst; $i++) {
            [void] (Invoke-Adb -AdbExe $adbExe -Arguments @('-s', $Serial, 'shell', 'input', 'swipe',
                ([string] ($centerX - 200)), ([string] $centerY), ([string] ($centerX + 200)), ([string] $centerY), '120'))
        }
    }
    $cpuScroll = Get-HostCpu -SampleSeconds 3 -DuringSample $scrollSample
    Ok ("scroll: {0:N1}% average across {1} core(s), sampled while {2} swipe(s) ran" -f $cpuScroll.Total, $cpuScroll.Cores.Count, $ScrollBurst)
}
catch { Fail "the scroll CPU sample failed: $($_.Exception.Message)" }
$cpuText = @(
    '# idle', (Format-Cpu $cpuIdle), '',
    '# during the scroll burst', (Format-Cpu $cpuScroll)
) -join "`n"
Write-EvidenceText -Path $artifacts['a5-host-cpu'] -Text $cpuText

# --- manifest --------------------------------------------------------------
Section 'Evidence manifest'
$result = 'pass'
$verdict = 'A1-A5 captured'
if ($script:Failures -gt 0) {
    $result = 'fail'
    $verdict = "$($script:Failures) check(s) failed; see findings"
}
$manifest = [ordered]@{
    schemaVersion = 1
    milestone     = 'M3a'
    criteria      = 'A1, A2, A3, A4, A5'
    capturedAtUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    host          = [ordered]@{
        os     = [System.Environment]::OSVersion.VersionString
        pwsh   = $PSVersionTable.PSVersion.ToString()
        adb    = $adbExe
    }
    guest         = [ordered]@{
        adbSerial      = $Serial
        adbState       = $deviceState
        properties     = $props
        gles           = $glesLine
        expectedGles   = $ExpectGlesVendor
        appPackages    = @($appPackages)
        scanout        = [ordered]@{ width = $png.Width; height = $png.Height; isPng = $png.IsPng }
    }
    scroll        = [ordered]@{
        layer   = $chosenLayer
        burst   = $ScrollBurst
        frames  = $(if ($stats) { $stats.Frames } else { 0 })
        span    = $(if ($stats) { $stats.SpanSeconds } else { 0 })
        fps     = $(if ($stats) { $stats.Fps } else { 0 })
        refresh = $(if ($stats) { $stats.RefreshNs } else { 0 })
        minFps  = $MinFps
    }
    soak          = [ordered]@{
        requestedSeconds = $soakSeconds
        observedSeconds  = $soaked
        polls            = $polls
        deviceDrops      = $drops
        renderErrors     = $renderErrors.Count
    }
    hostCpu       = [ordered]@{
        idle   = $(if ($cpuIdle) { $cpuIdle.Total } else { -1 })
        scroll = $(if ($cpuScroll) { $cpuScroll.Total } else { -1 })
    }
    artifacts     = [ordered]@{
        'a1-boot-log'        = Get-FileFacts $artifacts['a1-boot-log']
        'a1-boot-properties' = Get-FileFacts $artifacts['a1-boot-properties']
        'a1-surfaceflinger'  = Get-FileFacts $artifacts['a1-surfaceflinger']
        'a1-home'            = Get-FileFacts $artifacts['a1-home']
        'a2-layers'          = Get-FileFacts $artifacts['a2-layers']
        'a2-windows'         = Get-FileFacts $artifacts['a2-windows']
        'a2-recording'       = Get-FileFacts $artifacts['a2-recording']
        'a3-latency'         = Get-FileFacts $artifacts['a3-latency']
        'a4-logcat'          = Get-FileFacts $artifacts['a4-logcat']
        'a5-host-cpu'        = Get-FileFacts $artifacts['a5-host-cpu']
    }
    result        = $result
    verdict       = $verdict
    findings      = @($script:Findings)
}
Write-EvidenceText -Path $artifacts['manifest'] -Text ($manifest | ConvertTo-Json -Depth 8)
Ok "manifest: $($artifacts['manifest'])"

Write-Host ''
if ($script:Failures -gt 0) {
    Write-Host "  RESULT: FAIL - $($script:Failures) check(s) failed. The observed values are recorded; M3a is not satisfied." -ForegroundColor Red
    exit 1
}
Write-Host '  RESULT: PASS - A1-A5 captured. Record them in docs/M3-GRAPHICS-GATE.md section 1.' -ForegroundColor Green
exit 0
