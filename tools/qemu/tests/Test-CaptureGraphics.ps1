#Requires -Version 5.1
<#
.SYNOPSIS
    Regression suite for capture-graphics-evidence.ps1 (EmberbirdOS M3a).

.DESCRIPTION
    Exercises the A1-A5 evidence capture end to end with NO VM, NO guest and NO
    real adb. A stub adb answers getprop, screencap, dumpsys SurfaceFlinger
    (--list / --latency / full dump), logcat and input swipe, and STUB_STATE makes
    it lie in exactly one of the ways the gate cares about.

    It asserts what the evidence must guarantee:
      * a complete run writes the eleven artifacts (boot transcript, properties,
        SurfaceFlinger dump, home PNG, layer list, window PNG and MP4, latency,
        soak logcat, host CPU, manifest) with result pass;
      * the fps is derived from the latency timestamps, not from the refresh
        period or a constant: a 30 fps series is recorded as ~30 and fails;
      * a padded/shuffled/frame-starved series is a finding, not a number;
      * one app layer cannot satisfy A2, and a GLES vendor that is not mesa fails
        A1 with the observed string recorded;
      * a rendering error in the soak logcat fails A4, and a device that leaves
        adb mid-soak fails it with the drop counted;
      * existing evidence needs -Force; preconditions exit 2 and write nothing;
      * -Check answers without writing;
      * -App selects the layer, and an ambiguous or missing match lists the
        candidates instead of guessing.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Capture = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\capture-graphics-evidence.ps1')).Path
$script:PsHost = (Get-Process -Id $PID).Path
$script:OnWindows = ($env:OS -eq 'Windows_NT')
$script:Work = Join-Path ([System.IO.Path]::GetTempPath()) ("emberbird-graphics-tests-" + $PID)
if (Test-Path -LiteralPath $script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force }
New-Item -ItemType Directory -Path $script:Work -Force | Out-Null

$script:Pass = 0
$script:Fail = 0
$script:LastLog = $null
function Assert([string] $Label, [bool] $Ok, [string] $Detail = '') {
    if ($Ok) { $script:Pass++; $tag = 'PASS' } else { $script:Fail++; $tag = 'FAIL' }
    $color = if ($Ok) { 'Green' } else { 'Red' }
    Write-Host ('  {0} {1}{2}' -f $tag, $Label, $(if ($Detail) { "  ($Detail)" } else { '' })) -ForegroundColor $color
}
function Section([string] $t) {
    if ($script:LastLog -and (Test-Path -LiteralPath $script:LastLog)) {
        Write-Host '  --- capture log (tail) ---' -ForegroundColor Yellow
        Get-Content -LiteralPath $script:LastLog -Tail 20 | ForEach-Object { Write-Host "  | $_" }
    }
    Write-Host ''; Write-Host "== $t ==" -ForegroundColor Cyan
}

# --- fixtures --------------------------------------------------------------
# The 40x80 PNG from the M2 suite, embedded so no image tooling is needed. The
# suite runs the gate at 40x80 through -ExpectWidth/-ExpectHeight: the resolution
# is a parameter, and the dimensions still come from the captured bytes.
$pngBase64 = 'iVBORw0KGgoAAAANSUhEUgAAACgAAABQCAIAAADk7aCWAAAAIGNIUk0AAHomAACAhAAA+gAAAIDoAAB1MAAA6mAAADqYAAAXcJy6UTwAAAAGYktHRAD/AP8A/6C9p5MAAAAldEVYdGRhdGU6Y3JlYXRlADIwMjYtMTEtMjlUMDU6MzU6MzUrMDA6MDB7/C9nAAAAJXRFWHRkYXRlOm1vZGlmeQAyMDI2LTExLTI5VDA1OjM1OjM1KzAwOjAwCqGX2wAAACh0RVh0ZGF0ZTp0aW1lc3RhbXAAMjAyNi0xMS0yOVQwNTozNTozNSswMDowMF20tgQAAAA+SURBVGje7c1BAQAABASwI7noYvDYCqySyYU+WcVisVgsFovFYrFYLBaLxWKxWCwWi8VisVgsFovFYrH4bbzfEgEgRzX1tAAAAABJRU5ErkJggg=='
$pngSource = Join-Path $script:Work 'guest-screen.png'
[System.IO.File]::WriteAllBytes($pngSource, [System.Convert]::FromBase64String($pngBase64))

# One stub implementation, two platform shims: the capture resolves adb as an
# executable, so the shim is what -Adb points at.
$stubAdbPs = Join-Path $script:Work 'stub-adb.ps1'
@'
$a = $args
$state = if ($env:STUB_STATE) { $env:STUB_STATE } else { 'ok' }
$dir = if ($env:STUB_DIR) { $env:STUB_DIR } else { '.' }
$max = [int64]::MaxValue
function Out([string] $t) { [Console]::Out.Write($t + "`n") }
if ($a.Count -eq 0) { Out 'stub adb: no arguments'; exit 1 }
if ($a[0] -eq 'version') { Out 'Android Debug Bridge version 1.0.41 (stub)'; exit 0 }
if ($a[0] -ne '-s' -or $a.Count -lt 3) { Out "stub adb: unexpected $($a -join ' ')"; exit 1 }
$rest = @($a[2..($a.Count - 1)])

if ($rest[0] -eq 'get-state') {
    if ($state -eq 'offline') { Out 'error: device offline'; exit 1 }
    if ($state -eq 'drop') {
        $f = Join-Path $dir 'polls.txt'
        $n = 0
        if (Test-Path -LiteralPath $f) { $n = [int] (Get-Content -LiteralPath $f -Raw) }
        $n++
        Set-Content -LiteralPath $f -Value $n
        if ($n -ge 2) { Out 'error: device offline'; exit 1 }
    }
    Out 'device'; exit 0
}

if ($rest[0] -eq 'exec-out' -and $rest.Count -ge 2 -and $rest[1] -eq 'screencap') {
    if ($state -eq 'badpng') { Out 'not a png'; exit 0 }
    $bytes = [System.IO.File]::ReadAllBytes($env:PNG_FILE)
    $stdout = [Console]::OpenStandardOutput()
    $stdout.Write($bytes, 0, $bytes.Length)
    $stdout.Flush()
    exit 0
}

if ($rest[0] -eq 'pull') {
    if ($state -eq 'norecording') { Out 'adb: error: failed to stat remote object'; exit 1 }
    $header = [byte[]](0, 0, 0, 0x20, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6f, 0x6d)
    $all = New-Object byte[] 4096
    [Array]::Copy($header, $all, $header.Length)
    [System.IO.File]::WriteAllBytes($rest[2], $all)
    exit 0
}

if ($rest[0] -ne 'shell' -or $rest.Count -lt 2) { Out "stub adb: unexpected $($rest -join ' ')"; exit 1 }
$cmd = @($rest[1..($rest.Count - 1)])

if ($cmd[0] -eq 'getprop') {
    # Bare getprop dumps every property as "[name]: [value]"; the capture reads
    # the whole set in one call. Without this branch the stub answers exit 0 with
    # no output, which the gate reports as "property service is not answering".
    if ($cmd.Count -eq 1) {
        Out '[ro.build.version.release]: [13]'
        Out '[ro.build.version.sdk]: [33]'
        Out '[ro.build.fingerprint]: [BlissOS/arcadia-x86/x86_64:13/TQ3A.230805/eng:userdebug/test-keys]'
        Out '[ro.product.model]: [Emberbird x86_64]'
        Out ('[sys.boot_completed]: [' + $(if ($state -eq 'noboot') { '0' } else { '1' }) + ']')
        exit 0
    }
    $value = switch ($cmd[1]) {
        'sys.boot_completed'        { if ($state -eq 'noboot') { '0' } else { '1' } }
        'ro.build.version.release'  { '13' }
        'ro.build.version.sdk'      { '33' }
        'ro.build.fingerprint'      { 'BlissOS/arcadia-x86/x86_64:13/TQ3A.230805/eng:userdebug/test-keys' }
        'ro.product.model'          { 'Emberbird x86_64' }
        default                     { '' }
    }
    Out $value
    exit 0
}

if ($cmd[0] -eq 'input') { Out ''; exit 0 }
if ($cmd[0] -eq 'screenrecord') { Out ''; exit 0 }
if ($cmd[0] -eq 'rm') { Out ''; exit 0 }

if ($cmd[0] -eq 'logcat') {
    Out '01-01 00:00:01.000 I/ActivityManager(  900): Start proc com.example.one'
    if ($state -eq 'dirtylogcat') {
        Out '01-01 00:00:02.000 E/gralloc (  901): gralloc failed to allocate a 1920x1080 buffer'
        Out '01-01 00:00:02.100 E/EGL_emulation(  901): eglCreateContext: EGL_BAD_ATTRIBUTE'
    }
    exit 0
}

if ($cmd[0] -eq 'dumpsys' -and $cmd[1] -eq 'SurfaceFlinger') {
    if ($cmd.Count -eq 2) {
        if ($state -eq 'nosfl') { Out ''; exit 0 }
        if ($state -eq 'swiftshader') { Out 'GLES: Google SwiftShader, OpenGL ES 3.0 SwiftShader'; exit 0 }
        Out 'Display 0: 1920x1080'
        Out 'GLES: Mesa, Mesa Intel(R) UHD Graphics (virtio_gpu), OpenGL ES 3.2 Mesa 24.2.0'
        exit 0
    }
    if ($cmd[2] -eq '--list') {
        Out 'SurfaceView[com.example.one/com.example.one.MainActivity]#0'
        Out 'com.example.one/com.example.one.MainActivity#0'
        if ($state -eq 'onewindow') {
            Out 'StatusBar#0'
            exit 0
        }
        if ($state -eq 'ambiguous') {
            Out 'SurfaceView[com.example.one/com.example.one.SecondActivity]#0'
            Out 'StatusBar#0'
            exit 0
        }
        Out 'SurfaceView[com.example.two/com.example.two.MainActivity]#0'
        Out 'com.example.two/com.example.two.MainActivity#0'
        Out 'StatusBar#0'
        exit 0
    }
    if ($cmd[2] -eq '--latency') {
        if ($state -eq 'latencyshort') { Out 'error: no layer'; exit 1 }
        $fps = 60
        if ($state -eq 'lowfps') { $fps = 30 }
        $valid = 120
        if ($state -eq 'fewframes') { $valid = 5 }
        $step = [int64] (1000000000 / $fps)
        $t0 = [int64] 1700000000000000000
        $lines = New-Object System.Collections.ArrayList
        [void] $lines.Add('16666666')
        for ($i = 0; $i -lt 128; $i++) {
            if ($i -lt $valid) {
                $d = $t0 + ($i * $step)
                if ($state -eq 'nonmono' -and $i -eq 50) { $d = $t0 + (10 * $step) }
                [void] $lines.Add(('{0} {0} {1}' -f $d, ($d + 5000000)))
            }
            else { [void] $lines.Add(('{0} {0} {0}' -f $max)) }
        }
        Out ($lines -join "`n")
        exit 0
    }
}

Out "stub adb: unexpected $($cmd -join ' ')"; exit 1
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
    # A bash stub, not a shim around the PowerShell one: every adb call is a
    # process, and a pwsh start per call is ~1 s, which turns this suite into a
    # ten-minute job. Both stubs answer the same states; keep them in step.
    $stubAdb = Join-Path $script:Work 'adb'
    @'
#!/usr/bin/env bash
set -u
state="${STUB_STATE:-ok}"
dir="${STUB_DIR:-.}"
args=("$@")
[ ${#args[@]} -eq 0 ] && { echo "stub adb: no arguments"; exit 1; }
[ "${args[0]}" = version ] && { echo "Android Debug Bridge version 1.0.41 (stub)"; exit 0; }
if [ "${args[0]}" != "-s" ] || [ ${#args[@]} -lt 3 ]; then
  echo "stub adb: unexpected ${args[*]}"; exit 1
fi
rest=("${args[@]:2}")
case "${rest[0]}" in
  get-state)
    if [ "$state" = offline ]; then echo "error: device offline"; exit 1; fi
    if [ "$state" = drop ]; then
      f="$dir/polls.txt"; n=0
      [ -f "$f" ] && n=$(cat "$f")
      n=$((n+1)); printf '%s\n' "$n" > "$f"
      [ "$n" -ge 2 ] && { echo "error: device offline"; exit 1; }
    fi
    echo device; exit 0 ;;
  exec-out)
    [ "$state" = badpng ] && { echo "not a png"; exit 0; }
    cat "$PNG_FILE"; exit 0 ;;
  pull)
    if [ "$state" = norecording ]; then echo "adb: error: failed to stat remote object"; exit 1; fi
    { printf '\x00\x00\x00\x20ftypisom'; head -c 2048 /dev/zero; } > "${rest[2]}"
    exit 0 ;;
  shell) ;;
  *) echo "stub adb: unexpected ${rest[*]}"; exit 1 ;;
esac
cmd=("${rest[@]:1}")
case "${cmd[0]}" in
  getprop)
    if [ ${#cmd[@]} -eq 1 ]; then
      echo "[ro.build.version.release]: [13]"
      echo "[ro.build.version.sdk]: [33]"
      echo "[ro.build.fingerprint]: [BlissOS/arcadia-x86/x86_64:13/TQ3A.230805/eng:userdebug/test-keys]"
      echo "[ro.product.model]: [Emberbird x86_64]"
      if [ "$state" = noboot ]; then echo "[sys.boot_completed]: [0]"; else echo "[sys.boot_completed]: [1]"; fi
      exit 0
    fi
    case "${cmd[1]}" in
      sys.boot_completed) if [ "$state" = noboot ]; then echo 0; else echo 1; fi ;;
      ro.build.version.release) echo 13 ;;
      ro.build.version.sdk) echo 33 ;;
      ro.build.fingerprint) echo "BlissOS/arcadia-x86/x86_64:13/TQ3A.230805/eng:userdebug/test-keys" ;;
      ro.product.model) echo "Emberbird x86_64" ;;
    esac
    exit 0 ;;
  input) exit 0 ;;
  screenrecord) exit 0 ;;
  rm) exit 0 ;;
  logcat)
    echo "01-01 00:00:01.000 I/ActivityManager(  900): Start proc com.example.one"
    if [ "$state" = dirtylogcat ]; then
      echo "01-01 00:00:02.000 E/gralloc (  901): gralloc failed to allocate a 1920x1080 buffer"
      echo "01-01 00:00:02.100 E/EGL_emulation(  901): eglCreateContext: EGL_BAD_ATTRIBUTE"
    fi
    exit 0 ;;
  dumpsys)
    if [ "${cmd[1]:-}" != "SurfaceFlinger" ]; then echo "stub adb: unexpected ${cmd[*]}"; exit 1; fi
    if [ ${#cmd[@]} -eq 2 ]; then
      [ "$state" = nosfl ] && exit 0
      if [ "$state" = swiftshader ]; then
        echo "GLES: Google SwiftShader, OpenGL ES 3.0 SwiftShader"; exit 0
      fi
      echo "Display 0: 1920x1080"
      echo "GLES: Mesa, Mesa Intel(R) UHD Graphics (virtio_gpu), OpenGL ES 3.2 Mesa 24.2.0"
      exit 0
    fi
    case "${cmd[2]}" in
      --list)
        echo "SurfaceView[com.example.one/com.example.one.MainActivity]#0"
        echo "com.example.one/com.example.one.MainActivity#0"
        if [ "$state" = onewindow ]; then echo "StatusBar#0"; exit 0; fi
        if [ "$state" = ambiguous ]; then
          echo "SurfaceView[com.example.one/com.example.one.SecondActivity]#0"
          echo "StatusBar#0"; exit 0
        fi
        echo "SurfaceView[com.example.two/com.example.two.MainActivity]#0"
        echo "com.example.two/com.example.two.MainActivity#0"
        echo "StatusBar#0"; exit 0 ;;
      --latency)
        if [ "$state" = latencyshort ]; then echo "error: no layer"; exit 1; fi
        fps=60; [ "$state" = lowfps ] && fps=30
        valid=120; [ "$state" = fewframes ] && valid=5
        step=$((1000000000 / fps))
        t0=1700000000000000000
        max=9223372036854775807
        echo 16666666
        for ((i = 0; i < 128; i++)); do
          if [ "$i" -lt "$valid" ]; then
            d=$((t0 + i * step))
            if [ "$state" = nonmono ] && [ "$i" -eq 50 ]; then d=$((t0 + 10 * step)); fi
            echo "$d $d $((d + 5000000))"
          else
            echo "$max $max $max"
          fi
        done
        exit 0 ;;
    esac ;;
esac
echo "stub adb: unexpected ${cmd[*]}"; exit 1
'@ | Set-Content -LiteralPath $stubAdb -Encoding ASCII
    & chmod +x $stubAdb
}

$env:PSHOST = $script:PsHost
$env:PNG_FILE = $pngSource
$env:STUB_DIR = $script:Work

# --- helpers ---------------------------------------------------------------
function Reset-StubState([string] $State = 'ok') {
    if (Test-Path -LiteralPath (Join-Path $script:Work 'polls.txt')) {
        Remove-Item -LiteralPath (Join-Path $script:Work 'polls.txt') -Force
    }
    if ($State -eq 'ok') { Remove-Item Env:STUB_STATE -ErrorAction SilentlyContinue }
    else { $env:STUB_STATE = $State }
}
function New-EvidenceDir([string] $Name) {
    $dir = Join-Path $script:Work $Name
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    return $dir
}
function Invoke-Capture {
    param([string] $Dir, [string[]] $Extra = @(), [string] $LogName = 'capture.log', [switch] $NoLayer)
    $log = Join-Path $script:Work $LogName
    $base = @('-Adb', $stubAdb, '-EvidenceDir', $Dir)
    if ($Extra -notcontains '-ExpectWidth') { $base += @('-ExpectWidth', '40') }
    if ($Extra -notcontains '-ExpectHeight') { $base += @('-ExpectHeight', '80') }
    if ($Extra -notcontains '-SoakMinutes') { $base += @('-SoakMinutes', '0.02') }
    if ($Extra -notcontains '-ScrollBurst') { $base += @('-ScrollBurst', '1') }
    # A3 needs a layer. Default to the first app so a case only has to opt out
    # (-NoLayer) or name a different one; a duplicate -App would not bind.
    $named = ($Extra -contains '-App') -or ($Extra -contains '-Layer') -or ($Extra -contains '-Check')
    if (-not $named -and -not $NoLayer) { $base += @('-App', 'com.example.one') }
    & $script:PsHost -NoProfile -ExecutionPolicy Bypass -File $script:Capture '127.0.0.1:58526' @base @Extra *> $log
    $code = $LASTEXITCODE
    $script:LastLog = $log
    $text = ''
    if (Test-Path -LiteralPath $log) { $text = (Get-Content -LiteralPath $log -Raw) }
    return [pscustomobject]@{ ExitCode = $code; Text = $text }
}
function Get-Manifest([string] $Dir) {
    $path = Join-Path $Dir 'a1-a5-evidence.json'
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

$script:LastLog = $null
try {
    # --- 1. preflight ------------------------------------------------------
    Section 'Preflight (-Check)'
    Reset-StubState
    $dir = New-EvidenceDir 'ev-preflight'
    $r = Invoke-Capture -Dir $dir -Extra @('-Check') -LogName 'preflight.log'
    Assert '-Check exits 0 when the device is online and booted' ($r.ExitCode -eq 0) "exit $($r.ExitCode)"
    Assert '-Check lists the app packages it found' ($r.Text -match 'com\.example\.one' -and $r.Text -match '2 app package')
    Assert '-Check writes no evidence' ((@(Get-ArtifactNames $dir)).Count -eq 0)

    Section 'Preflight with the device offline'
    Reset-StubState 'offline'
    $dir = New-EvidenceDir 'ev-offline'
    $r = Invoke-Capture -Dir $dir -Extra @('-Check') -LogName 'offline.log'
    Assert 'an offline device is refused with exit 2' ($r.ExitCode -eq 2) "exit $($r.ExitCode)"
    Assert 'it names the state adb reported' ($r.Text -match "adb reports 'error: device offline'")
    Assert 'nothing is written when the device is offline' ((@(Get-ArtifactNames $dir)).Count -eq 0)

    Section 'Preflight with a guest that did not boot'
    Reset-StubState 'noboot'
    $dir = New-EvidenceDir 'ev-noboot'
    $r = Invoke-Capture -Dir $dir -LogName 'noboot.log'
    Assert 'sys.boot_completed=0 is refused with exit 2' ($r.ExitCode -eq 2) "exit $($r.ExitCode)"
    Assert 'it records the observed boot value' ($r.Text -match "sys\.boot_completed is '0'")
    Assert 'nothing is written for an unbooted guest' ((@(Get-ArtifactNames $dir)).Count -eq 0)

    # --- 2. happy path -----------------------------------------------------
    Section 'Full capture (A1-A5)'
    Reset-StubState
    $dir = New-EvidenceDir 'ev-happy'
    $r = Invoke-Capture -Dir $dir -Extra @('-App', 'com.example.one') -LogName 'happy.log'
    Assert 'a complete run exits 0' ($r.ExitCode -eq 0) "exit $($r.ExitCode)"
    $names = Get-ArtifactNames $dir
    $expected = @('a1-a5-evidence.json', 'a1-boot-log.txt', 'a1-boot-properties.txt', 'a1-home.png',
                  'a1-surfaceflinger.txt', 'a2-layers.txt', 'a2-windows.mp4', 'a2-windows.png',
                  'a3-latency.txt', 'a4-logcat.txt', 'a5-host-cpu.txt')
    $missing = @($expected | Where-Object { $names -notcontains $_ })
    Assert 'all eleven artifacts are written' ($missing.Count -eq 0) ($missing -join ', ')

    $m = Get-Manifest $dir
    Assert 'the manifest reports result pass' ($null -ne $m -and $m.result -eq 'pass')
    Assert 'the manifest records the guest and its glES vendor' `
        ($null -ne $m -and $m.guest.gles -match '^Mesa' -and $m.guest.adbSerial -eq '127.0.0.1:58526')
    Assert 'the screenshot is byte-identical to the guest screencap' `
        ($null -ne $m -and (Get-FileSha (Join-Path $dir 'a1-home.png')) -eq (Get-FileSha $pngSource))
    Assert 'the IHDR dimensions are parsed from those bytes (40x80)' `
        ($null -ne $m -and $m.guest.scanout.width -eq 40 -and $m.guest.scanout.height -eq 80)
    Assert 'the fps comes from the latency timestamps (60 fps series)' `
        ($null -ne $m -and $m.scroll.frames -eq 120 -and [math]::Abs($m.scroll.fps - 60.0) -lt 0.5) `
        $(if ($m) { "fps $($m.scroll.fps), frames $($m.scroll.frames)" } else { 'no manifest' })
    Assert 'the span is the measured window, not the refresh period' `
        ($null -ne $m -and [math]::Abs($m.scroll.span - 1.983) -lt 0.01) `
        $(if ($m) { "span $($m.scroll.span)" } else { '' })
    Assert 'two app layers satisfy A2' ($null -ne $m -and (@($m.guest.appPackages)).Count -eq 2)
    Assert 'the soak observed is recorded with zero drops and zero rendering errors' `
        ($null -ne $m -and $m.soak.deviceDrops -eq 0 -and $m.soak.renderErrors -eq 0 -and $m.soak.observedSeconds -ge 1.0)
    Assert 'the host CPU was measured for idle and scroll' `
        ($null -ne $m -and $m.hostCpu.idle -ge 0 -and $m.hostCpu.scroll -ge 0) `
        $(if ($m) { "idle $($m.hostCpu.idle), scroll $($m.hostCpu.scroll)" } else { '' })
    Assert 'the scroll sample ran the swipes inside its window' ($r.Text -match 'sampled while 1 swipe\(s\) ran')
    Assert 'the artifacts are hashed in the manifest' `
        ($null -ne $m -and $null -ne $m.artifacts.'a3-latency' -and
         $m.artifacts.'a3-latency'.sha256 -eq (Get-FileSha (Join-Path $dir 'a3-latency.txt')))
    $mp4 = [System.IO.File]::ReadAllBytes((Join-Path $dir 'a2-windows.mp4'))
    Assert 'the A2 recording is an MP4, not an empty pull' `
        ($mp4.Length -ge 1024 -and [System.Text.Encoding]::ASCII.GetString($mp4, 4, 4) -eq 'ftyp') `
        "size $($mp4.Length)"
    Assert 'the A2 recording is hashed too' `
        ($null -ne $m -and $m.artifacts.'a2-recording'.sha256 -eq (Get-FileSha (Join-Path $dir 'a2-windows.mp4')))
    Assert 'the A1 boot transcript is captured' `
        ((Get-Item -LiteralPath (Join-Path $dir 'a1-boot-log.txt')).Length -gt 0)

    # --- 3. evidence is not silently replaced ------------------------------
    Section 'Overwrite protection'
    $r = Invoke-Capture -Dir $dir -LogName 'overwrite.log'
    Assert 'a second run without -Force exits 2' ($r.ExitCode -eq 2) "exit $($r.ExitCode)"
    Assert 'it refuses to overwrite the earlier evidence' ($r.Text -match 'refusing to overwrite')
    $r = Invoke-Capture -Dir $dir -Extra @('-Force') -LogName 'force.log'
    Assert 'a run with -Force replaces it' ($r.ExitCode -eq 0) "exit $($r.ExitCode)"

    # --- 4. A3: the number is measured, and a bad series is a finding -------
    Section 'A3 low frame rate'
    Reset-StubState 'lowfps'
    $dir = New-EvidenceDir 'ev-lowfps'
    $r = Invoke-Capture -Dir $dir -LogName 'lowfps.log'
    $m = Get-Manifest $dir
    Assert '30 fps fails the gate with exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'the measured fps is recorded as ~30' `
        ($null -ne $m -and $m.result -eq 'fail' -and [math]::Abs($m.scroll.fps - 30.0) -lt 0.5) `
        $(if ($m) { "fps $($m.scroll.fps)" } else { '' })
    Assert 'the finding quotes the measured value and the gate' `
        ($r.Text -match 'measured 30 fps .* below the 55 fps gate')

    Section 'A3 non-monotonic timestamps'
    Reset-StubState 'nonmono'
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-nonmono') -LogName 'nonmono.log'
    Assert 'a shuffled series fails with exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'it says the series is not one continuous sample' ($r.Text -match 'not monotonic')

    Section 'A3 frame-starved sample'
    Reset-StubState 'fewframes'
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-fewframes') -LogName 'fewframes.log'
    Assert 'five frames fail with exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'it requires the minimum frame count' ($r.Text -match '5 frame\(s\) in the sample, 30 required')

    Section 'A3 latency dump that fails'
    Reset-StubState 'latencyshort'
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-latencyshort') -LogName 'latencyshort.log'
    Assert 'a failed --latency exits 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'the exit code of the dump is in the finding' ($r.Text -match '--latency exited 1')

    # --- 5. A2 / A1 / A4 failures -----------------------------------------
    Section 'A2 single window'
    Reset-StubState 'onewindow'
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-onewindow') -LogName 'onewindow.log'
    Assert 'one app layer fails with exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'it counts the layers it found' ($r.Text -match '1 distinct app layer\(s\) in the inventory, 2 required')

    Section 'A2 recording that cannot be pulled'
    Reset-StubState 'norecording'
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-norec') -LogName 'norec.log'
    Assert 'a failed pull fails with exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'it says the recording could not be pulled' ($r.Text -match 'the recording could not be pulled')

    Section 'A1 GLES vendor that is not mesa'
    Reset-StubState 'swiftshader'
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-swiftshader') -LogName 'swiftshader.log'
    Assert 'SwiftShader fails with exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'the observed vendor is recorded in the finding' ($r.Text -match "GLES vendor is 'Google SwiftShader")

    Section 'A1 empty SurfaceFlinger dump'
    Reset-StubState 'nosfl'
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-nosfl') -LogName 'nosfl.log'
    Assert 'an empty dump fails with exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'it says the compositor gave no evidence' ($r.Text -match 'returned nothing')

    Section 'A4 rendering errors in the soak'
    Reset-StubState 'dirtylogcat'
    $dir = New-EvidenceDir 'ev-dirty'
    $r = Invoke-Capture -Dir $dir -LogName 'dirty.log'
    $m = Get-Manifest $dir
    Assert 'an EGL_BAD_/gralloc line fails with exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'the count of rendering errors is recorded' ($null -ne $m -and $m.soak.renderErrors -eq 2) `
        $(if ($m) { "errors $($m.soak.renderErrors)" } else { '' })
    Assert 'the matched lines are kept in the logcat artifact' `
        ((Get-Content -LiteralPath (Join-Path $dir 'a4-logcat.txt') -Raw) -match 'EGL_BAD_ATTRIBUTE')

    Section 'A4 device drops during the soak'
    Reset-StubState 'drop'
    $dir = New-EvidenceDir 'ev-drop'
    $r = Invoke-Capture -Dir $dir -LogName 'drop.log'
    $m = Get-Manifest $dir
    Assert 'a device that leaves adb fails with exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'it counts the drops and records them' `
        ($null -ne $m -and $m.soak.deviceDrops -ge 1 -and $r.Text -match 'left adb \d+ time\(s\) during the soak') `
        $(if ($m) { "drops $($m.soak.deviceDrops)" } else { 'no manifest' })

    Section 'A1 screencap that is not a PNG'
    Reset-StubState 'badpng'
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-badpng') -LogName 'badpng.log'
    Assert 'a non-PNG screencap fails with exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'it says no PNG was produced' ($r.Text -match 'did not produce a PNG')

    Section 'A1 resolution mismatch'
    Reset-StubState
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-resolution') -Extra @('-ExpectWidth', '100') -LogName 'resolution.log'
    Assert 'a 40x80 capture fails a 100x80 gate' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'it quotes both dimensions' ($r.Text -match '40x80, not 100x80')

    Section 'A1 transposed portrait capture'
    Reset-StubState
    $dir = New-EvidenceDir 'ev-portrait'
    $r = Invoke-Capture -Dir $dir -Extra @('-ExpectWidth', '80', '-ExpectHeight', '40') -LogName 'portrait.log'
    Assert '1080x1920 satisfies a 1920x1080 scanout' ($r.ExitCode -eq 0) "exit $($r.ExitCode)"

    # --- 6. layer selection ------------------------------------------------
    Section 'Layer selection with -App'
    Reset-StubState
    $dir = New-EvidenceDir 'ev-app'
    $r = Invoke-Capture -Dir $dir -Extra @('-App', 'com.example.one') -LogName 'app.log'
    $m = Get-Manifest $dir
    Assert '-App finds the single matching layer and passes' ($r.ExitCode -eq 0) "exit $($r.ExitCode)"
    Assert 'the manifest names the layer it measured' `
        ($null -ne $m -and $m.scroll.layer -eq 'SurfaceView[com.example.one/com.example.one.MainActivity]#0')

    Section 'Layer selection with an ambiguous -App'
    Reset-StubState 'ambiguous'
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-ambiguous') -LogName 'ambiguous.log'
    Assert 'two matching layers fail instead of guessing' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'it lists the candidates' ($r.Text -match 'pass -Layer explicitly' -and $r.Text -match 'SecondActivity')

    Section 'Layer selection with an -App that is not installed'
    Reset-StubState 'onewindow'
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-noapp') -Extra @('-App', 'com.example.two') -LogName 'noapp.log'
    Assert 'a missing package fails with exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'it says the package is not in the inventory' ($r.Text -match "not in the layer inventory")

    Section 'No layer and no -App'
    Reset-StubState
    $r = Invoke-Capture -Dir (New-EvidenceDir 'ev-nolayer') -NoLayer -LogName 'nolayer.log'
    Assert 'A3 without a layer fails with exit 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert 'it asks for -Layer or -App' ($r.Text -match 'needs -Layer \(or -App')

    # --- 7. stub parity ----------------------------------------------------
    # Linux drives the bash stub and Windows drives the PowerShell one, so a
    # branch added to only one of them is green here and fails the Windows job.
    # That is how the missing bare-getprop branch shipped: the capture reads all
    # properties in one getprop, the PS stub answered exit 0 with no output, and
    # every Windows case failed on "the property service is not answering".
    # These cases run the PowerShell stub directly, on any platform.
    Section 'PowerShell stub answers the capture like the bash stub'
    Reset-StubState
    $psOut = (& $script:PsHost -NoProfile -ExecutionPolicy Bypass -File $stubAdbPs '-s' '127.0.0.1:58526' 'shell' 'getprop' 2>&1) -join "`n"
    $propLines = @($psOut -split "`n" | Where-Object { $_ -match '^\[[^\]]+\]:\s*\[.*\]$' })
    Assert 'bare getprop prints one [name]: [value] line per property' ($propLines.Count -eq 5) "$($propLines.Count) line(s)"
    Assert 'bare getprop reports a booted guest' ($psOut -match '\[sys.boot_completed\]: \[1\]')
    Reset-StubState 'noboot'
    $psOut = (& $script:PsHost -NoProfile -ExecutionPolicy Bypass -File $stubAdbPs '-s' '127.0.0.1:58526' 'shell' 'getprop' 2>&1) -join "`n"
    Assert 'bare getprop reports an unbooted guest as 0' ($psOut -match '\[sys.boot_completed\]: \[0\]')
    Reset-StubState
    $psOut = (& $script:PsHost -NoProfile -ExecutionPolicy Bypass -File $stubAdbPs '-s' '127.0.0.1:58526' 'shell' 'getprop' 'ro.build.version.sdk' 2>&1) -join "`n"
    Assert 'a single-property getprop still answers' ($psOut.Trim() -eq '33') $psOut.Trim()

    # The two verbs the -Check preflight and the A3 measurement depend on, so the
    # parity covers more than one branch of the stub.
    $list = (& $script:PsHost -NoProfile -ExecutionPolicy Bypass -File $stubAdbPs '-s' '127.0.0.1:58526' 'shell' 'dumpsys' 'SurfaceFlinger' '--list' 2>&1) -join "`n"
    $apps = @($list -split "`n" | ForEach-Object { if ($_ -match '^SurfaceView\[([A-Za-z0-9_.]+)/') { $Matches[1] } } | Sort-Object -Unique)
    Assert 'the layer list names the two app packages -Check reports' ($apps.Count -eq 2) ($apps -join ',')
    $lat = (& $script:PsHost -NoProfile -ExecutionPolicy Bypass -File $stubAdbPs '-s' '127.0.0.1:58526' 'shell' 'dumpsys' 'SurfaceFlinger' '--latency' 2>&1) -join "`n"
    Assert 'the latency dump starts with a refresh period' ((@($lat -split "`n")[0].Trim()) -match '^\d{5,}$') (@($lat -split "`n")[0])
}
finally {
    if (Test-Path -LiteralPath $script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
    foreach ($v in 'STUB_STATE', 'STUB_DIR', 'PNG_FILE', 'PSHOST') {
        Remove-Item ("Env:" + $v) -ErrorAction SilentlyContinue
    }
}

Write-Host ''
if ($script:Fail -gt 0) {
    Write-Host "RESULT: FAIL - $($script:Fail) of $($script:Pass + $script:Fail) assertions failed." -ForegroundColor Red
    exit 1
}
Write-Host "RESULT: PASS - $($script:Pass) assertions." -ForegroundColor Green
exit 0
