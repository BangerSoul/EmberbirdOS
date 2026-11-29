#!/usr/bin/env python3
"""Static checks for the PowerShell tooling -- what can be proven WITHOUT a PowerShell runtime.

WHY THIS EXISTS
    Neither this sandbox nor a Linux CI runner ships ``pwsh``/``powershell``, so
    nothing about ``tools/qemu/launch-emberbird.ps1`` or ``provision-host.ps1``
    could be verified locally: the only feedback was a ``windows-latest`` job
    minutes later. That is a bad loop to make a small edit in, and it is how a
    mangled brace or a stray locale byte reaches CI at all.

    These are the checks that are decidable from the source text alone:

      * pure ASCII. The launcher suite asserts this on Windows; catching it here
        means a locale-dependent byte never leaves the machine (and
        provision-host.ps1's report is committed as evidence text).
      * balanced ``()``/``{}``/``[]``, with PowerShell's string and comment forms
        excluded from the count: single- and double-quoted strings (including the
        doubled-quote and backtick escapes), ``#`` line comments, ``<# #>`` block
        comments, and ``@' '@`` / ``@" "@`` here-strings. This is not a parser - it
        is a delimiter-pairing check that catches what a bad text edit actually
        produces, and it self-tests against a real file with one brace deleted so
        that a green run means something.
      * no dangling references to symbols removed during refactoring (the launcher
        suite's own static assertion, checked here too).
      * the launcher's WHPX probe stays behind the ``-DryRun`` guard, so the
        fast path cannot silently regress into a multi-second component-store
        query again.

    What this CANNOT do is parse or execute the scripts. A green run here means
    "obviously not broken", not "runs" - that stays the Windows job's purpose.

Usage::  python tools/checks/check-powershell-static.py     # exits 0 on success
"""

from __future__ import annotations

import os
import re
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))

LAUNCHER = os.path.join(REPO, "tools", "qemu", "launch-emberbird.ps1")
PROVISIONER = os.path.join(REPO, "tools", "qemu", "provision-host.ps1")
LAUNCHER_SUITE = os.path.join(REPO, "tools", "qemu", "tests", "Test-Launcher.ps1")
CAPTURE = os.path.join(REPO, "tools", "qemu", "capture-boot-evidence.ps1")
CAPTURE_SUITE = os.path.join(REPO, "tools", "qemu", "tests", "Test-CaptureEvidence.ps1")
GRAPHICS = os.path.join(REPO, "tools", "qemu", "capture-graphics-evidence.ps1")
GRAPHICS_SUITE = os.path.join(REPO, "tools", "qemu", "tests", "Test-CaptureGraphics.ps1")

PS_FILES = (
    ("launch-emberbird.ps1", LAUNCHER),
    ("provision-host.ps1", PROVISIONER),
    ("Test-Launcher.ps1", LAUNCHER_SUITE),
    ("capture-boot-evidence.ps1", CAPTURE),
    ("Test-CaptureEvidence.ps1", CAPTURE_SUITE),
    ("capture-graphics-evidence.ps1", GRAPHICS),
    ("Test-CaptureGraphics.ps1", GRAPHICS_SUITE),
)

#: Symbols deleted during earlier refactoring of the launcher. The Windows suite
#: greps for these; a stale reference survives a delimiter check, so it is checked
#: here rather than waiting for a second CI round trip.
DANGLING_SYMBOLS = ("Resolve-OvmfFile", "__OVMF_RESOLVE_PAIR__")

CLOSER = {")": "(", "]": "[", "}": "{"}

PASSED: list[str] = []
FAILED: list[str] = []


def check(name: str, condition: bool, detail: str = "") -> None:
    if condition:
        PASSED.append(name)
        print("  [PASS] %s" % name)
    else:
        FAILED.append(name)
        print("  [FAIL] %s%s" % (name, ("  <- " + detail) if detail else ""))


def read(path: str) -> str:
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def scan_delimiters(src: str) -> list[str]:
    """Return a message for every unbalanced or mismatched delimiter in ``src``.

    Scans once, atomically skipping the regions where PowerShell does not treat
    these characters structurally. Skipping strings whole is what makes this
    usable at all: ``"${DataDiskSizeGB}G"`` and ``'[\\s,=]'`` are full of
    delimiters that are not delimiters.
    """
    problems: list[str] = []
    stack: list[tuple[str, int]] = []
    i, line, n = 0, 1, len(src)

    while i < n:
        ch = src[i]

        if ch == "\n":
            line += 1
            i += 1
            continue

        # <# ... #> and # to end-of-line must be handled BEFORE quotes: a comment
        # may contain an apostrophe ("doesn't"), and quotes are consumed whole, so
        # a '#' inside a string is never reached anyway.
        if src.startswith("<#", i):
            end = src.find("#>", i + 2)
            if end == -1:
                problems.append("line %d: unclosed <# block comment" % line)
                break
            line += src.count("\n", i, end + 2)
            i = end + 2
            continue

        if ch == "#":
            end = src.find("\n", i)
            i = n if end == -1 else end
            continue

        # @' ... '@ and @" ... "@ -- the terminator is the REVERSED delimiter
        # (not a doubled one), and it must start a line.
        if ch == "@" and i + 1 < n and src[i + 1] in "\"'":
            terminator = src[i + 1] + "@"
            start_line = line
            end = src.find("\n", i)
            if end == -1:
                problems.append("line %d: here-string opener with no body" % start_line)
                break
            line += src.count("\n", i, end + 1)
            i = end + 1
            closed = False
            while i < n:
                if src.startswith(terminator, i) and (i == 0 or src[i - 1] == "\n"):
                    i += 2
                    closed = True
                    break
                end = src.find("\n", i)
                if end == -1:
                    i = n
                    break
                line += src.count("\n", i, end + 1)
                i = end + 1
            if not closed:
                problems.append("line %d: unterminated here-string %s" % (start_line, terminator))
            continue

        if ch in "\"'":
            quote = ch
            start_line = line
            i += 1
            closed = False
            while i < n:
                c = src[i]
                if c == "`":  # backtick escape (also escapes newlines)
                    i += 2
                    continue
                if c == "\n":
                    line += 1
                    i += 1
                    continue
                if c == quote:
                    if i + 1 < n and src[i + 1] == quote:  # doubled-quote escape
                        i += 2
                        continue
                    i += 1
                    closed = True
                    break
                i += 1
            if not closed:
                problems.append(
                    "line %d: unterminated %s string"
                    % (start_line, "single-quoted" if quote == "'" else "double-quoted")
                )
            continue

        if ch in "([{":
            stack.append((ch, line))
            i += 1
            continue

        if ch in ")]}":
            if not stack:
                problems.append("line %d: closing '%s' with nothing open" % (line, ch))
            else:
                opener, opener_line = stack.pop()
                if opener != CLOSER[ch]:
                    problems.append(
                        "line %d: '%s' closes '%s' opened on line %d"
                        % (line, ch, opener, opener_line)
                    )
            i += 1
            continue

        i += 1

    for opener, opener_line in stack:
        problems.append("line %d: '%s' is never closed" % (opener_line, opener))
    return problems


# ------------------------------------------------------------------------ cases --
SCANNER_CASES = (
    ("balanced delimiters", "$a = @{ x = 1 }\n", 0),
    ("unclosed block", "if ($x) {\n  $y = 1\n", 1),
    ("stray closer", "}\n", 1),
    ("mismatched pair", "foo( ]\n", 1),
    ("brace inside a single-quoted string", "$a = '}('\n", 0),
    ("brace inside a line comment", "# }} )\n", 0),
    ("brace inside a block comment", "<# ( }} ) #>\n", 0),
    ("apostrophe inside a block comment", "<# doesn't break } #>\n", 0),
    ("here-string content", "$x = @'\n{{ )\n'@\n", 0),
    ("double-quoted subexpression", '"${a}G"\n', 0),
    ("doubled-quote escape", "$a = 'it''s }'\n", 0),
    ("backtick-escaped quote", '$a = "a `" }"\n', 0),
    ("regex character class in a string", "$p -match '[\\s,=]'\n", 0),
)


def test_scanner_self_test() -> None:
    print("== delimiter scanner (self-test) ==")
    for name, src, want in SCANNER_CASES:
        got = scan_delimiters(src)
        check(
            "scanner: %s" % name,
            len(got) == want,
            "wanted %d problem(s), got %r" % (want, got),
        )

    # Tie the synthetic cases to the real thing: a real file with ONE closing brace
    # deleted must be flagged, or a green run on the real files proves nothing.
    real = read(LAUNCHER)
    idx = real.rfind("}")
    if idx == -1:
        check("scanner: the launcher has a closing brace to delete", False)
        return
    broken = real[:idx] + real[idx + 1:]
    check(
        "scanner flags a real file with one '}' deleted",
        len(scan_delimiters(broken)) >= 1,
        "a deleted brace went unnoticed",
    )
    check(
        "scanner flags a stray '(' appended to a real file",
        len(scan_delimiters(real + "\nfunction Broken {\n")) >= 1,
        "an unclosed function block went unnoticed",
    )


def test_files() -> None:
    print("== source-level checks ==")
    for name, path in PS_FILES:
        if not os.path.exists(path):
            check("%s exists" % name, False, "missing %s" % path)
            continue
        src = read(path)
        problems = scan_delimiters(src)
        check("%s: delimiters balance" % name, not problems, "; ".join(problems[:3]))

        non_ascii = [b for b in open(path, "rb").read() if b > 0x7F]
        check(
            "%s: pure ASCII" % name,
            not non_ascii,
            "%d non-ASCII byte(s)" % len(non_ascii),
        )


def test_dangling_symbols() -> None:
    print("== no dangling references to removed symbols ==")
    src = read(LAUNCHER)
    for symbol in DANGLING_SYMBOLS:
        check(
            "the launcher does not reference '%s'" % symbol,
            symbol not in src,
            "stale reference to a symbol that was removed",
        )


def test_launcher_dryrun_fast_path() -> None:
    print("== launcher: the -DryRun fast path ==")
    src = read(LAUNCHER)
    marker = "# === main ="
    check("the boot-path marker is still present", marker in src, "cannot locate the boot path")
    if marker not in src:
        return
    head, _, main = src.partition(marker)

    check(
        "the boot path probes WHPX only behind the -DryRun guard",
        re.search(
            r"if\s*\(-not\s+\$DryRun\)\s*\{\s*\n\s*\$whpx\s*=\s*Get-WhpxStatus", main
        )
        is not None,
        "the guard around Get-WhpxStatus was moved or removed, so -DryRun would "
        "again pay a component-store query just to print a command line",
    )
    check(
        "the boot path references Get-WhpxStatus exactly once",
        main.count("Get-WhpxStatus") == 1,
        "found %d reference(s) in the boot path" % main.count("Get-WhpxStatus"),
    )
    check(
        "the readiness report (-Check) still reports WHPX state",
        "$whpx = Get-WhpxStatus" in head,
        "Invoke-ReadinessReport no longer probes WHPX",
    )
    # -DryRun must stay side-effect-free; the suite asserts the observable half of
    # this on Windows, this pins the ordering that makes it true.
    check(
        "-DryRun is decided before the disk/NVRAM are materialized",
        "if ($DryRun) {" in src
        and src.index("if ($DryRun) {")
        < src.index("$dataPath = Initialize-DataDisk"),
        "the DryRun branch no longer precedes Initialize-DataDisk",
    )


def test_provisioner_extraction() -> None:
    print("== provisioner: platform-tools extraction ==")
    src = read(PROVISIONER)
    check(
        "the fast extractor is used",
        "[System.IO.Compression.ZipFile]::ExtractToDirectory" in src,
        "the ZipFile extraction path was removed",
    )
    check(
        "the Expand-Archive fallback is retained",
        "Expand-Archive -LiteralPath $zip" in src,
        "the fallback for a host without the compression assembly was removed",
    )
    check(
        "the destination is cleared before extraction",
        src.index("Remove-Item -LiteralPath $Destination -Recurse -Force")
        < src.index("[System.IO.Compression.ZipFile]::ExtractToDirectory"),
        "extraction no longer follows the destination cleanup",
    )


def test_launcher_qemu_arguments() -> None:
    print("== launcher: QEMU argument invariants ==")
    src = read(LAUNCHER)
    suite = read(LAUNCHER_SUITE)

    # Android reads the RTC as UTC and applies the timezone itself. base=localtime is
    # the Windows-guest convention and boots the guest with a clock offset on every
    # non-UTC host, which breaks TLS, logins and scheduled work.
    check(
        "the RTC is base=utc",
        "'-rtc', 'base=utc'" in src,
        "the guest clock is no longer pinned to UTC",
    )
    check(
        "no base=localtime remains",
        "base=localtime" not in src,
        "localtime is the Windows-guest convention, not Android's",
    )

    # writeback lets a guest fsync return before the host has persisted the data, so a
    # host crash or power loss corrupts the one disk a user cannot rebuild: userdata.
    check(
        "the userdata disk uses cache=writethrough",
        "cache=writethrough" in src,
        "the persistent profile disk lost its durability guarantee",
    )
    check(
        "no cache=writeback remains",
        "cache=writeback" not in src,
        "writeback on the Android profile disk can corrupt it on a host crash",
    )

    # gl=on belongs to the display only when the chosen device actually needs a GL
    # context; asking for it unconditionally makes a software build fail to start.
    check(
        "gl=on is conditional on the picked device",
        '$disp = $Display; if ($gpuDev.Gl) { $disp = "$Display,gl=on" }' in src,
        "the display no longer derives gl=on from the device's own Gl flag",
    )
    check(
        "a GL device with -Display none is refused",
        "cannot host a GL device" in src,
        "that combination fails at startup; it must be rejected at assembly time",
    )

    # -accel whpx,ssd=off is a mitigation trade, so it must stay opt-in and must never
    # be combined with -machine accel= (QEMU rejects two accelerators).
    check(
        "ssd=off is confined to -WhpxSsdOff",
        "if (-not $NoAccel -and $WhpxSsdOff) { $accelArgs = @('-accel', 'whpx,ssd=off') }" in src,
        "the large-MMIO lever is no longer gated behind its switch",
    )
    check(
        "the default still emits -machine q35,accel=",
        '"q35,accel=$accel"' in src,
        "the default accelerator shape changed",
    )

    # The gfxstream string must be assembled from the device's accepted properties:
    # `-device help` proves the model exists, `-device <model>,help` proves the build
    # implements the property. Trusting the model list is how a graphics gate gets
    # decided by "Property ... not found" after launch.
    check(
        "the property probe exists",
        "function Get-QemuDeviceProps" in src and '"$Model,help"' in src,
        "device properties are no longer probed",
    )
    check(
        "gfxstream-vulkan is required for the rutabaga rung",
        "Test-QemuDeviceProp 'virtio-gpu-rutabaga' 'gfxstream-vulkan'" in src,
        "the rutabaga rung no longer checks for the capset it exists to provide",
    )
    check(
        "the hardcoded rutabaga device string is gone",
        "virtio-gpu-rutabaga,gfxstream-vulkan=on,hostmem=256M,blob=true" not in src,
        "an unverified property string is back in the launcher",
    )
    check(
        "the suite drives property acceptance",
        "STUB_PROPS" in suite,
        "Test-Launcher.ps1 no longer exercises the property probe",
    )
    check(
        "the suite covers -WhpxSsdOff and -HostGl",
        "-WhpxSsdOff" in suite and "-HostGl" in suite,
        "a launcher switch lost its regression case",
    )


def test_capture_evidence_invariants() -> None:
    print("== capture-boot-evidence: X3-X5 gates ==")
    src = read(CAPTURE)
    suite = read(CAPTURE_SUITE)

    # M2 evidence must name the M0 revision that produced it, so the default gate is
    # the approved one and it is a documented default, not a hidden constant.
    check(
        "the revision gate defaults to the approved m0-r1",
        "[string] $ExpectRevision = 'm0-r1'" in src,
        "the capture no longer ties itself to the approved launcher revision",
    )

    # A mismatch must stop the run before a 25-minute boot, not after it: the gate
    # has to sit before the boot section in the file.
    gate = src.find("is not the expected")
    boot = src.find("Section 'Boot'")
    check(
        "a revision mismatch stops before the boot",
        0 <= gate < boot,
        "the revision gate moved after the boot, so a wrong revision still burns a boot",
    )

    # Fail closed: the verdict is computed, and the only PASS banner sits behind the
    # failure count. A hardcoded pass is exactly the defect this suite exists for.
    check(
        "the verdict is computed from the findings",
        "$result = 'fail'" in src and "$result = 'pass'" in src,
        "the manifest verdict is no longer derived from the failures",
    )
    pass_banner = src.find("RESULT: PASS")
    guard = src.rfind("if ($script:Failures -gt 0)", 0, pass_banner)
    check(
        "the PASS banner is behind the failure count",
        pass_banner > 0 and guard > 0,
        "a PASS can be printed while findings exist",
    )

    # Evidence is not silently replaced: a second run needs -Force.
    check(
        "existing evidence needs -Force to be replaced",
        "if (-not $Force)" in src and "refusing to overwrite" in src,
        "a re-run can overwrite the evidence of an earlier boot",
    )

    # sys.boot_completed is compared exactly. -match '1' would accept '10', '1,0'
    # and a banner line, and X4 would pass on a guest that never booted.
    check(
        "sys.boot_completed is compared exactly",
        "if ($bootCompleted -eq '1')" in src and "$bootCompleted -match" not in src,
        "the boot signal is matched loosely",
    )

    # adb on Windows ends lines with CRLF; the value is normalized before comparison
    # so the transcript and the verdict agree.
    check(
        "adb output is normalized before comparison",
        'replace "`r"' in src,
        "CRLF from adb would break the exact comparisons",
    )

    # The screenshot must be the guest's bytes, copied from the child's raw stdout;
    # decoding exec-out as text corrupts every 0x0A/0x0D in the PNG.
    check(
        "the screencap is copied as bytes",
        "BaseStream.CopyTo" in src and "Encoding Byte" not in src,
        "the screenshot no longer bypasses text decoding",
    )
    check(
        "PNG dimensions come from the IHDR",
        "[int] $bytes[16] * 16777216" in src,
        "the screenshot dimensions are not parsed from the captured bytes",
    )

    # Only the process this script started is stopped, by pid and tree. Killing by
    # image name would take out an unrelated QEMU, including the user's own.
    check(
        "only the started launcher is stopped, by pid",
        "Stop-ProcessTree -ProcessId $launcherProc.Id" in src
        and "taskkill.exe /PID" in src
        and "Stop-Process -Name" not in src
        and "Get-Process -Name" not in src,
        "the shutdown no longer targets the pid it started",
    )

    # The launcher prints "$QemuExe $pretty" unquoted, so an install under
    # C:\Program Files used to make the argv line unmatchable and X3 empty.
    check(
        "the argv is found when the QEMU path contains spaces",
        "qemu-system[\\w.-]*\\.exe" in src and "$argv = $t" in src,
        "the resolved-argv match is anchored to a space-free path again",
    )

    # Measured, not assumed: the props are read and then compared with the expected
    # values, so a mismatch is recorded with the observed value.
    check(
        "release/sdk are measured and then checked",
        "$props[$name] = $value" in src and "$release -ne $ExpectRelease" in src,
        "the guest version is no longer read from the guest",
    )

    check(
        "preconditions exit 2 and evidence failures exit 1",
        "exit 2" in src and "exit 1" in src,
        "the exit contract changed",
    )

    # The suite has to drive every fail-closed branch; a stub state that is never
    # used is a branch nobody has run.
    for state in ("noboot", "wrongver", "offline", "badpng"):
        check(
            "the suite exercises the %s failure" % state,
            "STUB_STATE = '%s'" % state in suite,
            "a fail-closed branch lost its regression case",
        )
    check(
        "the suite checks the screenshot byte-for-byte",
        "byte-identical" in suite and "Get-FileSha" in suite,
        "the suite no longer proves the artifact is the guest's own bytes",
    )


def test_capture_graphics_invariants() -> None:
    print("== capture-graphics-evidence: M3a gates ==")
    src = read(GRAPHICS)
    suite = read(GRAPHICS_SUITE)

    # A3's number is the frame timestamps: (frames - 1) over the span between the
    # first and last present time. A refresh-period read or a typed-in constant is
    # exactly the evidence M3a rules out.
    check(
        "A3 derives fps from the sample's own timestamps",
        "$spanNs = $last - $first" in src
        and "($valid.Count - 1) * 1000000000.0" in src,
        "the fps is no longer computed from the measured frame timestamps",
    )
    check(
        "A3 rejects the INT64_MAX padding rows",
        "$max = [int64]::MaxValue" in src and "$actual -eq $max" in src,
        "unused latency rows would be counted as frames",
    )
    check(
        "A3 rejects a non-monotonic series",
        "$actual -lt $last" in src and "$nonMonotonic" in src,
        "a shuffled sample could still be reported as a frame rate",
    )
    # A frame-starved sample is not a slow one: the minimum frame count is its own
    # check, so an idle screen cannot pass by dividing a tiny span.
    check(
        "A3 gates on the frame count as well as the fps",
        "$stats.Frames -lt $MinFrames" in src and "$stats.Fps -lt $MinFps" in src,
        "a short sample would be compared as if it were a scroll",
    )
    # The gate defaults are M3a's numbers, and they are parameters.
    check(
        "the gate defaults are M3a's numbers",
        "$MinFps = 55" in src and "$ExpectWidth = 1920" in src
        and "$ExpectHeight = 1080" in src and "$MinFreeformWindows = 2" in src,
        "a gate default drifted away from docs/M3-GRAPHICS-GATE.md",
    )
    # A1 has to identify the rendering path: guest mesa on virtio-gpu, not a
    # software rasterizer that would still produce a screenshot.
    check(
        "A1 checks the GLES vendor, not just a picture",
        "$ExpectGlesVendor = 'Mesa'" in src and "the GLES vendor is" in src,
        "a SwiftShader or host-GL guest could satisfy A1",
    )
    # A4 is the soak transcript itself; the two conditions M3a names are checked.
    check(
        "A4 checks EGL_BAD_* and gralloc failures",
        "EGL_BAD_[A-Z_]+" in src and "(?i)gralloc" in src,
        "the soak no longer looks for the rendering errors it gates on",
    )
    check(
        "A4 counts device drops during the soak",
        "left adb" in src and "$drops" in src,
        "a guest that leaves adb mid-soak could still pass A4",
    )
    # A2's proof is a recording and A1's is a boot transcript; without them the
    # gate degrades to a still image and a property dump.
    check(
        "A2 keeps a recording, validated as MP4",
        "screenrecord" in src and "ftyp" in src and "a2-windows.mp4" in src,
        "A2 could pass on a still image alone",
    )
    check(
        "A1 keeps the boot transcript",
        "'logcat', '-b', 'all', '-d'" in src,
        "A1 lost its boot log artifact",
    )
    # A5 is host-side and must be sampled while the swipes run, or "under scroll"
    # is an idle number with a label.
    check(
        "A5 samples the host while the scroll burst runs",
        "-DuringSample $scrollSample" in src,
        "the scroll CPU sample no longer coincides with the swipes",
    )
    # Evidence is not silently replaced, and precondition failures write nothing.
    check(
        "existing evidence needs -Force",
        "if (-not $Force" in src and "refusing to overwrite" in src,
        "a re-run can overwrite the evidence of an earlier gate attempt",
    )
    check(
        "preconditions exit 2 and gate failures exit 1",
        "exit 2" in src and "exit 1" in src,
        "the exit contract changed",
    )
    # -Check is a read-only preflight: the evidence directory is created after it
    # returns, so a preflight cannot leave anything behind.
    check_at = src.find("if ($Check)")
    mkdir_at = src.find("New-Item -ItemType Directory -Path $EvidenceDir")
    check(
        "-Check writes nothing, not even a directory",
        0 < check_at < mkdir_at,
        "the preflight runs after the evidence directory is created",
    )
    # The screenshot is bytes, and the IHDR is decoded by multiplication: a [byte]
    # shifted left wraps at 8 bits, so 1080 would read as 192.
    code = "\n".join(l for l in src.split("\n") if not l.lstrip().startswith("#"))
    check(
        "the screencap is copied as bytes",
        "BaseStream.CopyTo" in code,
        "the screenshot no longer bypasses text decoding",
    )
    check(
        "PNG dimensions come from the IHDR, with no byte-typed shift",
        "[int] $bytes[16] * 16777216" in code and "[int] $bytes[18] * 256" in code
        and "[int] $bytes[19]" in code and "-shl" not in code,
        "the screenshot dimensions are not parsed from the captured bytes",
    )
    # Fail closed: the only PASS banner sits behind the failure count.
    banner = src.find("RESULT: PASS")
    guard = src.rfind("if ($script:Failures -gt 0)", 0, banner)
    check(
        "the PASS banner is behind the failure count",
        banner > 0 and guard > 0 and src.find("RESULT: FAIL") < banner,
        "a PASS can be printed while findings exist",
    )
    # The suite has to drive every fail-closed branch it claims to protect.
    for state in ("lowfps", "nonmono", "fewframes", "onewindow",
                  "dirtylogcat", "badpng", "swiftshader", "drop", "norecording"):
        check(
            "the suite exercises the %s failure" % state,
            ("'%s'" % state) in suite,
            "a fail-closed branch lost its regression case",
        )
    check(
        "the suite proves the measured fps, not a constant",
        "~30" in suite and "the fps comes from the latency timestamps" in suite,
        "the suite no longer distinguishes a measured 30 fps from a hardcoded 60",
    )
    check(
        "the suite proves the screenshot is the guest's own bytes",
        "byte-identical" in suite and "Get-FileSha" in suite,
        "a substituted screenshot could satisfy the gate",
    )
    # The suite drives the bash stub on Linux and the PowerShell stub on Windows,
    # so a branch added to one and not the other is green here and red on the
    # windows job. That is exactly how the missing bare-getprop branch shipped:
    # the capture reads every property in one `getprop`, the PowerShell stub
    # answered exit 0 with no output, and all of the Windows cases failed on
    # "the property service is not answering".
    check(
        "both adb stubs answer a bare getprop",
        "[ ${#cmd[@]} -eq 1 ]" in suite
        and "(if ($state -eq 'noboot') { '0' } else { '1' })" in suite,
        "one stub answers a bare getprop and the other returns nothing",
    )
    check(
        "the suite runs the PowerShell stub itself, on any platform",
        "-File $stubAdbPs" in suite
        and "PowerShell stub answers the capture like the bash stub" in suite,
        "PowerShell-only stub drift can only fail on the Windows job again",
    )


def main() -> int:
    print("EmberbirdOS - PowerShell static checks (no PowerShell runtime required)")
    print()
    with tempfile.TemporaryDirectory(prefix="emberbird-ps-static-"):
        test_scanner_self_test()
    test_files()
    test_dangling_symbols()
    test_launcher_dryrun_fast_path()
    test_launcher_qemu_arguments()
    test_provisioner_extraction()
    test_capture_evidence_invariants()
    test_capture_graphics_invariants()

    print()
    print("== summary ==")
    print("  %d passed, %d failed" % (len(PASSED), len(FAILED)))
    print(
        "  NOTE: these are source-level checks only. Parsing and running the scripts"
        " requires PowerShell: the windows-latest job, or pwsh 7 on any platform"
        " (tools/qemu/tests/Test-CaptureEvidence.ps1 runs under both)."
    )
    if FAILED:
        for name in FAILED:
            print("  [FAIL] %s" % name, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
