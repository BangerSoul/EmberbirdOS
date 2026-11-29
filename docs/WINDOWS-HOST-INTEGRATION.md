# EmberbirdOS — Windows host integration (windowing, input, audio, lifecycle)

**Status:** design contract for M4–M6. Complements `PLAN.md` §6.4/§6.6 and
`docs/M3-GRAPHICS-GATE.md`. Where this file says "must", it is a testable requirement.

## 0. The one decision that simplifies the rest

**RDP carries pixels and input. Nothing else.**

Every design that tries to ride RDP for clipboard, drag-and-drop, file transfer,
notifications or shortcuts loses either testability or the ability to ship. The MS-RDPERP
specification is explicit that RAIL is about windows: the client creates "one local
window ... for every window ... running on the RAIL server"
([MS-RDPERP 3.1.2](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdperp/485e6f6d-2401-4a9c-9330-46454f0c5aba)).
So the integration layer is three channels with three owners:

| Channel | Carries | Owner |
|---|---|---|
| **RDP-RAIL** over `mstsc.exe` | window pixels, window geometry, mouse/keyboard, per-monitor DPI hints | in-guest Weston RAIL-shell + FreeRDP server; host launches and supervises `mstsc` |
| **virtio-serial agent** | catalog, install/launch commands, shortcuts, notifications, file copy, window↔task reconciliation | our guest agent + Win32 supervisor |
| **QMP over host-local TCP** | VM lifecycle: start, pause, snapshot, quit, crash detection | Win32 supervisor |

Anything that arrives on the RDP channel beyond pixels and input is a bonus, never a
dependency.

## 1. Devices that do not exist on a Windows host

These appear in every WSL2-era design and none of them work here. Each row is a dead
path, with the reason:

| Planned mechanism | Why it is dead on Windows | Replacement |
|---|---|---|
| `virtio-fs` for `\\Windows` profile | needs `virtiofsd`, a Linux/FUSE daemon | agent channel, chunked copy with resumable offset |
| `9p` (`-virtfs`) | QEMU's local 9p backend is unproven on Windows; no stable local transport | agent channel |
| `vsock` for control | `vhost-vsock` is Linux `AF_VSOCK`; no Windows backend | QMP TCP on `127.0.0.1` + agent channel |
| Start Menu via a DVC plugin | `WSLDVCPlugin` is a **signed Microsoft add-in** to `mstsc`, not a public extension point | `IShellLink` shortcuts written by the host supervisor |
| Clipboard via `cliprdr` as the primary path | works, but the channel is opaque and effectively untestable; WSLg's own drag-and-drop is unsupported | guest-authoritative clipboard per window; `cliprdr` as a convenience bridge only |
| `virtio-snd` for audio | stereo-only, unimplemented jacks, and it needs a WASAPI `audiodev` QEMU does not ship | PulseAudio in the guest over the RDP audio channel |

**Rule:** if a component's documentation does not name Windows as a supported host, it is
not in the v1 path, no matter how well it works on Linux.

## 2. Client choice: `mstsc`, not `msrdc`

WSLg's zero-copy path (VAIL) rides `msrdc.exe` and an undocumented channel contract.
Using it would make the product's windowing correctness depend on a Microsoft-internal
ABI that can change in a Windows update. So:

- **v1 client:** `mstsc.exe`, launched with a generated `.rdp` file, window geometry
  supplied per session, connection kept warm.
- **Transport cost accepted:** pixels are copied. Budget it as such; do not describe v1
  as zero-copy.
- **Out of scope for v1:** HDR, 4K120, AVC/`RemoteFX` codecs. A solid 1080p60-class
  experience is the promise.
- **A DXGI/win32 compositor** (injecting the guest's swapchain into per-app HWNDs) is a
  v2 bet and must not be on the v1 critical path.

## 3. DPI: scale in the guest, never the bitmap

Copy WSLg's documented pattern
([WSLg architecture](https://devblogs.microsoft.com/commandline/wslg-architecture/)):

- Host declares **per-monitor DPI awareness v2** and sends the monitor's scale.
- On `WM_DPICHANGED`, the host supervisor **changes the guest output scale** over the
  agent channel; Weston re-lays out at the new logical size.
- **Must not:** scale the RDP bitmap on the host. Bitmap scaling makes text soft at every
  non-100% scale, which is the single most visible quality bug in a Windows app.
- Multi-monitor: one RAIL session can span monitors, but each window's scale is taken
  from the monitor it is on at creation; a window dragged across a boundary re-negotiates.

## 4. Input and IME: guest-side first

The RDP IME channel forwards Windows TSF to a **Windows** server. There is no TSF
equivalent in Weston, so host IME support is not free and cannot be faked by forwarding
keystrokes. Sequencing:

1. **v1: guest-side IME.** Android's own IME inside the guest. Honest, functional, and
   the only option that works today for CJK input.
2. **v2: TSF → `text-input-v3` bridge** in the host supervisor: forward composition
   state (preedit string, candidates, commit, cancel) as a text-input protocol, with the
   guest rendering preedit itself. This is a budgeted item, not a detail.

Pointer input uses `virtio-tablet-pci` (absolute, so the cursor maps 1:1); keyboard uses
`virtio-keyboard-pci` for the console and the RDP channel for app windows. Do not mix the
two for app input: RDP owns input for RAIL windows.

## 5. Freeform lifecycle: an explicit state machine

Closing a RAIL window must not orphan the Android task, and reopening must not duplicate
it. Without an explicit mapping, both happen. The supervisor owns this table:

| Guest state | Host state | Transition |
|---|---|---|
| task created | no window | RAIL window-create → HWND created, session warm |
| task visible | HWND shown | geometry sync on move/resize (debounced, not per pixel) |
| task paused | HWND hidden | Android pause → hide, keep HWND for fast restore |
| task finished | HWND destroyed | task-finish → destroy HWND, drop mapping |
| window closed by user | HWND gone | WM_CLOSE → `finishTask` over agent channel; **never** leave the task running headless |
| session dropped | HWNDs stale | reconnect → full reconciliation: enumerate guest tasks, rebuild HWNDs, drop mappings with no task |
| app crash (guest) | HWND orphaned | agent reports death → destroy HWND, show a toast |
| host crash | guest still running | on restart, QMP detects the VM; reconcile before showing windows |

**Must:** reconciliation is idempotent — running it twice produces the same window set.

## 6. Audio

WSLg's shape, which is proven: **PulseAudio inside the guest** with sink/source plugins
that feed the RDP audio backend. This gives playback and microphone capture through one
transport, with no host-side audio device model. `virtio-snd` would need a WASAPI
`audiodev` that QEMU does not ship, and its capture path is not implemented; it stays a
kernel-built-in only, unused by the device model.

**Latency expectation:** RDP audio is jitter-buffered. Do not gate v1 on interactive
latency; gate on "no dropouts over 10 minutes of playback".

## 7. What can actually be verified

| Requirement | Proof | Environment |
|---|---|---|
| RAIL window per task, correct count | scripted `adb shell am start` ×2 → assert two HWNDs, two taskbar entries | Windows host, interactive |
| Close → task finished | close window, then `adb shell dumpsys activity` shows no task | Windows host |
| Reconnect reconciliation | kill `mstsc`, relaunch, assert window set unchanged | Windows host |
| DPI change | move window across monitors, capture before/after screenshots at 100%/150% | Windows host |
| Audio | 10-minute playback, `pactl` underrun counter in guest | Windows host |
| Agent channel | byte-for-byte file copy hash match, resumable after kill | Linux CI (guest side) + Windows host |

CI on Linux can prove the guest side and the agent protocol; the host-side windowing
requirements need a Windows runner. Do not claim a windowing gate is met from Linux CI.

## 8. Open risks

- **RAIL window hit-testing** can diverge from the guest's own layout under fractional DPI
  scaling; the mitigation is to keep the guest's logical size authoritative and derive host
  geometry from it, never the reverse.
- **`mstsc` launch is not a supported automation surface.** Its command line is
  documented, but its window management is not scriptable; the supervisor must treat it as
  a black box (process + session), not as a managed window.
- **Notification volume** from Android SystemUI can flood the agent channel; the supervisor
  must rate-limit and deduplicate before showing toasts.
