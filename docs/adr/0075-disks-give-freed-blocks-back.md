# ADR-0075: The engine's NVMe disks give the blocks a guest frees back to the Mac, and machines show what their disk takes

- Status: accepted. Roadmap WE-06. Amends the closing paragraph of [ADR-0046](0046-hypervisor-disk-io.md)'s decision,
  which kept Dataset Management as it was until WE-06. Does what the last consequence of
  [ADR-0052](0052-nvme-resets-without-waiting-for-the-host.md) asks: a deallocation and Write Zeroes register their
  blocks as writes do. Adds to the NVMe state that part 2 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) saves.
  Adds the `trim` step after `disk` to point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md), 51 steps in
  all. Shows the `DiskUsage` that [ADR-0053](0053-disk-image-copies-take-the-clone-work.md) brought to `MachineInfo`.
  Point 6 is amended by
  [ADR-0124](0124-a-listing-opens-no-disk-space-is-counted-as-du-counts-it-and-machine-bundles-stay-out-of-backups.md):
  `vm list`, the bundle and each snapshot get sizes.
- Date: 2026-10-24
- Evidence: `NVMeTests` (`identifiesDeallocationAndWriteZeroes`, `offersNoDeallocationOnAVolumeWithoutHoles`,
  `deallocatesWholeBlocksOfTheVolume`, `mergesRangesBeforeRounding`, `deallocatesTheTailOfTheNamespace`,
  `readsUpTo256RangesAcrossPages`, `refusesRangesOutsideTheNamespace`, `ignoresDatasetManagementWithoutDeallocate`,
  `refusesARangeListOutsideMemory`, `refusesOtherNamespaces`, `leavesRangesTheVolumeCannotPunch`,
  `reportsAFailedDeallocation`, `synchronizesDeallocationWithTheCacheOff`, `zeroesThroughAHoleWithDeallocate`,
  `zeroesByWritingWithoutDeallocate`, `zeroesByWritingWhenThePunchFails`, `zeroesPastTheTransferLimit`,
  `refusesWriteZeroesOutsideTheNamespaceOrOnAReadOnlyDisk`, `holdsWriteZeroesWhileTheVolumeIsFull`,
  `synchronizesWriteZeroesWithFUA`, `synchronizesAnAlignedWriteZeroesWithFUA`, `quiesceWaitsForADeallocation`,
  `ordersALaterWriteAfterAnAbandonedDeallocation`, `dropsADeallocationAfterAReset`,
  `joinsRangesInsideOthersAndSkipsEmptyOnes`, `dropsTheRestOfWriteZeroesAfterAReset`,
  `keepsDeallocationOfferedAcrossARestore`, `offersNoDeallocationAfterARestoreOfAControllerThatDidNot`), also under
  Thread Sanitizer with `BlockStorageTests`, `RunningWritesTests` and `BlockIOThreadsTests`; `BlockStorageTests`
  (`punchesWholeBlocksOnAPFS`, `offersNoHolesForReadOnlyDisks`, `leavesRangesOnlyForErrorsOfTheVolume`);
  `FileMachineStoreTests.reportsWhatTheDiskTakes`, `VirtualMachineSupervisorTests.showsWhatALibraryDiskTakes`,
  `VirtualMachineToolboxDiskTests.describesWhatTheDiskTakes`, `WindowsSuitePlanTests`;
  `IntegrationTests.HypervisorEngine` (`returnsTrimmedBlocksToTheMac`, `pausesWhileTheHostDiskIsFull`),
  `IntegrationTests.CloudImages.createsBootsAndDeletesAMachine` and the Windows suite's `trim` step. The runs were on
  2026-10-24 and 25 on an M4 Pro Mac with 24 GB of memory, macOS 27.0.1 (26A434), its internal SSD under APFS, the
  Windows ones on throwaway clones of `winbase-dd8add0` (Windows 11 build 26300). In the Ubuntu test the data disk's
  image took 256 MiB with the pattern, 128 MiB after the two zeroings, 1153 MiB with the files and 129 MiB after
  `fstrim`, which reported 1,972,715,520 bytes. In the last run of the `trim` step, at a host load of 10 to 13, the 4
  GiB file's 507 runs of clusters held 4.00 GiB in `disk.img` before and after its delete with delete notifications off,
  and after a retrim of 16.3 s 4 MiB in the 3.99 GiB of them NTFS still had free; the 1 GiB file's 1.00 GiB of free
  clusters held nothing after its delete, nor after another retrim of 7.5 s. `du` of `disk.img` after deleting 1 GiB and
  a retrim dropped 1003 MiB and 1.13 GiB in two runs, 0.58 GiB in one whose image did not settle, and rose 0.06 GiB in
  one whose image had settled at 5 MiB in 10 s. In the last run it dropped 0.97 GiB right after the retrim and was 0.36
  GiB higher 30 s later, after growing by up to 486 MiB in 10 s before the delete. In a run before the bitmap check the
  4 GiB file's clusters still held 0.45 GiB after the retrim, measured over all of them, while `disk.img` grew by up to
  838 MiB in 10 s. Windows showed 'Trim Supported', 'Not Thinly-Provisioned' and an SSD with provisioning type Fixed,
  and `chkdsk C: /scan` by hand after an earlier run found no problems. In that run a log line on the I/O thread, kept
  out of the change, counted in the last 64 KiB of the worker's log, from 15:24:24Z, 456 Dataset Management commands, 53
  of them sent during the checks by hand after the step: up to 62 ranges each, 107,888,955,392 bytes asked and all of
  them punched; the longest command took 4.4 s at a host load of 20. On a calm host (load 5), 4 KiB write-through writes
  in Windows took a median of 0.7 ms and at most 216 ms during a retrim of 48.5 GB, against 0.3 and 50 ms before it.
  Debian 13, Ubuntu 26.04 and Fedora 44 machines on Virtualization.framework showed their 8 GiB disk and less than that
  on the Mac after their first stop, and a `vm info` by hand 'Its disk takes 2.4 of 8 GiB on the Mac.' On scratch disk
  images, APFS sets `VOL_CAP_INT_PUNCHHOLE` and punches; ExFAT, FAT32 and HFS+ do not set it, and every punch there
  fails with ENOTTY. A probe on a scratch file measured the gaps APFS fills between writes into a punched range.

## Context

Engine disks are sparse files or APFS clones ([ADR-0014](0014-machine-bundles.md),
[ADR-0033](0033-clones-and-runs.md)). A block the guest wrote stayed allocated in the image after the guest freed it:
the controller answered Dataset Management (09h) with success and did nothing, and offered neither it nor Write
Zeroes. `vm info` and the library showed the size the guest sees, not what the image takes.

What NVMe sets:

- Dataset Management carries up to 256 ranges, each a starting LBA and a length, in a list the command's PRPs name.
  With Deallocate (AD) the controller may deallocate all, some or none of them; blocks it does not deallocate keep
  their data. It may check every range and abort when one goes past the namespace (NVM Command Set 1.1, 3.3.3).
- A deallocated block reads the same until it is written, and DLFEAT says what it reads: 001b, zeros (NVMe 1.4,
  6.7.1.1). DLFEAT bit 3 says Write Zeroes takes the Deallocate bit (Figure 245).
- After Write Zeroes (08h) the range reads zeros. With DEAC and DLFEAT 001b the controller should deallocate, without
  it it may (6.17). No data moves, so MDTS does not apply.
- ONCS bit 2 offers Dataset Management, bit 3 Write Zeroes. A command the controller does not offer gets Invalid
  Command Opcode. With NSFEAT bit 4, NPDG and NPDA give the granularity a deallocation should have, beside NPWG, NPWA
  and NOWS for writes; a controller still works for ranges that ignore them (8.25). DMRL, DMRSL and DMSL live in a
  structure NVMe 1.4 does not have, and absent they mean no limits. NUSE may equal NCAP when the drive is not meant for
  thin provisioning.

What the guests do:

- StorNVMe sends Dataset Management only to deallocate, for SCSI UNMAP, and never sends Write Zeroes. NTFS sends TRIM
  as it frees clusters unless `DisableDeleteNotify` is 1, and Optimize Drives retrims an SSD with TRIM each week or on
  `Optimize-Volume -ReTrim`. A retrim while `DisableDeleteNotify` is 1 succeeds and sends nothing.
- Linux sends one command for up to 256 discards, of any size without DMRSL. It sets DEAC in Write Zeroes, and lets
  callers ask for an unmapping zero range, only with DLFEAT 09h; `blkdiscard -z` and a zero range ask to keep the
  blocks. Without WZSL its Write Zeroes are at most MDTS. Linux 7.1 reads NPDG; 7.0, Ubuntu 26.04's kernel, does not.
- QEMU's NVMe device reports VS 1.4, both commands in ONCS, DLFEAT 09h and NUSE equal to NCAP.

What macOS gives, from fcntl(2) and getattrlist(2), measured on macOS 27.0 and 27.0.1:

- `F_PUNCHHOLE` replaces a range with a hole that reads zeros, without changing the file's size. Offset and length
  must be multiples of the volume's block, 4096 on APFS, or it fails with EINVAL. A range past the end of the file
  succeeds and keeps its size. A read-only descriptor gets EPERM.
- A volume that supports `F_PUNCHHOLE` sets `VOL_CAP_INT_PUNCHHOLE` in its interface capabilities. APFS sets it.
  ExFAT, FAT32 and HFS+ do not set it, and answer every punch with ENOTTY; ExFAT allocates a file's whole size.
- `st_blocks` drop by the range at once, also over pages not yet synced, and the bytes beside it stay. 256 MiB
  fragmented every 4 KiB and shared with a clone punched in 79 ms.
- On a clone the hole takes the blocks out of that file only. The volume gets them back once no clone or snapshot
  holds them. On a volume with 1.8 MB free, 2048 punches over a clone's shared blocks succeeded.
- APFS takes 16 KiB for a 4 KiB write into a hole, and fills 4 KiB holes again when the blocks around them are
  rewritten. A 1 MiB hole stays.
- Writes into a punched range fill the gaps between them as [ADR-0053](0053-disk-image-copies-take-the-clone-work.md)
  measured for sparse writes: once written back, on a sync or by itself, a gap under 16 MiB between two writes takes
  its blocks again. On macOS 27.0.1, after a punch of 512 MiB, 16 writes of 4 KiB in it took 15 MiB when 1 MiB
  apart, 120 MiB when 8 MiB apart, also within 40 s without a sync, 225 MiB when 15 MiB apart and 256 KiB when 20 MiB
  apart.
- `ATTR_CMNEXT_PRIVATESIZE`, what a file holds alone, took 0.4 to 2.5 s on a 64 GiB Windows image; `stat` takes
  microseconds.

Since [ADR-0052](0052-nvme-resets-without-waiting-for-the-host.md) every transfer moves through a buffer of the I/O
thread with `pread` and `pwrite`, and a write a reset left running registers its blocks so that a later command on
them waits for it. [ADR-0053](0053-disk-image-copies-take-the-clone-work.md) put the root disk's size and allocated
bytes, from one `stat`, in `MachineInfo` for its fragmentation check, which only `vm info --json` and `vm_info`'s
structured content showed, not the text or the library.

## Decision

1. **Volumes.** At open the engine reads the capabilities of each writable disk image's volume with `fgetattrlist`.
   A disk whose volume sets `VOL_CAP_INT_PUNCHHOLE`, valid and on, deallocates in blocks of the volume, `f_bsize`.
   Read-only disks and those on ExFAT, FAT or HFS+ do not, and the worker says so once in its log for a writable one.
   Whether a controller offers deallocation is fixed when the machine starts, and a restore of its saved state keeps
   what the guest read.
2. **Identify.** ONCS offers Write Zeroes always and Dataset Management on a controller that deallocates. DLFEAT is
   09h there and 01h elsewhere. NSFEAT stays 0: the namespace is not thin provisioned, NUSE equals its size, and it
   gives no granularity, so the write hints guests read stay as before. Windows sees an SSD with TRIM, as on a PC. The
   version stays 1.4 with no processing limits and no Deallocated or Unwritten Logical Block error.
3. **Dataset Management.** A controller that does not offer it answers Invalid Command Opcode. Without AD the command
   completes at once. With AD the controller copies the range list while it takes the command, then:
   - skips a range of length 0, and fails the whole command with LBA Out of Range, before anything is deallocated,
     when one range goes past the namespace, checked without overflow;
   - sorts and joins the ranges, so pieces that make up whole blocks free them;
   - rounds each inward to the volume's block, except an end at the namespace's last byte, which rounds up;
   - on the queue's I/O thread, registers the blocks from the first range's start to the last one's end as a write
     ([ADR-0052](0052-nvme-resets-without-waiting-for-the-host.md) point 4), then punches each range in order. A range
     the volume cannot punch (ENOTSUP, ENOTTY, EINVAL, ENOSPC, EDQUOT) keeps its data and the command succeeds; the
     worker logs it once. EIO and other errors fail the command with Internal Error, and the ranges after it are not
     punched. A punch never holds the machine. With the write cache off the command completes after an
     `F_FULLFSYNC` that starts after the punches, which waits for room as any sync does.
4. **Write Zeroes.** The range is checked as for a write, without MDTS. A read-only disk answers Write Fault. With
   DEAC, on a controller that deallocates, the whole blocks become a hole and the parts of blocks at either end are
   written with zeros; if the punch does not go through, the whole range is written. Without DEAC the range is written
   with zeros and keeps its blocks, as the host asked. The zeros come from one buffer of 1 MiB, in writes of up to
   1 MiB, through [ADR-0046](0046-hypervisor-disk-io.md)'s writes: they register their blocks, take the write share,
   count as written for [ADR-0060](0060-stops-wait-for-windows-servicing.md), and a full volume holds them and pauses
   the machine. FUA or a write cache that is off waits for an `F_FULLFSYNC` that starts after the last write, or after
   the punch when the hole took the whole range.
5. **Off the vCPUs.** Both commands run on the controller's I/O threads as other I/O commands do. A snapshot waits
   for them, a reset drops those not yet started, a punch a reset left running is a write later commands on its
   blocks wait for, and a stopping machine waits for those running. A punch that takes 5 seconds or more on the host
   is logged as a slow transfer is. A hole in blocks a snapshot or a clone shares frees nothing on the volume until
   that file lets them go, and the snapshot keeps its data.
6. **What a disk takes.** `vm info`, `vm_info` and the library show, for a machine in the library on either engine,
   its disk's size and the bytes its image holds (`st_blocks`), in the unit the disk's size is set in: 'Its disk takes
   12.4 of 64 GiB on the Mac.', and '64 GB (12.4 GB on this Mac)' in the library's Disk row, as Finder's Get Info puts
   a file's size beside what it takes. `vm info --json` and `vm_info`'s structured content carry the bytes. They show
   no figure for what snapshots or clones share: that costs `ATTR_CMNEXT_PRIVATESIZE`, too slow for a call this many
   paths make. What deleting a snapshot frees is ST-06's.
7. **Measuring.** `IntegrationTests.HypervisorEngine.returnsTrimmedBlocksToTheMac` runs Ubuntu on the engine with a
   sparse data disk and a disk on ExFAT. Write Zeroes with DEAC frees its blocks and without DEAC keeps them, both
   reading zeros; after a 1 GiB file is deleted, `fstrim` takes at least 900 MiB out of the image while another file
   keeps its checksum; the ExFAT disk offers no discard. The Windows suite's `trim` step writes 5 GiB on C: and finds
   each file's clusters in `disk.img` from `fsutil file queryextents` and the partition's offset. It deletes the 4 GiB
   file with delete notifications off, which leaves more than 3.5 GiB of its clusters holding data, and turns them on.
   After `Optimize-Volume -ReTrim`, the file's clusters that NTFS still has free, from the volume's bitmap
   (`FSCTL_GET_VOLUME_BITMAP`), hold at most 64 MiB. With them on, the 1 GiB file's free clusters hold at most 64 MiB
   after its delete and again after another retrim, the roadmap's measure for WE-06. Windows takes freed clusters again
   as it writes, so only those it left free bound what TRIM did. `du` of `disk.img` before that delete and after the
   retrim, and what `vm info` shows, go in the step's notes and are not checked: after a punch what the image takes
   follows where the guest writes next, and APFS fills the gaps under 16 MiB between those writes, so the image can
   grow back faster than Windows writes, also once it stopped growing for 10 s. A file it kept reads back with its
   SHA-256 past Windows' cache; `fsutil` shows 'Trim Supported' and 'Not Thinly-Provisioned', Windows an SSD with
   provisioning type Fixed, and the System log has no storage or NTFS event.

Not taken:

- Matching the file system's name to decide, which says nothing about the call.
- A punch of length 0 at open as the probe: it gives the same answer on the volumes measured, but fcntl(2) does not
  say what a length of 0 does, and getattrlist(2) documents the capability.
- NSFEAT bit 4 with NPDG and NPDA: the write hints Windows and Linux read would change with it, NTFS clusters and ext4
  blocks are 4 KiB and aligned, and Ubuntu 26.04 ignores NPDG. In the last 64 KiB of the worker's log of a run of
  the `trim` step on a clone of the Windows base and the checks by hand after it, Windows sent 456 commands of up to
  62 ranges, 100.5 GiB in all, every range in whole 4 KiB blocks: rounding dropped nothing, where more than 1% would
  have called for the hint.
- Thin provisioning (NSFEAT bit 0, NUSE below NCAP): no PC drive is one, and Windows would add slab consolidation.
- VS 2.0 for DMRL, DMRSL and DMSL, which brings other mandatory changes for nothing the guests need.
- Writing zeros through the I/O thread's buffer of 128 KiB, which would take 256 writes for Write Zeroes' 32 MiB.
- Splitting a range into smaller punches. On a calm host a retrim held Windows' writes at most 216 ms. Under load a
  punch's time follows the host's own I/O: on a bench at load 17 to 22, with 60 ranges of 1 MiB or 64 KiB per
  command, a write to the image waited for the punch in progress, and a 4 KiB read alone took up to 3.5 s.

## Consequences

- Space a guest frees leaves the disk image, and the Mac's volume gets it back once no snapshot, clone or APFS
  snapshot holds those blocks. Windows trims as NTFS deletes and retrims each week; a Linux guest trims as its
  distribution sets it up, with the `discard` mount option or `fstrim.timer`.
- Windows sees 'Trim Supported' and an SSD, not a thin provisioned drive.
- Holes of 4 KiB can fill again when the blocks around them are rewritten, and a 4 KiB write into a hole takes
  16 KiB, so scattered small TRIMs give back less than they name. Large frees come back whole, until the guest writes
  into them: its writes there fill the gaps under 16 MiB between them, so what `vm info` shows climbs back faster than
  the guest writes, until it trims that space again, as Windows' weekly retrim does.
- Guests get no deallocation granularity, so they send what their file systems free; pieces smaller than a block free
  nothing.
- On a machine with snapshots or clones, including the session snapshots
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 10 takes on a machine an agent drove, trimming
  lowers what `vm info` shows before the Mac gets the space; ST-06 shows what deleting each snapshot frees.
- Disks on ExFAT or FAT get no TRIM and stay fully allocated. A volume that sets the capability yet refuses a punch
  keeps TRIM offered and frees nothing; the worker logs it once.
- A machine restored onto a volume that cannot punch keeps Dataset Management as its guest saw it, and the ranges
  keep their data.
- A punch is one call on the I/O thread for each range, and writes to the image wait while it runs. Tens of GiB of
  fragmented shared blocks in one command could take seconds against Linux's 30-second timeout; the slow-transfer
  line in the worker's log shows one.
- Machines on Virtualization.framework show their usage too; whether its virtio block device passes discards on is
  that framework's, and not measured here.
- A host crash before the guest's next Flush can lose a hole, so those blocks read their old data, as the volatile
  write cache allows.
