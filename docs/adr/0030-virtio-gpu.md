---
status: accepted
date: 2026-10-08
---

# ADR-0030: Windows draws on a virtio GPU, with the display driver of virtio-win

## Context

The engine's display is QEMU's ramfb ([ADR-0020](0020-hypervisor-devices.md)). EDK2's driver for it offers
640x480, 800x600 and 1024x768, and Windows without a display driver keeps the firmware's mode, so a Windows
machine has a 1024x768 screen ([ADR-0024](0024-windows-machines.md)).

A larger one needs either other firmware or a display device that Windows has a driver for:

- More modes in the firmware means building EDK2 with a changed `QemuRamfbDxe`, and Windows still could not change
  its mode afterwards.
- A display driver of OSMates' own needs a kernel driver signed through Microsoft's hardware program.
- The virtio GPU (VIRTIO 1.3, 5.7) is an OASIS standard. The virtio-win project's display-only driver for it,
  `viogpudo`, is BSD-licensed, built for Arm64, and its catalog is signed by Microsoft Windows Hardware
  Compatibility Publisher. QEMU gives Windows guests this pair.

What the driver's source says about the device it wants:

- It accepts only `VIRTIO_F_VERSION_1` of the features, reads the EDID when the device offers
  `VIRTIO_GPU_F_EDID`, and builds its mode list from the EDID's timings and the size in `GET_DISPLAY_INFO`.
- It takes over the firmware's framebuffer only on a device of PCI class VGA, whose BAR 0 it then expects to be
  that framebuffer. On any other class it is a second display adapter.
- Its INF asks for a software cursor and MSI-X.

EDK2's `VirtioGpuDxe` binds the device too, and resets it when the loader leaves boot services. Windows Boot
Manager draws through the ramfb's GOP.

## Decision

1. **Transport.** `VirtioPCIFunction` is a modern virtio device over PCI (4.1): vendor `0x1AF4`, device
   `0x1040` plus the device type, revision 1, with the common, notification, ISR and device configuration
   structures in BAR 0 behind vendor capabilities, MSI-X with a vector for the configuration and one a queue, and
   the pin when the driver enables no MSI-X. `Virtqueue` is the split virtqueue (2.7), 256 descriptors at most.
2. **Device.** `VirtioGPU` has device type 16 and, for Windows and FreeBSD, PCI class display, other (`0x038000`), so
   that viogpudo leaves the firmware's framebuffer to the basic display driver; a Linux guest's is VGA
   ([ADR-0057](0057-device-ids.md)). It has the features `VIRTIO_F_VERSION_1` and `VIRTIO_GPU_F_EDID`; a control queue
   and a cursor queue; one scanout of the size in the machine's spec. It serves the 2D commands: `GET_DISPLAY_INFO`,
   `GET_EDID`, `RESOURCE_CREATE_2D`, `RESOURCE_UNREF`, `SET_SCANOUT`, `RESOURCE_FLUSH`, `TRANSFER_TO_HOST_2D`,
   `RESOURCE_ATTACH_BACKING`, `RESOURCE_DETACH_BACKING`, `UPDATE_CURSOR` and `MOVE_CURSOR`. Resources are copies in the
   host, 256 MiB together at most. It is the last PCI device, so the slots of the others stay.
3. **EDID.** `EDID` writes an E-EDID 1.4 base block: the preferred mode is the spec's size at 60 Hz with the
   timing of CVT reduced blanking, beside the established modes the ramfb has and the common standard ones up to
   1920x1200.
4. **What the window shows.** `MachineDisplay` has both framebuffers and shows the one the guest last set up or
   presented to: the ramfb when a mode is set on it, the GPU when its driver sets a scanout or flushes. While it
   shows the GPU it samples the ramfb twice a second, and goes back to it when its contents change after the GPU
   has been quiet for a second, as when Windows stops with an error. Screenshots and pointer coordinates follow
   it.
5. **Driver.** `viogpudo.inf`, `.cat` and `.sys` of virtio-win 0.1.302 are in `ThirdParty/virtio-win`, unchanged,
   with the license and their SHA-256 digests, which a test checks. The build copies them into the app's
   resources, the store puts them on the answer disc, and a first logon command installs them with
   `pnputil /add-driver /install`.
6. **Topology.** Windows then has two monitors, the ramfb's under its basic display driver and the GPU's. The
   guest agent's `display` command, the next first logon command, makes the GPU's the only active path with
   `SetDisplayConfig` and saves it in Windows' display database
   ([ADR-0028](0028-windows-guest-agent.md)). It runs in the user's session: the API refuses a service.
7. **Size.** A Windows machine's display is 1920x1200 unless its request says otherwise.

## Consequences

- Windows has a 1920x1200 desktop, or the size the machine was created with, from the sign-in screen on and after
  every restart. Windows can change to the other modes of the EDID.
- The firmware, Windows Boot Manager, Setup and stop errors stay on the ramfb at 1024x768 at most, and the window
  changes size when the driver starts.
- The size is fixed for a machine's life. The driver follows a configuration change event to a new size; the
  engine does not send one yet.
- No 3D and no hardware cursor: the driver is display-only, and Windows draws the pointer into the frame.
- A machine whose topology shows both monitors makes the window follow whichever was drawn on last.
- The app ships a third-party binary. Its BSD 3-Clause notice is in the app beside it
  (`WindowsDrivers/virtio-win-LICENSE.txt`) and must stay in a release.
- `0x1AF4` is the vendor ID VIRTIO assigns to every virtio device, not one OSMates has to register. The EDID's
  manufacturer ID `OSM` is not registered: the UEFI Forum stopped issuing three-letter PNP IDs at the end of 2024,
  and no company has `OSM`.
- The virtio transport is there for a block or network device later.

## Amendments

- Points 1 and 2 are amended by [ADR-0042](0042-virtio-net.md): the transport has indirect descriptors, the event index and a
  size for each queue, and the GPU has a fixed slot, ahead of the network device.
- Points 1, 2, 3, 4, 6 and 7 and the consequence that the size is fixed are amended by [ADR-0044](0044-display-follows-the-window.md): a 64
  MiB BAR 0, a size that changes with display events, an EDID for any size of the display rule, the GPU's
  last frame while its framebuffer is replaced, a `display` command that takes the scale beside the
  agent's `display/set`, which sets the topology too, and 2880x1800 at 200% for new machines.
- The consequence on `0x1AF4` and `OSM` is amended by [ADR-0057](0057-device-ids.md): the GPU has OSMates'
  subsystem `1af4:1101`, and its table records `OSM`.
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) saves the GPU's resources, scanout, cursor and preferred size for snapshots with memory.
- Points 4 and 5 are amended by [ADR-0114](0114-windows-driver-updates-and-display-recovery.md): the display reports which framebuffer it shows and, for
  Windows, the engine checks it twice a second once the GPU drew in the boot, whoever looks; the app's
  drivers reach machines made before them.
- Point 3 is amended by [ADR-0189](0189-120-hz-on-the-engine.md) (2026-11-12): where its clock fits a detailed
  timing, the EDID adds a CTA-861 extension with the size at 120 Hz.
- Points 2 and 4 are amended by [ADR-0188](0188-several-displays-on-the-engine.md) (2026-11-12): a Windows machine's
  GPU has 1 to 4 scanouts, each a display with its own preferred size, EDID, resource and frames; only the first has
  the ramfb. The signed `viogpudo` drives scanout 0 alone.
- Point 4 is amended by [ADR-0157](0157-accelerated-linux-graphics.md) (2026-11-12): the same rule chooses between the
  ramfb and the scanout of the engine's accelerated GPU, which the window presents on a Metal layer and screenshots
  read from its renderer.
- Point 3 is amended by [ADR-0206](0206-retina-and-hdr-displays-for-windows.md) (2026-11-13): a Windows display's
  EDID gives its physical size, a size past a detailed timing prefers its half, and HDR adds its CTA-861 blocks.
