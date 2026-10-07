# ADR-0020: The Hypervisor.framework engine gets QEMU's ramfb, PCIe, NVMe and xHCI with USB HID devices

- Status: accepted
- Date: 2026-10-08
- Evidence: `IntegrationTests.HypervisorEngine`, `XHCITests`, `NVMeTests`, `FirmwareConfigurationTests`; Debian 13's
  cloud kernel on its NVMe disk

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
   registers of BARs a function lacks read as zero.
4. **NVMe.** One controller and one namespace per disk: 512-byte blocks, admin and I/O queues, PRP lists, flush
   through a volatile write cache that Set Features can turn off, and the pin-based interrupt with INTMS and INTMC.
   The namespace's UUID is a version 5 UUID of the machine's identifier and the disk's index, so it stays the same
   from boot to boot; Linux skips a namespace without identification descriptors. The subsystem NQN is the one NVMe
   defines for controllers without their own.
5. **xHCI.** HCIVERSION 1.0 with 32-byte contexts, 16 slots, one interrupter, 4 USB 2.0 ports and up to 16 event
   ring segments: the commands drivers use, control and interrupt transfers, Event Data TRBs, and events held back
   while the event ring is full. It has no MSI, bulk, isochronous or USB 3 transfers, streams, link power
   management or interrupt moderation yet.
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
- Windows gets a display, a disk and input that need no drivers from OSMates; the TPM comes next (ADR-0018).
- The guest drives every device through trapped MMIO on its vCPU threads, which is slower than paravirtual
  devices; virtio comes later for speed.
- Before a release, OSMates must register its own PCI vendor ID and USB IDs and switch the devices to them.
