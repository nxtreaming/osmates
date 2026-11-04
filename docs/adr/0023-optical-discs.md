# ADR-0023: Optical discs are DVD-ROM discs in USB mass storage drives

- Status: accepted. Point 1 is amended by [ADR-0042](0042-virtio-net.md): there is no USB network adapter, and discs
  take the root hub ports after the serial port. Point 6 is amended by [ADR-0057](0057-device-ids.md): the drive
  keeps `1209:0003` and the vendor `OSMates`, unregistered, as its table records. Part 2 of
  [ADR-0064](0064-hypervisor-memory-and-suspend.md) saves the drive's state and a data phase part way through, for
  snapshots with memory. [ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md) has the engine's drive read
  the disc on a thread of its own and answer NAK until the bytes are in. Point 2 is amended by
  [ADR-0099](0099-engine-machines-play-and-record-through-a-usb-audio-device.md): the root hub has nine ports, sound on
  port 9; discs keep ports 4 to 8.
  Point 2 is amended by
  [ADR-0113](0113-engine-wheels-turn-by-parts-of-a-notch-and-capture-pointer-holds-a-relative-mouse.md): discs keep
  ports 4 to 8 and sound port 9, of ten; the relative mouse is on port 10.
  Point 1, point 4's first bullet and the last two consequences are amended by
  [ADR-0152](0152-a-disc-goes-in-and-out-while-the-machine-runs.md) (2026-11-04): discs are in the spec's DVD drives,
  apart from its disks, and `DiskSpec.media` goes; the engine's drive is a slot-loading drive whose disc goes in and
  out while the machine runs, and ejects on the guest's command unless the guest prevents removal; the worker opens
  an image through one routine that follows no link, and Virtualization.framework reads a clone of it.
- Date: 2026-10-08
- Evidence: `IntegrationTests.HypervisorEngine` (EDK2 reads a UDF disc), `OpticalDriveTests`, `USBMassStorageTests`,
  `XHCITests`; Windows 11 Setup installing unattended from its ISO image with the answer file on a second disc;
  Alpine Linux 3.24 booting from its ISO image

## Context

Windows comes as an ISO image, and its Setup takes an answer file from another removable disc. Spike S6 installed it
in QEMU from two `usb-storage` CD drives. EDK2 boots the El Torito image of a block device with 2048-byte blocks and
reads UDF; Windows then reads the disc with its own USB mass storage and optical drive drivers, which are in the
box on Arm. Linux has both drivers too. None of them needs a driver from OSMates.

Virtualization has no optical drive. Apple's samples attach an installer's image as a USB mass storage disk.

The standards are the USB Mass Storage Class Bulk-Only Transport 1.0 (BOT) and, for the drive, MMC-6 (INCITS
468-2010, read as draft T10/1836-D revision 2g) over SPC-3.

## Decision

1. **Spec.** `DiskSpec.media` is `disk` or `opticalDisc`. An optical disc is read-only, and a machine that boots
   from a disk still needs a disk. On the Hypervisor.framework engine a disc is in a DVD-ROM drive on a root hub
   port after those of the keyboard, the tablet and the network adapter, if the machine has one; disks stay on
   NVMe. On Virtualization a disc is a
   read-only USB mass storage disk.
2. **xHCI.** Bulk endpoints, on 8 ports. A bulk or interrupt TD moves in parts of 1 MiB at most, so that the size of
   a TD the guest writes is not the size of a buffer in the worker; an IN TD ends at a part the device cuts short,
   and an endpoint remembers how far a TD got when its device has nothing more yet. After a transfer the
   controller serves the slot's other endpoints, as a command on the OUT endpoint readies data on the IN one, within
   the doorbell's budget of TRBs.
3. **Transport.** A high-speed device (with the device qualifier and other-speed configuration of one) of class
   08h, subclass 06h, protocol 50h, with one logical unit. BOT's thirteen cases of what host and device expect
   are met without stalling a data phase: the device fills what the host expects beyond the unit's data with
   zeros, takes all the host sends, and reports the residue or a phase error in the status. A CBW that is not
   valid, or names another logical unit, stalls both bulk endpoints until a Reset Recovery. The serial number is 12
   hexadecimal digits of a version 5 UUID of the machine's identifier and the disc's index, so a guest sees the
   same drive at every boot.
4. **Drive.** A DVD-ROM drive with a DVD-ROM disc, whatever the image's size: one profile (0010h) and its
   mandatory features, which are Profile List, Core, Morphing, Removable Medium, Random Readable, DVD Read, Power
   Management, Timeout and Real-Time Streaming. Its commands are TEST UNIT READY, REQUEST SENSE, INQUIRY with
   pages 00h, 80h and 83h, REPORT LUNS, MODE SENSE and MODE SELECT (6 and 10), START STOP UNIT, PREVENT ALLOW
   MEDIUM REMOVAL, READ CAPACITY, READ (10 and 12), READ TOC/PMA/ATIP formats 0 and 1, GET CONFIGURATION, GET
   EVENT STATUS NOTIFICATION, READ DISC INFORMATION, READ DISC STRUCTURE formats 00h, 01h, 04h and FFh, GET
   PERFORMANCE type 00h, SET STREAMING and MECHANISM STATUS. Anything else, every write among it, is an invalid
   command operation code.
   - The disc never leaves the drive: the tray locks, and neither loads nor ejects on command (INVALID FIELD IN
     CDB, as 6.42 has it for a drive without the capability).
   - A reset leaves two unit attention conditions, power on and then medium may have changed, a New Media event,
     and the drive in Standby. A command that reads the disc makes it Active; START STOP UNIT and the timers of the
     Power Condition page make it Idle or in Standby. Timers run when a command arrives, which is the only time
     their effect shows. The drive cannot sleep: the request fails, with the event for that.
   - Mode pages: Read/Write Error Recovery with the bits Random Readable asks for, Power Condition, and Timeout
     and Protect. MM Capabilities and Mechanical Status (2Ah) is not there: MMC-6 leaves it to MMC-3 and advises
     against it. Linux reads the disc of a drive without it all the same.
   - GET PERFORMANCE names 16 times a DVD's speed for the whole disc. Nothing holds reads to it, so SET STREAMING
     keeps no setting, and refuses an exact request only for more than that speed or for blocks the disc lacks.
   - The image is read with `pread` on the vCPU thread that rang the doorbell, like the other devices' work.
5. **Where the standards are silent or disagree.**
   - BOT lets a device pad or stall a data phase that is shorter than the host expects; the device pads.
   - MMC-6's text has GET EVENT STATUS NOTIFICATION's length field count what follows it, its name and every
     earlier standard the event descriptor: 4.
   - Table 679 gives the Timeout and Protect page 0Ah bytes, the text 08h: 0Ah, which its fields need. Table 111
     gives the DVD Read feature 4 bytes, the text none: 4.
   - READ TOC's track number for a DVD's made-up table follows the rule for CDs: from track 1, or the lead-out
     alone.
   - GET PERFORMANCE for write speeds is an invalid field, as the drive writes nothing.
   - A port reset is the drive's hard reset; a Bulk-Only Mass Storage Reset only abandons the command.
6. **IDs.** The USB device uses pid.codes' test ID `1209:0003`, and the drive's INQUIRY data names the vendor
   `OSMates`, which T10 has not assigned. Neither may ship (ADR-0020): a release needs USB IDs and a T10 vendor
   identification that belong to OSMates.

## Consequences

- A firmware machine boots an installer's ISO image, and Windows Setup finds its answer file on a second disc, with
  the drivers the guests already have.
- The worker opens a disc's image itself. macOS asks the user before a process reads Downloads, Documents or the
  Desktop, and a worker waiting on that question does not start: images belong in the library, or come to the
  worker already open.
- Discs cannot be changed or ejected while a machine runs.
- Reads cost a trap per doorbell and a copy through the worker, which suits installing from a disc and not much
  more.
