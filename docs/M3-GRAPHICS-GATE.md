# EmberbirdOS - M3: the graphics gate, split into two milestones

**Status:** binding plan for M3. Supersedes the single "M3: GPU acceleration" line in
`PLAN.md` section 8 and `GRFX-GATE-01` as written in section 6.3.

## 0. Why M3 is two milestones and not one

M3 was carrying an unbounded research problem and a bounded engineering problem under
one name. That is how a schedule dies quietly: the gate cannot pass, the milestone
cannot close, and every later milestone inherits the delay.

The 2D path (virtio-gpu + guest mesa, no host GPU) is bounded: the devices exist on
Linux, the guest already expects them, and the failure modes are known. The
gfxstream path is *research on both halves* - a host device model that stock
QEMU-for-Windows does not ship (GL/virgl/Vulkan are disabled in that build,
[qemu-project/qemu#564](https://gitlab.com/qemu-project/qemu/-/issues/564)) and a
guest image variant that Android-x86/Bliss do not ship. Neither half is a patch.

So: **M3a must pass to close M3. M3b is a timeboxed spike that never blocks M4 or M5.**

## 1. M3a - "2D correct at 60 fps" (closing gate)

**Scope.** Boot the Bliss guest on stock QEMU + WHPX with `virtio-gpu-pci` (or
`virtio-vga` where a legacy console is wanted), no host GPU involvement, guest mesa
rendering into the virtio-gpu scanout.

**Deliverables.**

| # | Deliverable | Proof |
|---|---|---|
| A1 | Guest boots to a stable home screen with the pinned manifest image | Boot log + `dumpsys SurfaceFlinger` capture in `docs/evidence/M3a/` |
| A2 | Two freeform windows composited simultaneously | Screen recording + `dumpsys SurfaceFlinger --list` |
| A3 | 60 fps at 1080p for UI scrolling in the guest compositor | `dumpsys SurfaceFlinger --latency` histogram, not a screenshot |
| A4 | No rendering errors in `logcat` for a 10-minute idle soak | Filtered logcat, zero `EGL_BAD_*` / gralloc failures |
| A5 | Host-side CPU headroom measured | Per-core utilisation under idle and under scroll |

**Evidence, in one command.** `tools/qemu/capture-graphics-evidence.ps1 <adb-serial>`
attaches to the running guest (it never boots or stops a VM) and writes A1-A5 to
`docs/evidence/M3a/`, with every artifact SHA-256'd into `a1-a5-evidence.json`. It fails
closed: A1's GLES vendor must be mesa on virtio-gpu and its boot transcript must be non-empty,
A2 counts distinct app layers and pulls a 10-second `screenrecord` MP4 (validated by its `ftyp`
box, not just a file), A3 computes `(frames - 1) / span` from the `--latency` present timestamps
(padding rows and a non-monotonic series are findings, not numbers), A4 requires zero `EGL_BAD_*`
/ gralloc lines and no adb drop during the soak, and A5 samples the host with the scroll burst
running inside the sample window. `-Check` is a read-only preflight; existing evidence needs
`-Force`. `tools/qemu/tests/Test-CaptureGraphics.ps1` drives every fail-closed branch with a stub
adb and asserts that a fabricated 30 fps series is recorded as 30 and rejected.

**What M3a deliberately does not prove.** It says nothing about GPU acceleration, and
its numbers must never be quoted as an acceleration result. A pass here means "the
runtime's display path is correct"; the performance story remains open.

**Why it is credible.** Every device in M3a exists in stock QEMU, the guest half already
ships in Bliss (`external/mesa`, `minigbm`, `drm_hwcomposer`), and the launcher already
selects this device when nothing better is present - see
`tools/qemu/launch-emberbird.ps1` `Select-GpuDevice`.

## 2. M3b - the gfxstream spike (timeboxed, non-blocking)

**Timebox.** 6 working weeks from M3a sign-off, or the first vendor gate that cannot be
met, whichever comes first. At the end: keep, narrow, or park. Parking is a valid
outcome and is recorded as such.

**The two halves, each with its own owner and its own exit criterion.**

### 2.1 Host half

Options, in the order they should be tried (cheapest evidence first):

| Option | What it needs | Real risk |
|---|---|---|
| **Stock QEMU + virgl** | nothing extra | Not shipped: the Windows build has no GL/virgl. Dead on arrival, verify in one `-device help` run. |
| **Custom QEMU build with gfxstream** | MSYS2/mingw build with ANGLE GLES, a vendor Vulkan ICD, the rutabaga device | gfxstream's Windows host backend is not a supported upstream target; this is port work, not configuration |
| **crosvm on Windows** | WHPX support plus the `gfxstream` feature (separate from the default `gpu` feature) | crosvm lists WHPX as *"Tested upstream: no"* ([hypervisors](https://doc.crosvm.dev/book/hypervisors.html)); its Windows tier is documented as "only functional in future builds" ([features](https://crosvm.dev/doc/crosvm/)) |

The launcher's fallback chain is not evidence that any of these work on this host; it is
evidence that the launcher degrades cleanly when they do not.

**Host exit criterion.** `qemu-system-x86_64 -device virtio-gpu-rutabaga,help` lists
`gfxstream-vulkan`, and a guest GLES sample renders through it. The launcher now probes
exactly this (`Get-QemuDeviceProps` / `Test-QemuDeviceProp`): device **presence** is a
different question from property **acceptance**, and only the second one decides whether
the launch survives.

### 2.2 Guest half

gfxstream requires the address-space-graphics (ASG) transport plus the gfxstream Vulkan
ICD. Bliss and Android-x86 are mesa images: `gralloc.gbm`, `drm_hwcomposer` and the
hwcomposer HAL all assume mesa. The deliverable is therefore a **second image variant**
built from `tools/guest-build` with the gfxstream guest pieces, not a flag on the
existing image. If the variant cannot be produced, M3b cannot pass, regardless of the
host work.

**Guest exit criterion.** The variant boots, `vulkaninfo` reports the gfxstream ICD, and
one GLES sample renders at >= 30 fps.

### 2.3 Per-vendor gates

One row per GPU vendor. A single-vendor pass is a **partial** result and is recorded as
one; it does not close M3b.

| Vendor | Gate | Status |
|---|---|---|
| Intel iGPU | GLES sample >= 30 fps, no TDR within 10 min | open |
| NVIDIA discrete | same, plus no driver reset on VM exit | open |
| AMD | same | open |

## 3. WHPX constraints that shape both milestones

Two constraints are easy to miss and expensive to discover late:

1. **No SSE/AVX access to MMIO.** QEMU documents that WHPX "does not support guests that
   use MMX, SSE or AVX instructions for access to MMIO memory ranges"
   ([QEMU WHPX](https://www.qemu.org/docs/master/system/whpx.html)). A virtio-gpu ring or
   doorbell touched by a vectorised `memcpy` fails in a way that looks like a driver bug.
   Any guest-side ring access on the gfxstream path must be reviewed for this.
2. **`ssd=off` is the MMIO lever.** The same page documents `-accel whpx,ssd=off` as "a
   significant MMIO performance increase at the detriment of security mitigations". It is
   the correct knob for doorbell-heavy virtio-gpu, and it is a mitigation trade, so the
   launcher exposes it only as an explicit opt-in (`-WhpxSsdOff`).

## 4. What the tooling now enforces

The launcher and its suites were hardened so that this gate is decided by a check rather
than by a runtime error on the owner's machine:

- `-device <model>,help` property probe before the rutabaga string is trusted; an
  unimplemented `hostmem`/`blob` is dropped, a missing `gfxstream-vulkan` is a fallback.
- `-HostGl on|off|auto`: a build can advertise `virtio-*-gl` and still fail to create a
  GL context (QEMU-for-Windows ships with OpenGL disabled), and that failure lands after
  launch. `off` stays on software.
- `-Display none` with a GL device is refused at assembly time instead of dying at startup.
- Windows suite: property-subset cases, `-HostGl off`, `-WhpxSsdOff`, RTC and userdata
  cache assertions.
- Linux static checks (`tools/checks/check-powershell-static.py`) pin the same invariants
  so they cannot regress without a PowerShell runtime.
- `Test-CaptureGraphics.ps1` carries two adb stubs, a bash one for Linux and a PowerShell
  one for Windows, because `Save-Screencap` starts adb as a process. They drift: the
  PowerShell stub once lacked the bare `getprop` branch, so the Linux run was green and
  every Windows case failed on "the property service is not answering". A parity section
  now runs the PowerShell stub directly on any platform, and the static checks refuse a
  suite where only one stub answers a bare `getprop`.

## 5. Anti-goals

- Do not quote M3a frame numbers as GPU acceleration results.
- Do not let M3b block M4 (windowing) or M5 (compatibility); both run on the M3a path.
- Do not add a host D3D12 renderer to the plan. gfxstream has ANGLE GLES and Vulkan ICD
  backends; the D3D family is virglrenderer's Linux-host Neptune path (D3D11 via DXVK,
  D3D12 listed as future work).
- Do not treat `mstsc` pixel-copy as a temporary compromise to be removed at M8; it is the
  v1 transport, and the win32/DXGI compositor is a separate v2 bet.
