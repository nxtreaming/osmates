# Spike S4: live snapshots under disk load, and their cost

- Date: 2026-10-07
- Host: macOS 27.0 (26A428), Apple M4 Pro with 24 GB, Xcode 27.1; APFS internal SSD
- Guests: the Alpine test guest (kernel 6.18.55) on a 4 GiB ext4 disk; macOS 27.0.1 (8 GiB, logged in)
- Repeatable check: probes in [`probes/s4`](probes/s4); the test guest's `osmates.disk`, `osmates.load` and
  `osmates.fill` options
- Decision: [ADR-0013](../adr/0013-live-snapshots.md)

## Question

The research proposed live snapshots as pause → `saveMachineState` → stop → `clonefile` of the disk →
`restoreMachineState` → resume. It had measured that only on a nearly empty VM, and it had not checked whether the
disk is consistent while the guest writes to it.

- Is a snapshot of a guest under write load consistent, both with its memory and on its own?
- How long does the guest stop, as its memory fills up and for a real macOS desktop?
- Is the stop/restore step needed at all?

## Method

- **Devices.** `validateSaveRestoreSupport()` was checked for every device OSMates uses:
  - serial console;
  - NAT and vmnet networks;
  - virtio block disk;
  - virtio-gpu;
  - USB keyboard and pointer;
  - entropy.
- **Load.** The test guest gained a virtio disk with ext4 and a load mode that, in a loop:
  1. writes a 1 MiB file of random data;
  2. writes its SHA-256 next to it;
  3. runs `sync`;
  4. reports the file's sequence number.

  A fill mode dirties a chosen amount of memory with random data.
- **Check.** A check mode boots on a copy of a disk, runs `e2fsck -fy`, then verifies every file against its
  SHA-256.
- **Linux probe.** The probe boots the guest with the load running. The disk uses `synchronizationMode: .full`.
  It then:
  1. takes a snapshot, by one of two methods:
     - **restart:** pause, save, stop, clone, restore into a new `VZVirtualMachine`, resume;
     - **fsync:** pause, save, `F_FULLFSYNC` on the disk image, clone, resume the same machine;
  2. lets the load continue, and clones the disk while the guest writes (a crash-consistent copy);
  3. reverts to the snapshot: stop, clone the snapshot disk back, restore into a new machine, resume;
  4. checks three disks in a second VM: the snapshot's, the reverted one after more writes and a hard stop, and
     the running copy.
- **macOS probe.** The same snapshot (fsync method) and revert, on the macOS guest with Terminal, TextEdit and Notes
  open. It checks over SSH that the guest is the same boot and that a file written after the snapshot is gone.

## Results

### Device support

Every device OSMates uses supports save and restore.

### Consistency (Linux guest writing about 60 synced files a second)

| Disk | e2fsck | Files checked | Damaged | Newest file |
|---|---|---|---|---|
| Snapshot disk, restart method | journal recovered, nothing else to fix | 19 | 0 | 19 = the last sequence the guest reported before the pause |
| Snapshot disk, fsync method | the same | 18 | 0 | 18 = the same |
| After a revert, more writes and a hard stop | the same | 399 / 389 | 0 | the latest |
| Copy cloned while the guest was writing | the same | 34 / 33 | 0 | about the last reported |

After every revert, the guest went on to write the next sequence number after the snapshot, which shows that
memory and disk were restored together. The snapshot disk of every run whose check was recorded (eight runs,
including those with filled memory) gave the same verdict.

### Cost

Linux guest with 8 GiB of memory, of which some was filled with random data (fsync method unless noted):

| Memory in use | Save (the guest is paused) | State file | Revert (stop, clone, restore, resume) |
|---|---|---|---|
| almost none (4 GiB guest) | 0.76–0.80 s | 70 MiB | 0.46–0.47 s |
| 1 GiB | 1.89 s | 1.2 GiB | 1.83 s |
| 4 GiB | 2.71–3.26 s | 4.5 GiB | 4.60–6.10 s |
| 4 GiB, restart method | 2.78 s, once 11.8 s; plus 4.5–5.0 s to restore | 4.5 GiB | 5.86–7.39 s |
| 6 GiB | 3.56–4.80 s | 6.7 GiB | 16.7–21.7 s |

- **Flushing.** `F_FULLFSYNC` took 0.01–0.64 s, and `clonefile` under 0.01 s.
- **Restart method.** It adds the stop and the restore, up to 5 s with 4 GiB in use.
- **Large states.** Reverting 6 GiB slowed down sharply. With 8 GiB in the guest, 24 GB in the host and the state
  file in the page cache, reading the state back is limited by host memory.
- **Outliers.** One 11.8 s save happened when the volume had 30 GB free; it did not recur after space was freed.

macOS 27.0.1 guest with 8 GiB, logged in, with Terminal, TextEdit and Notes open (about 7 GiB of pages in use):

| Step | Result |
|---|---|
| Pause and save | 2.69 s, state file 2.6 GiB |
| `F_FULLFSYNC` and clone of the 64 GiB disk and the auxiliary storage | 0.01 s |
| Resume | immediate; SSH answered at once |
| Revert | 3.77 s; SSH answered 1.18 s later. Same `kern.boottime`, and a file written after the snapshot was gone. The desktop came back with its windows |

One boot of the macOS guest, after a forced stop, did not reach SSH or the desktop within 10 minutes. No
screenshot was taken then; the next boot was ready in 30 seconds.

## Conclusions

1. **Go: live snapshots are consistent under write load.** A snapshot taken while the machine is paused keeps
   memory and disk together and keeps every file the guest had synced. Restored from its disk alone, it needs
   only a journal replay, like a power cut. A disk cloned while the guest runs is crash-consistent.
2. **The stop/restore step is not needed.** Pausing, saving, flushing the image with `F_FULLFSYNC`, cloning and
   resuming the same machine gave the same results. It saves the stop and the restore, half a second for a small
   guest and seconds for a large one. The guest stops for about the time of the save: around 0.8 s plus 0.5 s for
   each GiB in use.
3. **Memory is the cost.** A memory snapshot is as large as the memory in use: 2.6 GiB for an idle macOS desktop,
   and up to the whole guest. Disk snapshots cost nothing until the disk changes. So memory should be opt-in,
   with disk-only snapshots as the default (`include_memory=false`). Restoring a very large state
   on a busy host can take tens of seconds.
4. **Time.** After a revert, the guest's clock is as old as the snapshot. The guest agent should set the time
   after a revert.

## Follow-up work

- **Product (phase 1):** done. Machines have bundles (ADR-0014), and `osmates snapshot` and the MCP tools take and
  revert snapshots as ADR-0013 describes. `IntegrationTests.Snapshots` checks from inside the guest that a memory
  snapshot resumes the same boot with the disk as it was, and that a disk snapshot boots the old disk.
- **Measure:**
  - with a GNOME guest, to compare its memory profile with the macOS desktop's;
  - with ASIF disks;
  - with the disk on an external volume.
- **Time:** set the guest's clock after a revert (guest agent).
- **Feedback:** find out why one macOS boot hung, the next time it happens, with a screenshot.
