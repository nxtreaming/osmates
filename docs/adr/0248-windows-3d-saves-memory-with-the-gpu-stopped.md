---
status: accepted
date: 2026-12-09
---

# ADR-0248: A Windows machine with 3D saves its memory with its GPU stopped by its agent

- Amends point 8 and the saved state of the Windows amendment of
  [ADR-0193](0193-accelerated-gpu-on-the-engine.md): a Windows guest's accelerated GPU now saves.

## Context

- 3D is on by default for every Windows machine with a display on the engine (ADR-0193, amendment of 2026-12-07).
  Such a run saved no memory: suspend, snapshots with memory, an update's suspend of running machines and the quit's
  suspend were refused or fell back to a shutdown, as the accelerated GPU's capture threw.
- virglrenderer keeps every context, resource and blob mapping a driver made, with no serialization
  ([ADR-0157](0157-accelerated-linux-graphics.md) point 6). QEMU refuses a migration with "virgl is not yet
  migratable", crosvm and rutabaga snapshot only 2D, and UTM refuses a suspend with GPU acceleration. A device reset
  is virglrenderer's documented way to drop all of it.
- VIRTIO 1.3 gives a device that lost its state `DEVICE_NEEDS_RESET` and a configuration change (2.1.2); a driver
  should reset the device. 5.7 has no event for lost GPU state.
- The signed Windows 3D driver package's kernel driver:
  - never reads `DEVICE_NEEDS_RESET`;
  - in `DxgkDdiResetFromTimeout` only brings its fence count up to the last submitted fence, and
    `DxgkDdiRestartFromTimeout` returns at once, so a timeout's recovery tells the host nothing. A GPU that stopped for
    4 seconds recovered through one timeout; one that stopped for 10 seconds timed out again during the recovery and
    ended in bug check 0x116 (the guest runs of 2026-12-07). Memory restored without the renderer's objects would leave
    the driver submitting to contexts the host no longer has.
  - on a PnP stop hands BAR 0's start to Windows' basic display through `DxgkDdiStopDeviceAndReleasePostDisplayOwnership`,
    and on the remove that follows resets the virtio device, which makes the renderer let go of everything; a start
    sets the device up again, as at every driver install and update.
- Windows stops a device until its next restart with `CM_Disable_DevNode` without `CM_DISABLE_PERSIST`, and
  `CM_Enable_DevNode` starts it. Direct3D programs get `DXGI_ERROR_DEVICE_REMOVED` and must make their device again;
  DWM composes on the basic display meanwhile.
- In the guest runs of 2026-12-07, `pnputil /restart-device` of the package's GPU kept the machine running with its
  BARs and the device, and Vulkan came back on it.
- Linux's `virtio_gpu` has no handler for `DEVICE_NEEDS_RESET` and refuses hibernation with virgl, Mesa's virgl never
  reports a lost context, and Venus aborts its program when the host stops answering.

## Decision

1. **The device saves only reset.** `AcceleratedVirtioGPU.capture()` refuses while the device status has `DRIVER_OK`,
   with "the guest's 3D driver still uses the GPU, whose state is not saved". Without it the renderer holds nothing of
   the guest's, and the device saves its transport, its display event, each scanout's preferred size, connection and
   place, where BAR 0 and BAR 2 stopped decoding and whether that place was withdrawn, and the pages of BAR 0's
   memory that are not all zeros, 4 KiB each. A restore checks them as the guest's writes, puts them into a device
   whose renderer just started, gives the renderer the sizes, and places BAR 0's memory where the restored PCI
   configuration decodes it.
2. **A restore builds the GPU the save had.** `MachineState.Machine.hasAcceleratedGPU` decides the run's GPU, not
   the spec, so memory saved on the 2D GPU restores on it as before. A run that cannot start the renderer is
   `notRestored`, and the suspension stays.
3. **The agent stops the GPU.** `MemorySaving.whileGuestStopsGPU` is a Windows guest's on the accelerated GPU; a
   Linux guest's stays `unsupported`. Before a suspend's or a snapshot's save of memory, after the room check, the
   runner asks the agent's `device/stop` for the accelerated GPU's hardware ID,
   `PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02`: the agent disables each started device of
   that ID without `CM_DISABLE_PERSIST`, which returns once the driver let it go. A snapshot then asks `device/start`
   after its save, saved or not, and so does a suspend that failed. `device/start` enables only the devices of that ID
   whose problem is `CM_PROB_DISABLED` and whose configuration flags lack `CONFIGFLAG_DISABLED`, so a disable that a
   person or a policy made to last stays.
4. **A restored run starts it at the hand-out.** A run restored from memory saved this way asks `device/start` at
   its agent's hand-out, before the 3D driver's check, so an agent that an update replaced meanwhile starts it too. A
   guest restart ends the need: Windows starts the device itself.
5. **Refusals.** A save that needs the stop is refused, in the host's words, when no agent is connected, when the
   person paused the machine, and when the agent did not stop the GPU; the agent's own words go to the worker's log.
   The display's reports wait while the GPU is stopped, as during a driver install (ADR-0114).
6. **Automatic snapshots leave the GPU running.** A policy that keeps memory takes the disks alone for such a machine
   and says why in its event, as stopping the person's programs' GPU each hour is not theirs to expect.
7. **Words.** `vm info`, `vm_info`, `vm set`, `vm create --3d` and Machine Settings' Display pane say that a suspend
   or a snapshot with memory restarts the GPU and that programs drawing with it lose their device. The engine facts
   list snapshots with memory and suspend for Windows with 3D, and keep them out for Linux with 3D.

## Consequences

- Suspend, snapshots with memory, an update's suspend and the quit's suspend work for Windows machines with 3D on.
  Each costs a stop and a start of the GPU: Direct3D programs get `DXGI_ERROR_DEVICE_REMOVED` and make their device
  again or quit, Vulkan programs on Venus lose theirs, and the desktop draws on the basic display while the save
  runs. Nothing of the renderer's is saved, and none of it can be restored wrong.
- A snapshot with memory stops the running machine's GPU for its save, which the person sees.
- A machine restored while its agent cannot connect runs on the basic display until the agent connects or Windows
  restarts.
- The save needs an agent of this build, whose `device/stop` and `device/start` are new; the agent updates itself
  before it serves.
- Linux with 3D still has no suspend and no snapshot with memory.

## Alternatives

- **Restore without the renderer's objects and let Windows recover from a timeout.** The driver's
  `DxgkDdiResetFromTimeout` does not reset the device or tell the host, every process whose context the host lost
  would time out in turn, and five timeouts in a minute, or one during a recovery, end in bug check 0x116 or 0x117.
- **`DEVICE_NEEDS_RESET` on restore.** The driver never reads it.
- **Serializing virglrenderer.** Upstream has no API and no plan (virglrenderer issue 302, open since 2022); gfxstream's
  record and replay is years of work and does not cover Venus or Direct3D.
- **A driver that resets and rebuilds in `DxgkDdiResetFromTimeout`, or reports `DXGK_INTERRUPT_DMA_PAGE_FAULTED`
  with `ADAPTER_RESET_REQUIRED`.** It needs a change to the signed package, which OSMates carries unchanged.
- **Windows' sleep or hibernation before the save.** The package's driver does not set the GPU up again after D3,
  and hibernation writes all of memory to the guest's disk.
- **A PCI hot-unplug from the host.** It needs a hot-plug slot the engine's bus lacks, and the programs lose their
  device all the same.
- **`pnputil /disable-device`.** Microsoft does not say whether it lasts; `CM_Disable_DevNode` without
  `CM_DISABLE_PERSIST` lasts until the restart.
- **Stopping the GPU for automatic snapshots too.** A schedule would take the person's Direct3D programs' device away
  every hour.
