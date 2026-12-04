---
status: accepted
date: 2026-12-04
---

# ADR-0228: An ISO on another volume installs: the boot check reads El Torito, Apple Virtualization gets a copy, and macOS's refusal says where to allow it

## Context

A beta tester's Windows or Ubuntu installation from an ISO on an external drive failed. Each case was run on
2026-12-04 with a Debug build of main at 6fdb3105, on a Mac mini M4 Pro with macOS 27. The ISOs were on disk images
attached with `hdiutil`, one for each file system, each of which `diskutil` reports as external and removable: APFS,
ExFAT (which macOS mounts through FSKit) and journaled HFS+.

| Case | Outcome |
|---|---|
| Windows 11 Arm 26300 ISO on ExFAT, `vm create --image windows` | copied through the descriptor in about 20 s; Setup at 13% 3 minutes later |
| Debian 13.8.0 arm64 netinst on each volume, in drive 1 of a Debian 13 machine on the engine: a cold start, then changes while it runs | the firmware started the ISO's GRUB menu; each change went in within a second |
| The same ISO, `vm create --image linux-iso`, from each volume and from the startup volume | refused: "The disk has no partition table and no FAT volume" |
| Fedora 44 Everything netinst for aarch64, the same | refused the same way |
| The Debian ISO from each volume, inserted into a Debian machine on Apple Virtualization | refused: on another volume |
| Linux from an ISO on Apple Virtualization from another volume ([ADR-0204](0204-more-linux-isos-and-installs-by-hand.md)'s amendment of 2026-12-02) | refused before anything is recorded |

- Windows' ISO is copied into the bundle through the descriptor its client hands, and the engine reads that copy, so
  another volume changes nothing for it.
- The boot check ([ADR-0090](0090-linux-machines-from-arm-disk-images.md) point 8) reads a GPT under a protective MBR,
  then the MBR's records, then a FAT volume without a table. Debian's isohybrid MBR has a record of the whole disc from
  sector 0, which the check refuses, and Fedora's ISO has no MBR record at all. Both carry their EFI system's FAT image
  as the no-emulation entry of an El Torito catalog: Debian's at sector 1030, Fedora's at sector 39, each with a count
  of 512-byte sectors that is the FAT's own size.
- EDK2's PartitionDxe (`Partition.c`, `Udf.c` and `ElTorito.c` of edk2-stable202502, the engine's firmware) tries a GPT,
  then El Torito with UDF, then the MBR, and stops at the first that makes partitions. `ElTorito.c` takes a disc copied
  to a disk whose blocks divide 2048 bytes, such as Virtualization.framework's USB disk of 512-byte blocks: from the
  volume descriptors at 32 KiB it finds the boot record, reads the catalog's first block, checks its validation entry's
  sum, and makes each bootable entry (`0x88`) with a nonzero LBA a partition from that LBA, of its count taken as
  2048-byte sectors, or to the primary volume's end for a count under 2. On 512-byte blocks it reads 16 entries. Fedora
  Workstation's catalog installation, from the same Fedora ISO, starts on Apple Virtualization this way (ADR-0204's
  amendment of 2026-12-04).
- tccd logged no Removable Volumes check for the worker or osmatesd while they read the disk images, so macOS does not
  ask about a disk image; no physical drive was at hand. On a removable or network volume, macOS asks the worker, which
  opens a disc by its path at each start ([ADR-0152](0152-optical-disc-changes-while-running.md)'s Downloads row). The
  worker's EPERM read "OSMates may not read <folder>", with nothing on where to allow it. Its Removable Volumes text
  spoke of downloaded images, which it never reads, and it had no Network Volumes text.

## Decision

1. **El Torito.** The boot check reads partitions in EDK2's order: a GPT under its protective record, then an El
   Torito catalog as `ElTorito.c` reads it on 512-byte blocks, then the MBR's records, then a FAT volume without a
   table. Each bootable entry of the catalog's first 512 bytes is searched as an EFI system partition, from its LBA, of
   its count taken as 2048-byte sectors within the disk, or to the primary volume's end for a count under 2; the
   diskette emulations take their fixed sizes. A loader found there is "on El Torito boot entry N".
2. **Apple Virtualization's copy.** Linux from an ISO on Apple Virtualization, with the ISO on another volume than the
   machine's library, copies the ISO into the bundle through the descriptor its client hands, as Windows' ISO is
   copied: the creation's copy step with its progress, the ISO's size in the room it needs, and a resume that asks for
   the ISO again. The copy is `copied-disc/<the ISO's name>` in the bundle, and drive 1's disc.
   - The name is the one the client hands, so only its last path component is used, and `disc.iso` in place of `.`,
     `..` or nothing.
   - The worker opens it inside the library only in drive 1, by the path osmatesd names in `MachineAssignment`'s
     `copiedDisc`; a required drive's own discs stay `ownDiscs`, and a person's drive opens nothing else there.
   - It goes once drive 1's disc changes or the person ejects it. A clone starts without it. A move to another volume
     takes it, and drive 1 names it in its new place.
   - On the engine, and from the machine's own volume, nothing is copied. A request without the file is refused as
     before.
3. **Clients.** `vm create --iso` and the app hand the ISO's descriptor for Linux from an ISO as for Windows, and
   osmatesd closes it unless it copies. The form's file row says "copied into the machine, as Apple Virtualization
   can't read it on another volume. Ejecting it frees that room.", and Needed counts the ISO only then; it counted the
   ISO for every Linux from an ISO before. The app compares the ISO's volume UUID with the chosen volume's, and counts
   a copy when it cannot read it.
4. **macOS's privacy settings.** The worker's EPERM on a disc is `notAllowed(folder:)`: "macOS keeps OSMates from
   reading <folder>: allow OSMates in System Settings > Privacy & Security > Files & Folders, then try again." EACCES is
   the file's own "Permission denied", and a client's EPERM stays its own error. The worker's Info.plist gives macOS's
   question what it reads: "OSMates runs the machines and reads the disc images and shared folders you keep on this
   drive." for a removable volume, and "OSMates reads the disc images and shared folders you keep on this network
   volume." for a network volume.
5. **Inserts.** An insert into a machine on Apple Virtualization still refuses a disc on another volume, now with
   "<name> is on another volume than the machine, and Apple Virtualization reads a disc only from the machine's volume:
   copy it there first."

## Consequences

- Debian, Fedora, Kali and other ISOs that carry their EFI image in El Torito alone, or behind an MBR the firmware does
  not read first, install by hand from Linux from an ISO, on both engines and from any volume.
- An ISO from another volume takes its size on the machine's volume for Apple Virtualization until it is ejected, and
  the creation takes the copy's time.
- A memory snapshot taken with the copy in the drive starts with the drive empty after the copy went, and an event says
  why.
- Inserting an ISO from another volume into a machine on Apple Virtualization still needs a copy by hand.
- macOS's question and its refusal for a physical drive or a network volume are not measured; the refusal's words come
  from the errno alone.

## Alternatives

- **A copy at each start and insert on Apple Virtualization** (ADR-0152's alternative): a whole ISO copied at every
  run, inside an insert's 15 s budget, with no progress.
- **Refusing the ISO and asking for a copy by hand** (ADR-0204's amendment of 2026-12-02): the person makes the same
  copy, and nothing frees it after the installation.
- **El Torito for ISOs alone**: EDK2 reads it on every disk, and an image with a valid GPT never reaches it.
- **Asking for access to the drive from the app ahead of time**: macOS asks the process that opens the file, the
  worker, at its first open, and offers no call that asks for a volume ahead.
