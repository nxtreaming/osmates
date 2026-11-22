---
status: accepted
date: 2026-10-08
---

# ADR-0020: The Hypervisor.framework engine gets QEMU's ramfb, PCIe, NVMe and xHCI with USB HID devices

## Context

ADR-0018 boots EDK2 to its shell with no display, disks or input. Windows needs all three before anything else.
EDK2's ArmVirtQemu firmware and Windows already have drivers for QEMU's virt devices or for standard classes:

- ramfb: QemuRamfbDxe sets a framebuffer up in guest RAM and names it to the host through fw_cfg. Windows keeps
  drawing into the firmware's framebuffer as its basic display.
- PCIe through an ECAM host bridge, which PciHostBridgeDxe finds in the device tree.
- NVMe (class 01:08:02) and xHCI (class 0C:03:30): EDK2 and Windows bind their own drivers by class, so the
  guest needs no driver from OSMates.
- USB HID: a boot keyboard works in EDK2 and Windows; an absolute pointer works in Windows.

## Decision

1. **fw_cfg.** QEMU's MMIO interface with DMA (`docs/specs/fw_cfg.rst`) at `0x0902_0000`, with its signature,
   feature bits and file directory. It carries `etc/ramfb`, and the ACPI tables of
   [ADR-0021](0021-hypervisor-acpi.md).
2. **Display.** ramfb with XRGB8888 framebuffers in guest RAM. The worker shows it in the machine's window at 30
   frames a second, and screenshots read it from guest memory. Points of input actions are in the mode the guest
   set, whatever size the spec asks for.
3. **PCIe.** QEMU's virt layout: ECAM for 16 buses at `0x3F00_0000`, a 32-bit memory window from `0x1000_0000`,
   and the legacy interrupts of each slot swizzled onto SPIs 3 to 6, which the device tree's `interrupt-map`
   describes. Device 0 is the host bridge, the xHCI controller is in slot 1, and disks follow from slot 2. BAR
   registers of BARs a function lacks read as zero. Functions also have MSI-X, whose messages go to the GICv2m-style
   frame of Hypervisor.framework's GIC at `0x0802_0000`, for 64 SPIs above the 64 that devices have lines for;
   the device tree and the MADT describe the frame, and the pin stays quiet while MSI-X is on.
4. **NVMe.** One controller and one namespace per disk: 512-byte blocks, admin and I/O queues, PRP lists, flush
   through a volatile write cache that Set Features can turn off, and an MSI-X vector for each completion queue, or
   the pin with INTMS and INTMC. Asynchronous Event Requests stay outstanding, as no event ever happens, and Get Log
   Page answers the pages every controller has.
   The namespace's UUID is a version 5 UUID of the machine's identifier and the disk's index, so it stays the same
   from boot to boot; Linux skips a namespace without identification descriptors. The subsystem NQN is the one NVMe
   defines for controllers without their own.
5. **xHCI.** HCIVERSION 1.0 with 32-byte contexts, 16 slots, one interrupter, 8 USB 2.0 ports and up to 16 event
   ring segments: the commands drivers use, control, interrupt and bulk transfers
   ([ADR-0023](0023-optical-discs.md)), Event Data TRBs, and events held back while the event ring is full. Its
   interrupter raises the pin or one MSI-X vector, whose message clears IP, and waits for software to clear EHB
   before interrupting again. It has no isochronous or USB 3 transfers, streams, link power management or
   interrupt moderation yet. A machine's network adapter is on it too ([ADR-0026](0026-hypervisor-network.md)).
6. **Input.** A full-speed boot keyboard on port 1 and an absolute pointer on port 2, with three buttons, a wheel
   and AC Pan. Input actions become HID reports that wait, 1024 at most, until the guest polls for them: typing
   arrives in order at whatever rate the guest reads.
7. **IDs.** Until OSMates has IDs of its own, the PCI devices use the IDs QEMU uses for the same models (`1b36:0008`,
   `1b36:000d`, `1b36:0010`), and the USB devices pid.codes' test IDs `1209:0001` and `1209:0002`. Neither may ship:
   a release needs a PCI vendor ID and USB IDs that belong to OSMates. Guests also apply QEMU's quirks to QEMU's
   IDs: Linux ignores the NVMe namespace identifiers of `1b36:0010`.

## Consequences

- EDK2 boots from an NVMe disk, shows its shell in the machine's window and in screenshots, and takes commands from
  `vm type` and `vm key`.
- Windows gets a display, a disk and input that need no drivers from OSMates. Its NVMe driver needs MSI-X: on the
  pin, it takes the admin queue's interrupt without serving it, and the interrupt never stops.
- The guest drives every device through trapped MMIO on its vCPU threads, which is slower than paravirtual
  devices; virtio comes later for speed. [ADR-0030](0030-virtio-gpu.md) adds a virtio GPU beside the ramfb.
- Before a release, OSMates must register its own PCI vendor ID and USB IDs and switch the devices to them.

## Amendments

- Point 1 is amended by [ADR-0039](0039-hypervisor-smbios.md): fw_cfg also carries SMBIOS tables.
- Point 5 is amended by [ADR-0042](0042-virtio-net.md): the network is a virtio-net device on PCI, not on the
  xHCI controller.
- Point 4 and the third consequence are amended by [ADR-0046](0046-hypervisor-disk-io.md): NVMe works off the
  vCPU threads.
- Points 2 and 6 are amended by [ADR-0048](0048-the-machine-window.md): the window draws only new frames, and
  the keyboard declares usages up to `0x73` and takes the person's keys.
- Point 6 is amended by [ADR-0054](0054-keyboard-shortcuts-and-layouts.md): the keyboard declares usages up to
  `0xFF`, and the person's keys reach it only from the window's router.
- Point 4's subsystem NQN, point 7 and the last consequence are amended by [ADR-0057](0057-device-ids.md): the
  NQN has the UUID form, every function has OSMates' subsystem `1af4:1101`, and the IDs ship as its table
  records them, unregistered where it says.
- Points 5 and 6 are amended by [ADR-0059](0059-usb-remote-wakeup.md): the xHCI controller suspends and
  resumes its USB 2.0 ports, and the keyboard and the tablet declare remote wakeup and wake their port.
- Point 6 is amended by [ADR-0066](0066-keys-at-a-measured-pace.md): the keyboard's next report waits until
  the guest took the one before and for its slot, a key interval after the slot before, within the request's
  keyboard budget.
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) saves and restores the state of every device of this ADR,
  for snapshots with memory.
- Point 5 is amended by [ADR-0099](0099-engine-uses-usb-audio.md): the
  root hub has nine ports, sound on port 9 and discs on 4 to 8; the slot that addressed a port last owns it;
  isochronous transfers with their bounds against the guest; MFINDEX counts the guest's counter and posts wrap
  events.
- Points 5 and 6 are amended by
  [ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md):
  OSMates' own devices take ports 1 to 10, with a relative USB mouse, `1209:0006`, on port 10; the tablet's
  wheel and pan take a Resolution Multiplier, and the HID devices answer GET_REPORT and SET_REPORT by report
  type and ID.

- Point 3 is amended by [ADR-0178](0178-linux-wakes-through-root-port-pme.md): a Linux machine has a PCI
  Express root port in slot 1 with the xHCI controller below it, and the legacy lines are a wired OR of the
  functions that swizzle onto them.
- [ADR-0187](0187-linux-on-the-engine.md) gives every guest that is not Windows a virtio socket device in the PCI
  slot after the file system's, which takes one disk's room on bus 0.
- Point 5 is amended by [ADR-0192](0192-usb-devices-of-the-mac-on-the-engine.md) on 2026-11-12: the root hub has 26
  ports and 32 device slots; ports 11 to 18 (USB 2.0) and 19 to 26 (USB 3.0) take the Mac's devices, which come and go
  while the machine runs.
- Point 3 is amended by [ADR-0193](0193-accelerated-gpu-on-the-engine.md): a run with the accelerated GPU also has a
  64-bit memory window of 8 GiB after RAM, in the device tree's `ranges` and the root bridge's `_CRS`, where the
  firmware puts every 64-bit BAR; a BAR may be prefetchable.
- Point 5 is amended by [ADR-0198](0198-usb-camera-on-the-engine.md) on 2026-11-13: the root hub has 28 ports; port 11
  takes the camera and port 12 the security key while their settings are on, and the Mac's devices take 13 to 20 and 21
  to 28.
- Point 5 is amended on 2026-11-22 (xHCI 1.2, 4.9.4, 4.17.5 and 4.23.2):
  - The interrupter keeps IPE: an event that interrupts sets it, and an empty ring or a write of ERSTBA clears it.
    Clearing EHB sets IP again only while IPE is set and the ring holds events.
  - CSS on a halted controller saves the event ring's state machine: the segments ERSTBA's write read, the enqueue
    pointer, PCS, IPE and the events that wait for room. CRS on a halted controller puts it back over the same segment
    table, after the driver's write of ERSTBA started the ring over. Both finish at once, so SSS and RSS read 0.
  - CRS sets SRE when nothing was saved, when Run/Stop was set after the save, after HCRST, or over another segment
    table. A save or a restore clears SRE first.
  - Before, CSS and CRS did nothing. Linux's resume from suspend to idle writes ERSTBA and then CRS, so the ring
    started over at its first TRB while Linux's dequeue pointer stayed where it was. Each ERDP write found the ring not
    empty and interrupted again, without end.

Tests: `IntegrationTests.HypervisorEngine`, `XHCITests`, `NVMeTests`, `FirmwareConfigurationTests`, `XHCITests.restoresItsEventRingAcrossD3hot`, `XHCITests.keepsTheLineDownAfterAnsweringAcrossD3hot`, `XHCITests.reportsASaveRestoreErrorWithoutASavedState`, `XHCITests.keepsTheSavedRingInAMemorySnapshot`.
