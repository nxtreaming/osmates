---
status: proposed
date: 2026-11-12
---

# ADR-0188: A Windows machine on the engine has up to 4 displays, each a virtio GPU scanout with a window of its own

## Context

The engine's virtio GPU has one scanout ([ADR-0030](0030-virtio-gpu.md)), which the machine's window shows and sizes
([ADR-0044](0044-display-follows-the-window.md), [ADR-0048](0048-the-machine-window.md)).

What VIRTIO 1.3 (5.7) gives a device of several displays:

- `num_scanouts` in the device configuration, 1 to 16 (`VIRTIO_GPU_MAX_SCANOUTS`).
- `GET_DISPLAY_INFO` answers 16 `pmodes`, each a rectangle and `enabled`; the rectangle is the host's preferred
  position and size of that scanout.
- `GET_EDID` names its scanout, and `SET_SCANOUT` puts a part of a resource on one. Resources belong to the device,
  so one resource may back several scanouts. `RESOURCE_FLUSH` is of a resource, and reaches every scanout that shows
  part of it; QEMU skips a scanout the flushed rectangle does not meet.
- The cursor commands carry `scanout_id`. One `VIRTIO_GPU_EVENT_DISPLAY` announces a change of any scanout.

What the driver Windows has reads of it. `viogpudo` of virtio-win master (commit `2775c3df`, 2026-11-11) and of the
signed 0.1.302 that the app ships:

- `MAX_CHILDREN` and `MAX_VIEWS` are 1: Windows sees one target and one source.
- It reads `num_scanouts`, and `GetDisplayInfo` stops at the first enabled scanout, whose size becomes its custom mode.
- `GetEdids` reads each scanout's EDID into one buffer, and `GetEdidInfo` copies scanout N's from byte N x 128 of its
  reply, where VIRTIO puts every scanout's EDID at byte 0. With 2 to 4 scanouts the buffer holds the last scanout's
  CTA-861 extension ([ADR-0189](0189-120-hz-on-the-engine.md)) or zeros, never a base block.
- `CreateFrameBufferObj` sets up scanout 0 alone (`SetScanout(0 /*FIXME m_Id*/, ...)`).

So the signed driver drives one display however many the device offers. Linux's `virtio_gpu` drives every scanout.

Windows maps an absolute pointer on a desktop of several monitors in a way the host cannot see without the guest's
layout, and `display/set` of the guest agent makes one GPU path the only active one (ADR-0044 point 5).

## Decision

1. **How many.** A machine's configuration and spec have `displayCount`, 1 to 4, absent for 1. A spec on the engine
   with a display takes it, whatever its system (`VirtualMachineSpec.takesDisplayCount`), and the setting change
   checks that rule, so a spec file's Linux machine on the engine may set it. Whether the guest draws every display
   is its display driver's: `GuestOperatingSystem.displayDriverDrawsEveryScanout` holds for Linux's `virtio_gpu` and
   not for the signed `viogpudo` (point 6). Machine Settings offers the count only for a machine on the engine with a
   display whose guest draws every one (`ConfiguredMachine.offersDisplayCount`). No library machine is one yet:
   Windows draws one display, and the library's Linux machines run on Virtualization.framework. A run on the basic
   display has the firmware's one ([ADR-0114](0114-windows-driver-updates-and-display-recovery.md)). It changes while
   the machine is stopped: `osmates vm set --displays N` and the `displayCount` setting change, which still take a
   Windows machine, as a clone that tries a patched driver needs, and Machine Settings > Display's Displays where it
   is offered. While a library machine has more displays than its guest draws, `MachineInfo.guestDrawsOneDisplay` is
   true, and `vm set`, `vm info` and `vm_info` say that Windows' display driver draws only the first display, which
   loses its EDID modes. `vm info` and `vm_info` say the count above 1, and their JSON carries it.
2. **Device.** `VirtioGPU` offers `displayCount` scanouts. Each has its own preferred size, what `GET_DISPLAY_INFO`
   last served, a change the host waits on, the part of a resource it shows, whether a flush drew on it, and its own
   frames. `GET_DISPLAY_INFO` enables every scanout at its size, side by side from scanout 0 at the origin. `GET_EDID`
   answers each scanout's size, and a scanout past the count is `VIRTIO_GPU_RESP_ERR_INVALID_SCANOUT_ID`, as is a
   `SET_SCANOUT` of one. A flush reaches every scanout showing the resource whose rectangle it meets. The cursor shows
   on the scanout it names; a cursor command of a scanout past the count changes nothing. Clearing the display event
   settles every announced change, each by whether `GET_DISPLAY_INFO` served it. A reset turns every scanout off and
   keeps the sizes. The saved state keeps every scanout and the cursor's scanout, and a restore refuses another
   count. The machine's saved shape counts displays.
3. **Displays.** `HypervisorMachine` has a `MachineDisplay` a scanout. Display 0 keeps the ramfb and everything ADR-0030,
   ADR-0044, ADR-0108 and ADR-0114 say. A display after the first has no ramfb: it shows its scanout once the guest's
   driver sets it up and nothing before, keeps its last frame while a mode changes, and starts a new epoch on a
   restart. Only display 0's size is the machine's size and is recorded. Guest input, the pointer the display state
   reports, the remote view ([ADR-0174](0174-remote-view-and-control.md)) and resizing stay with display 0.
4. **Addressing.** Displays are counted from 0. `RunningMachine`, `MachineControl` and `VirtualMachineService` take a
   display in screenshots, display states and waits, and `RunningMachine` in videos; the old calls are display 0's.
   The supervisor and the runner refuse a display the machine lacks with `invalidInput` and the domain's words, before
   the machine is asked. A screenshot carries `display` when it is not 0, and so do the audit trail's detail and a
   recording's `screen` line; another display's screenshot stands in for no after screen in a recording, which is
   display 0's. `osmates vm screenshot`, `vm text` and `vm wait` take `--display`, `osmates agent screenshot`,
   `wait` and `text` too, and `screen_capture`, `screen_wait` and `screen_text` take `display`, from 0 to 3; their
   results say the display when it is not 0. Session videos stay display 0's.
5. **Windows.** The engine hands the worker a `FurtherDisplay` for each display after the first: its view, which
   shows the Mac's pointer and passes no input, and the sizes the guest draws it at. `DisplayWindowSet` in
   `OSMatesPresentation` decides the windows: a display's window opens when the guest first sets it up in a run and
   stays while the machine runs, dark while a mode changes or the guest restarts; the person's close hides it until a
   click on the Dock icon; a stop hides them all, and the next run opens each again. The window's title is
   "<machine> (Display N)", numbered from 1 as Windows numbers them. It has the machine window's toolbar under the
   same identifier, whose items and the menus act through the machine's window; it saves its frame per display, opens
   at the guest's first size fitted to 80% of the screen, and letterboxes the display at the guest's size without
   asking for another.
6. **Driver.** The guest side is a change to `viogpudo`, a patch against virtio-win's master that OSMates proposes
   upstream, held until the fork of [ADR-0183](0183-third-party-changes-in-forks.md) has it: one source and one
   target a scanout up to `num_scanouts`, source N on target N only, each target's EDID from the start of its
   scanout's `GET_EDID` reply and its connection from its scanout, a framebuffer a scanout on that scanout, the cursor
   on its source's scanout, and a hotplug of every target on a display event. The app ships Red Hat's signed driver
   until a signed release has it.

## Consequences

- With the signed driver, displays after the first stay dark and their windows never open: Windows has one monitor.
  The host side is whole and checked by unit tests; the guest side waits for a signed `viogpudo` with the change.
- With the signed driver and more than one display, that monitor's EDID is unusable: no base block, so Windows loses
  the EDID's modes and the 120 Hz timing of ADR-0189. So Machine Settings doesn't offer the count for Windows, the
  user guide doesn't tell people to set it, and `vm set` says what it costs when someone does.
- A Linux guest on the engine draws every scanout. Only a spec file's Linux machine runs on the engine, and it sets
  the count in its spec; `osmates vm set` doesn't change a spec file's machine. Machine Settings offers the count to
  no library machine until one is, or until a signed `viogpudo` draws every scanout and
  `displayDriverDrawsEveryScanout` says so for Windows.
- Up to 4 displays share the GPU's 256 MiB of resources. Four at the largest size, 4088 x 4095, take 255.4 MiB, so a
  mode change, which makes the new framebuffer before it frees the old, fails there; four at 2880 x 1800 take 79 MiB.
- A person types and points only in the machine's window. Pointing into another display needs the guest's desktop
  layout, which the agent would report once a driver drives the displays; resizing another display needs
  `display/set` to take a display and to keep every GPU path active.
- Agents read every display by index and act through display 0.
- `config.json`, the spec, `MachineState`'s shape and the GPU's saved state change format, which nothing released
  reads.

## Alternatives

- One window of all displays side by side: Windows' own arrangement can differ, and macOS gives each window its own
  screen, Space and full screen.
- Windows for displays the guest has not set up: with the signed driver every one would stay black forever.
- The scanouts beyond the first on one large resource of their own: the device would have to place them, which
  Windows does.
- Several virtio GPUs, one display each: `viogpudo` takes over the firmware's framebuffer on one adapter only, and
  each adapter would need its own BAR of 64 MiB.
- An index from 1, as Windows' Settings numbers displays: the device, `SET_SCANOUT` and Windows' target ids count from
  0, and the window titles say the number a person reads.

## Amendments

- Amended by [ADR-0187](0187-linux-on-the-engine.md): a Linux machine whose creation chose OSMates' own engine is a
  library machine on the engine whose guest draws every display, so Machine Settings > Display offers it Displays,
  and `vm set --displays` and the `displayCount` change give it more without the one-display cost.
- Point 2 is amended by [ADR-0193](0193-accelerated-gpu-on-the-engine.md): a run with 3D acceleration has the
  accelerated GPU in place of `VirtioGPU`, with the same rules for its scanouts: each sized on its own and placed side
  by side, `GET_EDID`, `SET_SCANOUT` and the cursor of a scanout past the count refused, and a flush reaching each
  scanout whose rectangle it meets. It saves no state, so its run saves no memory.

Tests: `VirtioGPUScanoutTests`, `FurtherDisplayTests`, `DisplayWindowSetTests`, `DisplayCountTests`,
`MachineSettingsModelTests.offersDisplaysOnlyWhereTheGuestDrawsEveryOne`,
`setsDisplaysOnWindowsWithTheDriversCost`, `setsDisplaysOnLinuxOnTheEngineWithoutTheDriversCost`,
`refusesDisplaysOnLinuxOnVirtualization`, `VirtualMachineToolboxDisplayTests`,
`VirtualMachineRunnerDisplayTests.readsEachDisplayByItsIndex`, `refusesADisplayTheMachineLacks`,
`XPCWorkerCoordinatorTests.displayRequestsReachTheControlWithTheirDisplay`, `ScreenToolsTests.theScreenToolsReadTheDisplayTheyName`,
`MachineStateTests.refusesAnotherMachine`.
