# EmberbirdOS — M0 QEMU launcher

`launch-emberbird.ps1` is the milestone **M0** artifact: it boots an Android-x86_64 guest (BlissOS `arcadia-x86`, or any Android-x86_64 image) on Windows 11 under **QEMU + WHPX**, and verifies the host is ready. It starts no VM in `-Check` mode and modifies no guest.

See [`../../PLAN.md` §8 (M0)](../../PLAN.md#8-phased-roadmap--milestones) for how this fits the roadmap.

## Prerequisites

1. **Windows Hypervisor Platform (WHPX)** — enable once (elevated PowerShell), then reboot:
   ```powershell
   DISM /online /Enable-Feature /FeatureName:HypervisorPlatform /All
   # (also ensure "Virtual Machine Platform" is on)
   ```
   WHPX is a client of the same Microsoft hypervisor as Hyper-V/WSL2, so it **coexists** with an existing WSL2 install.

2. **QEMU for Windows** — install from <https://qemu.weilnetz.de/w64/> (bundles `qemu-system-x86_64.exe`, `qemu-img.exe`, and OVMF firmware). If it isn't on `PATH`, pass `-QemuPath "C:\Program Files\qemu"`.

3. **OVMF UEFI firmware** — ships with QEMU (`edk2-x86_64-code.fd` / `edk2-i386-vars.fd`, or `OVMF_CODE.fd` / `OVMF_VARS.fd`). Auto-discovered next to QEMU; override with `-OvmfCode` / `-OvmfVars`.

4. **A guest image** — a BlissOS `arcadia-x86` `.iso` (or any Android-x86_64 `.iso`/`.img`/`.raw`).

## Usage

```powershell
# 1) Verify the host is ready (no VM is started)
.\launch-emberbird.ps1 -Check

# 2) Boot an image
.\launch-emberbird.ps1 -Image C:\images\bliss_arcadia-x86.iso

# 3) Tune resources / preview the exact QEMU command without launching
.\launch-emberbird.ps1 -Image C:\images\bliss.iso -Cores 6 -Memory 8G -DryRun
```

Once booted, connect ADB from the host:
```powershell
adb connect 127.0.0.1:58526
```

## Parameters

| Parameter | Default | Meaning |
|---|---|---|
| `-Image <path>` | — | Guest image (`.iso` boots from CD; `.img`/`.raw`/`.qcow2` attaches as a disk). |
| `-Check` | — | Print a host readiness report and exit. Starts no VM. |
| `-Cores <n>` | `4` | Guest vCPUs (1–64). |
| `-Memory <size>` | `4G` | Guest RAM, e.g. `4G` or `4096M`. |
| `-Cpu <model>` | `max` | QEMU `-cpu` model (WHPX-friendly). |
| `-DataDisk <path>` | `..\..\image\out\userdata.qcow2` | Persistent userdata disk (auto-created on first boot). |
| `-DataDiskSizeGB <n>` | `8` | Size of a freshly created userdata disk. |
| `-QemuPath <dir>` | auto | Directory containing `qemu-system-x86_64.exe`. |
| `-OvmfCode` / `-OvmfVars` | auto | UEFI firmware code / writable NVRAM template. |
| `-AdbPort <port>` | `58526` | Host loopback port forwarded to guest `adbd:5555` (WSA's historic port). |
| `-Gpu <mode>` | `gfxstream` | `gfxstream` (auto-fallback), `virgl`, or `none`. |
| `-HostGl <mode>` | `auto` | `on` forces the virgl rungs, `off` never asks for host GL. Use `off` when your QEMU build lists `virtio-*-gl` but cannot create a GL context (QEMU-for-Windows ships with OpenGL disabled, so that failure appears at startup, not at selection). |
| `-Display <mode>` | `gtk` | `gtk`, `sdl`, or `none` (headless + serial monitor). `none` is refused with a GL device, which cannot render without a GL display. |
| `-WhpxSsdOff` | off | Emit `-accel whpx,ssd=off`: QEMU documents it as a significant large-MMIO speedup that weakens a security mitigation. Opt-in; useful for virtio-gpu doorbell throughput. |
| `-NoAccel` | off | Boot with TCG software emulation instead of WHPX — very slow, debugging only. |
| `-DryRun` | off | Print the assembled QEMU command and exit; launch nothing. |

Note the clock and the profile disk, because both are silent failure modes: the launcher
passes `-rtc base=utc` (Android reads the RTC as UTC and applies the timezone itself;
`localtime` boots with an offset on any non-UTC host) and `cache=writethrough` on the
userdata disk (with `writeback`, a guest `fsync` can return before the host persists, so
a host crash or power loss corrupts the one disk a user cannot rebuild).

## GPU device selection

The target graphics path is `virtio-gpu-rutabaga` with `gfxstream-vulkan=on` (guest gfxstream ICD → host GPU), matching WSA / Google Play Games. Two probes decide it, because they answer different questions:

1. `qemu -device help` — which device **models** this build contains.
2. `qemu -device virtio-gpu-rutabaga,help` — which **properties** that model actually implements.

A model can exist without the `gfxstream-vulkan` capset, and a property the build lacks aborts the launch with `Property ... not found` only after the whole command line has been assembled and QEMU has started. So with `-Gpu gfxstream` the launcher probes both, treats `gfxstream-vulkan` as non-negotiable, adds `hostmem`/`blob` only where they are accepted, and gracefully falls back:

```
virtio-gpu-rutabaga (gfxstream)  →  virtio-vga-gl / virtio-gpu-gl (virgl)  →  virtio-gpu (software)
```

`-Check` prints which of these your QEMU build supports, which rutabaga properties it accepts, and whether host GL was disabled by `-HostGl off` — that report is the `GRFX-GATE-01` evidence ([`docs/M3-GRAPHICS-GATE.md`](../../docs/M3-GRAPHICS-GATE.md)). The full gfxstream path needs a QEMU build with rutabaga/gfxstream enabled; virgl/GL is a working interim, and the 2D-correct software path is what M3a closes on.

## Capturing the M2 boot evidence (X3–X5)

`capture-boot-evidence.ps1` drives the launcher through the M2 proof and writes the artifacts
into `docs/evidence/M2/` — the launcher's `-Check` and `-DryRun` output, the boot transcript, the
`getprop` reads, a `screencap` PNG and an `adb devices` transcript, plus `x3-x5-evidence.json`
with every file hashed and the revision it was captured under.

```powershell
.\capture-boot-evidence.ps1 -Image C:\images\bliss_arcadia-x86.iso -Check   # preflight, nothing booted
.\capture-boot-evidence.ps1 -Image C:\images\bliss_arcadia-x86.iso          # full X3-X5 capture
```

It fails closed: a launcher revision other than `-ExpectRevision` (default `m0-r1`), a failed
`-Check`, a boot that never reaches `sys.boot_completed == 1`, an `offline` device, a non-PNG
screencap or a release/sdk mismatch each exit non-zero and write a manifest with `result: "fail"`
and the observed value. Existing evidence needs `-Force` to be replaced. Exit codes: `0` pass,
`1` evidence failure, `2` precondition (missing image/adb, evidence present, bad arguments).

The launcher itself is untouched (M0 freeze). `tests/Test-CaptureEvidence.ps1` covers the
capture end to end with a stubbed `adb` and launcher, so the failure paths are regression-tested
without a host or a guest.

## Capturing the M3a graphics evidence (A1-A5)

`capture-graphics-evidence.ps1` attaches to an already booted guest (it never starts or stops a
VM) and writes A1-A5 of [`docs/M3-GRAPHICS-GATE.md`](../../docs/M3-GRAPHICS-GATE.md) into
`docs/evidence/M3a/`: the boot transcript (`logcat -b all -d`) and properties, the
`dumpsys SurfaceFlinger` dump and home screencap, the layer inventory, a 10-second
`screenrecord` MP4 and still of the two freeform windows, the raw `--latency` sample the fps is
computed from, the soak logcat and the host per-core CPU, plus `a1-a5-evidence.json` with every
file hashed.

```powershell
.\capture-graphics-evidence.ps1 127.0.0.1:58526 -Check                       # preflight, writes nothing
.\capture-graphics-evidence.ps1 127.0.0.1:58526 -App com.example.app         # full A1-A5 capture
.\capture-graphics-evidence.ps1 127.0.0.1:58526 -Layer "SurfaceView[...]#0"  # measure a named layer
```

It fails closed: a GLES vendor other than `-ExpectGlesVendor` (default `Mesa`), fewer than two
distinct app layers, a latency sample that is non-monotonic, has fewer than `-MinFrames` (30)
frames or measures below `-MinFps` (55) fps, a screencap that is not a PNG at the expected
resolution, an `EGL_BAD_*`/gralloc line or an adb drop during the `-SoakMinutes` (10) soak, and a
host CPU sample that cannot be taken each exit 1 with the measured value recorded. Existing
evidence needs `-Force`. Exit codes: `0` pass, `1` evidence failure, `2` precondition.

`tests/Test-CaptureGraphics.ps1` drives every failure branch with a stub adb: a synthetic 30 fps
latency series must be recorded as 30 and rejected, and a substituted screenshot cannot satisfy
the gate because the PNG is compared byte for byte. The suite carries two stubs, a bash one for
Linux and a PowerShell one for Windows, so a parity section runs the PowerShell stub on any
platform and the static checks fail if only one of them answers a bare `getprop`.

## Anti-cheat note

Enabling WHPX makes Windows itself run atop the Microsoft hypervisor. Some kernel-level anti-cheat (Vanguard, EAC/BE in strict mode) may refuse to launch while a hypervisor is present. To fully disable it for gaming:

```powershell
bcdedit /set hypervisorlaunchtype off   # reboot to apply
bcdedit /set hypervisorlaunchtype auto  # re-enable later (reboot)
```

Disabling the hypervisor also disables WHPX/Hyper-V/WSL2 until re-enabled. See [`PLAN.md` §11 R1](../../PLAN.md#11-risks--mitigations).

## Files this script creates

- `tools/qemu/OVMF_VARS.local.fd` — a per-VM writable copy of the UEFI NVRAM (git-ignored).
- The userdata qcow2 at `-DataDisk` (default under `image/out/`, git-ignored).

Neither is committed; both are safe to delete to reset guest state.

## Exit codes

`0` = success / ready. Non-zero = a blocking prerequisite is missing (`-Check`) or QEMU exited with an error (boot). Details are printed with `[FAIL]` markers.
