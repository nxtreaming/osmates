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
  migratable", crosvm and rutabaga snapshot only 2D, and UTM refuses a suspend with GPU acceleration.
- VIRTIO 1.3 gives a device that lost its state `DEVICE_NEEDS_RESET` and a configuration change (2.1.2); a driver
  should reset the device. 5.7 has no event for lost GPU state.
- The signed Windows 3D driver package's kernel driver never reads `DEVICE_NEEDS_RESET`. Its
  `DxgkDdiResetFromTimeout` only brings its fence count up to the last submitted fence, and
  `DxgkDdiRestartFromTimeout` returns at once, so a timeout's recovery tells the host nothing: in the guest runs of
  2026-12-07 a GPU that stopped for 4 seconds recovered through one timeout, and one that stopped for 10 seconds timed
  out again during the recovery and ended in bug check 0x116.
- Windows stops a device until its next restart with `CM_Disable_DevNode` without `CM_DISABLE_PERSIST`, and
  `CM_Enable_DevNode` starts it. Direct3D programs then get `DXGI_ERROR_DEVICE_REMOVED`, and Windows' basic display
  takes over.
- Guest runs on 2026-12-09, on clones with the signed package:
  - A disable of the accelerated GPU returns in 0.11 to 0.16 seconds. The device stays set up, `DRIVER_OK` with its
    queues, for at least 10 seconds after, and the renderer then holds no context, mapping or fence of the guest's and
    2 resources of the driver's own. At each start the driver resets the device and sets it up again. A removal with
    `CM_Query_And_Remove_SubTreeW` acts the same, and a disable lasts only until Windows restarts.
  - Programs that drew on the GPU end with it: the Direct3D 11 sample got `DXGI_ERROR_DEVICE_REMOVED` or an access
    violation in the package's Direct3D driver, vkcube one in its Vulkan driver, and Start, Search and once DWM one in
    the Direct3D driver, which Windows restarted.
- Linux's `virtio_gpu` has no handler for `DEVICE_NEEDS_RESET` and refuses hibernation with virgl, Mesa's virgl never
  reports a lost context, and Venus aborts its program when the host stops answering.

## Decision

1. **The device saves only what the renderer does not hold.** `AcceleratedVirtioGPU.capture()` refuses, with "the
   guest's 3D driver still uses the GPU, whose state is not saved", while the device has `DRIVER_OK` and the renderer
   holds a context, a mapping in the host-visible region or a pending fence. A device the driver reset passes, and so
   does one whose driver Windows stopped: the resources such a driver keeps are its own, and it resets the device
   before it starts again. The device saves its transport, its display event, each scanout's preferred size,
   connection and place, where BAR 0 and BAR 2 stopped decoding and whether that place was withdrawn, and the pages of
   BAR 0's memory that are not all zeros, 4 KiB each. A restore checks them as the guest's writes, puts them into a
   device whose renderer just started, gives the renderer the sizes and, for a device still set up, the features its
   driver took, and places BAR 0's memory where the restored PCI configuration decodes it.
2. **The engine waits for the driver.** Before a save of memory, while the guest runs, the machine waits up to 10
   seconds for the accelerated GPU to pass point 1, as Windows ends the driver's contexts when the programs let go.
3. **A restore builds the GPU the save had.** `MachineState.Machine.hasAcceleratedGPU` decides the run's GPU, not
   the spec, so memory saved on the 2D GPU restores on it as before. A run that cannot start the renderer is
   `notRestored`, and the suspension stays.
4. **The agent stops the GPU.** `MemorySaving.whileGuestStopsGPU` is a Windows guest's on the accelerated GPU; a
   Linux guest's stays `unsupported`. Before a suspend's or a snapshot's save of memory, after the room check, the
   runner asks the agent's `device/stop` for the accelerated GPU's hardware ID,
   `PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02`: the agent disables each started device of that ID without
   `CM_DISABLE_PERSIST`. A snapshot asks `device/start` after its save, saved or not, and so does a suspend that
   failed. `device/start` enables only the devices of that ID whose problem is `CM_PROB_DISABLED` and whose
   configuration flags lack `CONFIGFLAG_DISABLED`, so a disable that a person or a policy made to last stays.
5. **A restored run starts it at the hand-out.** A run restored from memory saved this way asks `device/start` at its
   agent's hand-out, before the 3D driver's check, so an agent that an update replaced meanwhile starts it too. A
   guest restart ends the need: Windows starts the device itself.
6. **Refusals.** A save that needs the stop is refused, in the host's words, when no agent is connected, when the
   person paused the machine, and when the agent did not stop the GPU; the agent's own words go to the worker's log.
   The display's reports wait while the GPU is stopped, as during a driver install (ADR-0114).
7. **Automatic snapshots leave the GPU running.** A policy that keeps memory takes the disks alone for such a machine
   and says why in its event, as stopping the GPU under the person's programs each hour is not theirs to expect.
8. **Words.** `vm info`, `vm_info`, `vm set`, `vm create --3d` and Machine Settings' Display pane say that a suspend
   or a snapshot with memory restarts the GPU and that most open apps quit, as Windows' own apps draw with it too.
   The engine facts list snapshots with memory and suspend for Windows with 3D, and keep them out for Linux with 3D.

## Consequences

- Suspend, snapshots with memory, reverts to them, an update's suspend and the quit's suspend work for Windows
  machines with 3D on. On 8 GiB clones on 2026-12-09 and 2026-12-10, over 27 suspends and a snapshot with memory: a
  suspend in 3 to 11 seconds, a resume in 2 to 4, a snapshot with memory in 6. At every resume Winlogon starts the
  shell again, and the desktop drew again 4 to 27 seconds after the resume, except 4 times out of 27, after 45 to 90
  seconds: there Explorer's taskbar setup waited 45 and 48 seconds (Shell-Core's `ImmersiveShellAndTaskbar` phase,
  under 4 seconds in the other restarts), and a key or a pointer move meanwhile did not end it. Direct3D 11 and Vulkan
  programs started after each resume ran at the display's rate; Windows logged no timeout, no live kernel report and
  no bug check.
- Each save costs a stop and a start of the GPU. Every program that draws with Direct3D or Vulkan loses its device,
  and that is most open apps, as Windows' own draw with Direct3D: on 2026-12-10 Notepad, Paint, Settings, Windows
  Terminal and File Explorer's windows quit at each resume, as did a Direct3D 11 sample and vkcube, most with an access
  violation in the package's user-mode drivers, and Windows restarted Start, Search, DWM and Explorer. Edge kept
  running: its GPU process starts again while the GPU is stopped, on Windows' Basic Render Driver, and stays there until
  Edge restarts, so its pages draw WebGL with the processors meanwhile, and a page that drew WebGL loses its context.
  Nothing of the renderer's is saved, so none of it can come back wrong.
- A snapshot with memory stops the running machine's GPU for its save, which the person sees.
- A machine restored while its agent cannot connect runs on the basic display until the agent connects or Windows
  restarts.
- The save needs an agent of this build, whose `device/stop` and `device/start` are new; the agent updates itself
  before it serves.
- Linux with 3D still has no suspend and no snapshot with memory.

## Alternatives

- **Restore without the renderer's objects and let Windows recover from a timeout.** The driver's
  `DxgkDdiResetFromTimeout` neither resets the device nor tells the host, every process whose context the host lost
  would time out in turn, and five timeouts in a minute, or a thread stuck during a recovery, end in bug check 0x116.
- **`DEVICE_NEEDS_RESET` on restore.** The driver never reads it.
- **A save only once the driver reset the device.** A driver Windows stopped keeps the device set up until it starts
  again, so no save would pass.
- **Serializing virglrenderer.** Upstream has no API and no plan (virglrenderer issue 302, open since 2022); gfxstream's
  record and replay is years of work and covers neither Venus nor Direct3D.
- **A driver that resets and rebuilds in `DxgkDdiResetFromTimeout`, or reports `DXGK_INTERRUPT_DMA_PAGE_FAULTED`
  with `ADAPTER_RESET_REQUIRED`.** It needs a change to the signed package, which OSMates carries unchanged.
- **Windows' sleep or hibernation before the save.** The package's driver sets the device up again after D3 but not
  the host's objects its allocations name, and hibernation writes all of memory to the guest's disk.
- **A PCI hot-unplug from the host.** It needs a hot-plug slot the engine's bus lacks, and the programs lose their
  device all the same.
- **`pnputil /disable-device`.** Microsoft does not say whether it lasts; `CM_Disable_DevNode` without
  `CM_DISABLE_PERSIST` lasts until the restart.
- **Stopping the GPU for automatic snapshots too.** A schedule would take the GPU from the person's programs every
  hour.

## Amendments

- Point 8's words and the first two consequences are rewritten in place on 2026-12-10, after Windows guest runs with
  a busy desktop and Edge found that most open apps quit at a resume, not only programs that draw 3D, and that Edge
  stays on Windows' software renderer until it restarts.
