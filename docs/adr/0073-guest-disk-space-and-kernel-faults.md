---
status: accepted
date: 2026-10-24
---

# ADR-0073: Machines keep room on their volume, devices never hold a vCPU on the host's disk, and a guest kernel's panic stops its machine

## Context

The engine holds a write that fails with ENOSPC or EDQUOT, pauses the machine and goes on once there is room
([ADR-0046](0046-hypervisor-disk-io.md)), as QEMU does by default (`werror=enospc`). A machine on
Virtualization.framework has no such path:

- The framework does its own disk I/O. `VZVirtualMachineDelegate` reports a guest's stop, a stop with an error and a
  lost network attachment, nothing about storage. `VZDiskImageStorageDeviceAttachment` has no delegate.
- virtio-blk answers a request with OK, IOERR or UNSUPP. A guest can only see a full host volume as an I/O error: ext4
  remounts read-only, or the guest hangs.
- APFS takes room for a write into a hole when it is made, but an overwrite of blocks a clone or snapshot shares fails
  only at the next `fsync` or `F_FULLFSYNC` (ADR-0046), and free space falls for it up to about 300 ms after the
  write that caused it. Shared blocks are the usual case: a Linux machine's disk is a clone of its
  cloud image (ADR-0015), and copies keep sharing blocks after their split
  ([ADR-0053](0053-disk-image-cloning-and-compaction.md)). The framework syncs a disk image when the guest flushes
  it; ext4 flushes at least every 5 seconds.

A Mac's free space can swing fast: other programs' files took one from 71 to 13 GB in 20 minutes. Nothing checked
for room before a start, a clone or a snapshot; only creations and compactions did
([ADR-0047](0047-library-window-and-machine-creator.md), ADR-0053), against the capacity for important use, which
counts space macOS expects to purge without saying when it does.

The engine's PL011 wrote each byte the guest stored to `serial.log` with its own blocking `write(2)`, on the vCPU
thread that stored it. Under host disk contention a `sample` found vCPU 0 in `PL011.write` in 1842 of 2505 samples,
1578 of them in `write`. Linux holds the port lock with interrupts off while it feeds the UART, so Debian logged a hard
LOCKUP in `uart_start` from `n_tty_write`, soft lockups and RCU stalls, and Debian and Ubuntu missed their boot marks.
The engine's USB mass storage read the disc with `pread` on the vCPU thread that rang the doorbell, under the
controller's lock, with the keyboard, the tablet and the agent's serial port behind it. On Virtualization.framework
the console went to a file handle the framework writes, and Linux's hvc console over virtio-console spins, with the
port's lock held and interrupts off, until the host takes each buffer back.

A macOS guest did not shut down at Virtualization.framework's `requestStop`: on 2026-10-20 and 25 `vm stop` of a
library macOS machine, running or paused for room, pressed the power button and cut the machine 30 seconds later, as
its agent answered `power/off` with -32007 (ADR-0049 point 2).

Linux machines on Virtualization.framework logged no kernel messages to `serial.log`: their images send the kernel
console to a VT and `ttyAMA0`, or name none ([ADR-0015](0015-linux-machines-from-cloud-images.md)). A guest whose
kernel panics and stays down hangs there, and the host sees only an agent that stopped answering. Kernel messages
also carry text that unprivileged processes choose: a path in the executable-stack warning, the task name in an
unhandled exception.

Three projects report that a Linux guest whose kernel uses 4 KiB pages loses memory on macOS 26.6 and 27 after it reads
its disk through the raw block device and the Mac then compresses or swaps the guest's memory, but only when the disk
is attached in the framework's caching mode `automatic`, its default, or `uncached`; with `cached` none faulted. One of
them counted 26 of 26 runs with `automatic` and 0 of 39 with `cached`. OSMates attached writable disks `cached`
already, and read-only disks, the seed among them, with the default. Debian 13 ships `linux-image-arm64-16k`; Fedora
does not ship one; a 16 KiB kernel loses Rosetta for Linux. Point 9's control row reproduces the loss (5 of 8 runs
with `automatic` disks); its product rows have not run yet.

## Decision

1. **Room a Virtualization.framework machine keeps.** The worker reads `statfs`'s `f_bavail` for each volume that holds
   one of the machine's writable files, its writable disks, variable store or auxiliary storage and the folder of its
   identifier, every 250 ms, on a queue of its own at user-initiated QoS, one read at a time. The machine pauses when a
   volume has less than its reserve: 4 GiB, or twice what that volume lost in the last 2 seconds if that is more,
   worked out again at each reading. It continues once the volume has had its reserve plus 2 GiB for 3 seconds, so a
   fast writer elsewhere holds it only while it writes. Of the 4 GiB, 2 cover the guest's shutdown and what it writes
   between two readings; 2 cover overwrites of blocks a snapshot, a clone or the cloud image shares, which `f_bavail`
   shows up to about 300 ms after the write. `IntegrationTests.VolumeRoom.chargesOverwritesOfSharedBlocks` measures
   that lag and fails past about 1 second, the most 2 GiB covers at 2 GB/s. Raw free space is read, not the
   capacity for important use. The rule is `VolumeWatch` in the domain, with its constants in `HostRoom`.
2. **The hold and its reason.** `VirtualizationMachine` keeps its holds in `FrameworkHolds`: the volume's, the
   person's ([ADR-0048](0048-the-machine-window.md)) and a snapshot's. It calls `pause()` while one holds a running
   machine and `resume()` once none does, after a start, a restore and a snapshot, and reports the reason that
   outranks the others: the volume's, then the person's; a snapshot is no reason. The time paused leaves the agent's
   deadlines as before (ADR-0053). The reason is `volumeLow`: "the volume holding <path> is nearly full; the machine
   continues once it has <N> free, not counting purgeable space", with the first writable file on the volume that ran
   low first and N the reserve plus 2 GiB once nothing writes fast. Everything ADR-0046 point 10 says of a machine the
   host holds applies: `paused` with the reason in `vm list`, `vm info`, `vm events`, their MCP tools, the library and
   the window ("Paused: the Mac's disk is nearly full", "It continues by itself once the Mac's disk has <N> free.
   Finder's figure also counts purgeable space."), refused input, guest requests, snapshots and resume, the guest's
   clock set after the pause. The engine keeps `volumeFull` at the failed write. A guest request is refused at its
   start, and so is a wait for the agent: `vm exec`, an exec job, `osmates run`, `vm start --wait agent`, ssh and
   `workspace diff` of a stopped machine end at once with the reason, as a start sent again that would run a new program
   does; such a diff stops the machine it started, which keeps its workspace as before. Requests about a program the
   guest may run wait for it ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) point 7).
   `volumeFull` and the TPM's hold refuse the same way, since only the Mac's room or the TPM's save ends them. The
   person's pause, which the person ends, and a snapshot's hold keep ADR-0071's wait, which stands still through them
   (`PauseReason`'s `refusesWaitsForTheGuest`).
3. **Stopping a machine paused for room.** The reserve is there for the guest's shutdown. `vm stop`, `vm_stop` and the
   worker's Quit lift the volume's hold, with the person's, for the rest of the shutdown's grace, once per stop, also a
   hold that comes while the guest shuts down, and the window's Shut Down for the 2 minutes its notice shows, through
   `RunningMachine.resumeForShutdown(within:)`; the guest is then asked as
   [ADR-0049](0049-shut-down-through-the-guest-agent.md) does, again if the hold ended the wait for the agent's answer.
   While lifted the volume is read every 50 ms, and the hold comes back under 512 MiB, or under twice what the volume
   lost in the last second if that is more; a stop then turns the machine off as by a power cut, naming the volume. A
   volume already that low refuses the lift: the stop cuts at once and the window's Shut Down is refused. A guest still
   running when the window's 2 minutes end is paused again, and so is one the person pauses meanwhile, for room. A
   stop's lift ends with its grace and, like the grace, leaves out a sleep of the Mac; a guest still running then is cut
   with "The guest did not shut down within 30 seconds", though the lift's end has held it again.
   `PauseReason.letsTheGuestShutDown` is true for the person and `volumeLow`, false for `volumeFull` and the TPM; the
   engine refuses the lift, so `volumeFull` keeps ADR-0046's power cut. The macOS agent answers `power/off` once it
   knows it can shut macOS down, as root, and runs `shutdown -h now` after the answer is out, from the thread that sent
   it: launchd ends every process for the shutdown, apps without asking to save, as Windows' close at `power/off`, and
   the agent with them, before an answer it would send after. An agent not running as root answers with an error, and
   the host presses the power button. A `shutdown -h now` that fails after the answer is only in the agent's log, and
   the stop goes on as for a guest that said yes and runs on ([ADR-0049](0049-shut-down-through-the-guest-agent.md)
   point 4). Windows' agent keeps its order, since `InitiateShutdownW` returns before Windows ends the services. Linux's
   agent still answers -32007, and the window's Shut Down stays a press.
4. **Room before an operation.** `osmatesd` checks the library volume's free space, the quantity point 1 reads, on both
   engines, before it starts a library machine, clones it, also for a throwaway run, or snapshots it, also for the
   snapshot a revert takes first ([ADR-0079](0079-snapshots-and-machine-settings.md)), and after a revert that starts it
   has swapped the files, so that the old ones count once the trash lets them go:
   - each needs the reserve plus 2 GiB, 6 GiB, the point a paused machine continues at, so that it does not pause
     right away, and since after a clone or a snapshot every write of the source takes new room;
   - a snapshot with memory also needs ADR-0064 point 14's room for important use, the machine's memory and 1 GiB, the
     same rule the worker checks again.

   A check that comes up short waits for the library's trash for up to 2 minutes, as a creation does (ADR-0053). A
   refusal names the volume, what it has, what the operation needs and how much to free: "Macintosh HD has 4.3 GB free,
   not counting purgeable space, and starting the machine needs 6.4 GB so that it does not pause for room. Free 2.1 GB
   and try again." A revert refused this way leaves the machine reverted and stopped; one whose snapshot first is
   refused is not reverted. A machine started from a spec file is not checked. A macOS installation, which
   `VZMacOSInstaller` drives without a pause, is not watched; it fails naming the volume when it ends with the volume
   under its reserve, and its machine has no console.
5. **Console logs.** A `ConsoleLog` port in `OSMatesApplication`, implemented by `FileConsoleLog` in `OSMatesStorage`,
   takes the guest's bytes into memory and writes them to `serial.log` on a thread of its own at the default QoS. An
   append never waits for the file. It hands each line, split at CR and LF and cut to 1 KiB, to the machine on the
   appending thread, then keeps up to 1 MiB for the file; what comes past that, what the volume refuses and what a
   run writes past 64 MiB is dropped from the file, and the file gets "[OSMates dropped <N> bytes of console output:
   <reason>]" before the next bytes, the worker's log a line for each episode. The machine closes its log after its
   devices stop and before it reports `stopped`, waiting at most 2 seconds, never on the main thread. The engine's
   PL011 appends and returns. On Virtualization.framework the virtio console writes into a pipe that the worker drains
   into the log at user-initiated QoS, so the framework never waits for the volume.
6. **Devices off the vCPU threads.** On the engine no device touches a file on a vCPU thread. The console appends
   (point 5). The USB mass storage reads the disc on a reader thread, `usb-storage`, 1 MiB at a time: while a READ's
   data is on its way it answers the bulk IN endpoint with NAK, and it wakes its port once it has the data, as the HID
   devices do with input; a reset, a mass storage reset or a new command drops a read in flight, and a restore reads
   again from the saved data phase. The TPM, NVMe, virtio-fs and the agent's serial link already work on threads of
   their own. What still waits for the disk on a vCPU thread is memory: a store to a page of the firmware's variable
   store, or to guest RAM, that macOS paged out comes back from the disk first.
7. **Kernel console on `hvc0`.** A Linux machine's cloud-init seed adds a per-instance script that puts
   `console=hvc0 console=tty0` on the kernel's command line in place of the image's `console=` arguments, with the
   first of these tools the image has:
   - `grubby`, as Fedora has it, for every installed kernel.
   - `update-grub`, as Debian and Ubuntu have it, after `/etc/default/grub.d/90-osmates-console.cfg`, which
     `grub-mkconfig` sources after the image's settings and which takes `console=` out of `GRUB_CMDLINE_LINUX` and
     `GRUB_CMDLINE_LINUX_DEFAULT` before it appends them.
   - openSUSE's `pbl` (perl-Bootloader), which knows the image's boot loader, GRUB, GRUB with Boot Loader
     Specification entries or systemd-boot, from `/etc/sysconfig/bootloader`: `--del-option console`, then both
     consoles as one `--add-option`, as `pbl` keeps one value for each key, an `--add-option` for each size, and
     `--config`, which makes the menu or entries. Leap 16.0's and Tumbleweed's cloud images name `grub2-efi`.
   - systemd-boot's `kernel-install add-all`, where `bootctl is-installed` says so, after `/etc/kernel/cmdline`: the
     line from that file, `/usr/lib/kernel/cmdline` or `/proc/cmdline`, the order `kernel-install` reads them in,
     without `console=` and the boot loader's `BOOT_IMAGE=`, `initrd=` and `systemd.machine_id=`, with the arguments
     last.
   - `grub-mkconfig` or `grub2-mkconfig` alone, whose upstream reads only `/etc/default/grub`: the same settings file,
     a line at the end of `/etc/default/grub` that sources it, and the tool with `-o` and the menu the image boots,
     `/boot/grub/grub.cfg` or `/boot/grub2/grub.cfg` after the tool's name. An image without that menu is left as it
     is, so a menu no loader reads is never written.

   A clone is a new instance of a disk that has the arguments already, so the GRUB ways make no menu while the settings
   file is unchanged and the menu is newer than it and `/etc/default/grub`, and the systemd-boot way makes no entries
   while `/etc/kernel/cmdline` holds the line; `pbl` makes its menu again. An image with none of these tools is left as
   it is, with nothing frozen. Alpine's is one: its Limine has no tool for its command line, as `limine-efi-updater`
   only copies the loader and the image's `limine.conf` is written once when it is built, so an Alpine machine keeps
   the image's console. The arguments take effect from the second boot. The image's other arguments stay: openSUSE's
   `quiet` keeps every kernel message less severe than an error, the banner among them, off every console, and a
   panic still reaches the log. `tty0`, the last console and the only VT one, is `/dev/console`, so the window keeps
   the boot messages and emergency shells. The VT console takes the index of the first `tty` entry on the line, so
   Ubuntu's `console=tty1`, left in place, would make it `tty1`.
8. **Guest kernel faults.** Both engines hand the console's lines to `GuestKernelFault`, in the domain. It splits
   lines at CR and LF, removes escape sequences and looks for Linux's own strings only right after the line's first
   printk timestamp, or at its start when it has none, with the format the kernel prints after them, so that text a
   process chooses, a path or a task name of at most 15 characters, cannot make one:
   - a panic: `Kernel panic - not syncing: `, and its end, `---[ end Kernel panic - not syncing: `;
   - an oops: `Internal error: <text>: <16 hex digits> [#<n>]`, `Unable to handle kernel <text> at virtual address `,
     `kernel BUG at <file>:<line>!`, `BUG: Bad page state in process `, `BUG: Bad page map in process `;
   - a disk error: `<text> error, dev <name>, sector <n>`, `Buffer I/O error on dev `, `EXT4-fs error (device `,
     `EXT4-fs (<name>): Remounting filesystem read-only`, `BTRFS: error (device `, `BTRFS error (device `,
     `BTRFS critical (device `.

   A panic is an event, "the guest's kernel panicked: <message>". The kernel prints the end line only when it stays
   down, after a crash kernel or a reboot it was set to do; then OSMates turns the machine off, also during a stop,
   and reports `failed`: "The guest's kernel panicked: <message>. OSMates turned the machine off." A machine that stops
   by itself after a panic line, as a Virtualization.framework guest that reboots does, ends `failed` with the same
   message; on the engine a guest's restart after a panic is the guest's own. An oops or a disk error is an event, and
   the machine runs on, as a PC does. Soft lockups, hard lockups and RCU stalls, which a busy host causes, are not
   faults. A message is cut to 200 printable characters, and a machine reports at most one fault of a kind every 10
   seconds, one panic and one end a run of its guest. Root in the guest can still print these strings through
   `/dev/kmsg`, as it can power the machine off.
9. **Every disk cached, and the memory-pressure check.** A Virtualization.framework machine attaches every disk, read-only ones
   and the seed too, with `cached` and `.full` synchronisation. `IntegrationTests.GuestMemory`, run only with
   `OSMATES_MEMORY_PROBE=1`, makes each catalog image an 8 GiB, 2-CPU machine and, from its second boot, runs it 8
   times, `OSMATES_MEMORY_PROBE_RUNS` otherwise, each from a fresh start:
   - the guest fills a 3 GiB tmpfs with 2.5 GiB of random data and 200,000 files, records their SHA-256, and reads the
     first 4 GiB of its root disk through the raw block device;
   - after 20 idle seconds the test allocates and fills memory with random data, 256 MiB at a time, until
     `footprint --swapped` shows at least 3 GiB of the machine's process compressed or swapped, then frees it all;
   - the guest checks its data and its kernel log, and the machine's events are read for point 8's faults.

   A fourth row, the control, runs Ubuntu with its disks attached `automatic`, through a Debug worker's
   `TestAutomaticDiskCaching`; it has to lose memory, or the probe does not reproduce the report and the memory-loss question remains unresolved. A
   squeeze allocates at most what `vm_stat` shows free, inactive, speculative and purgeable, less 2 GiB and at most 16
   GiB, for at most 2 minutes, and ends at once at critical memory pressure or after 10 seconds of warning pressure. A
   run starts only when nobody has used the Mac's keyboard, mouse or trackpad for 10 minutes, after 2 minutes without a
   pressure event and with a budget of at least 5 GiB; after an hour without that it is skipped. One machine runs at a
   time, and a row starts no run that could end past 3 hours, so that the Mac is available between images. A run whose
   squeeze pushed out less than 3 GiB does not count, nor does a run skipped for want of a calm Mac; a row ends at its
   third short run or its third skipped run. A run faults on a kernel fault of point 8, a wrong SHA-256, or an agent
   silent for 2 minutes. An image with fewer than 8 counted runs leaves the memory-loss question unresolved with its numbers. Follow-up, if a
   product row faults with every disk cached: rows for Debian 13 with its 16 KiB kernel and Ubuntu 26.04 on the engine
   are added and run 8 times each, and then:
   - new Debian machines install `linux-image-arm64-16k` at their first boot and make it GRUB's top entry
     (`GRUB_TOP_LEVEL`), so it runs from their next start without an extra restart, and drop the cloud kernel then;
   - Ubuntu and Fedora get a warning when created, in the CLI, MCP and the creator;
   - the probe becomes a `withKnownIssue` canary, which fails once macOS stops losing the memory.
10. **Test hooks.** A Debug build of the worker observes `TestVolumeReserve`, a dictionary of machine identifiers to
    bytes, which replaces the 4 GiB base of that machine's reserve, read again once a second, so that suites pause a
    machine on the Mac's own volume without filling it; and reads `TestAutomaticDiskCaching`, the machines whose disks
    the probe's control row attaches `automatic`. `TestSerialPortIDs` ([ADR-0057](0057-device-ids.md)) is the
    precedent. Release builds have neither.

## Consequences

- A Virtualization.framework machine waits instead of failing its guest's I/O when its volume runs low, and goes on
  by itself. It pauses with 4 GiB or more left, while Finder may still show more, which includes purgeable space.
- A writer faster than about 8 GB a second, or overwrites of shared blocks charged later than the test measured, can
  still reach ENOSPC inside the reserve; the guest's I/O errors then show as events from point 8 instead of nothing.
- `vm stop` of a machine paused for room, before the stop or during it, usually shuts the guest down cleanly. The
  window's Shut Down does so for a hold present when it is pressed; a hold that comes during that shutdown pauses the
  guest again.
- `vm stop` shuts a macOS guest down through its agent, running or paused for room; one without the app's agent is
  still cut after 30 seconds.
- Starting, cloning or snapshotting a library machine with less than 6 GiB free is refused, with the amount to free;
  so is an agent's first lease of it, which starts with a snapshot
  ([ADR-0077](0077-agent-permissions-approvals-and-leases.md)).
- No device of the engine waits for the host's disk on a vCPU thread; a page macOS paged out still does. Console
  output written faster than the disk takes it is dropped from the file, not from the guest, and the file says so.
- A slow disc read leaves its USB transfer pending, as a slow drive does; Windows' storage stack waits for it.
- Linux machines on Virtualization.framework log kernel messages to `serial.log` from their second boot, and their
  kernel waits for the host to take each console write, as on any hypervisor with a virtio console. An image with none
  of point 7's tools, Alpine's among them, keeps no kernel log, and its panics stay silent.
- A guest kernel that panics and stays down ends its machine as `failed` within a second or two, with the message.
- The memory-pressure check runs on request only, overnight, while nobody uses the Mac.

## Alternatives
- Catching the framework's write errors: no API reports them.
- A virtio-blk device of OSMates' own through macOS 27's `VZCustomVirtioDevice`: every request through one serial
  queue, a macOS guest's boot disk and the framework's EFI would need it too, and saved states would carry it.
- Uncached disk images, where APFS would charge each write as it is made: every guest read would go to the SSD, and
  `uncached` is one of the modes the memory loss is reported with.
- A reserve from each disk's shared bytes (`ATTR_CMNEXT_PRIVATESIZE`): a snapshot shares the whole disk, so a
  machine with one would pause with tens of GB free.
- Pausing only at 0 bytes free: the framework's writes in flight and APFS's late charges would reach the guest first.
- The capacity for important use as the trigger or the start floor: it counts purgeable space, and a start that
  passed on it could pause at once.
- A second rule for a snapshot's memory: ADR-0064 defines it, and osmatesd checks it as the worker does.
- A resume point fixed when the machine pauses: a fast writer elsewhere would keep it paused with room to spare.
- A power cut for every stop of a machine paused for room, as on the engine: the reserve lets the guest save its work.
- Reading the guest's kernel log through the agent: after a panic no process runs.
- Turning the machine off at the first panic line, or setting `kernel.panic` or `panic_on_oops` in the guest: the
  guest's own crash kernel and reboot come after that line.
- Markers anywhere in a line: a path or a task name could forge a panic.
- A 16 KiB kernel for every distribution that has one, before the probe: it loses Rosetta for Linux, and `cached`
  disks are reported to keep the memory.
- A system-wide `memory_pressure -l critical` for the probe, or a squeeze up to critical pressure: both hold the whole
  Mac there.
- A reboot to move Debian to its 16 KiB kernel: on Virtualization.framework a guest's reboot ends the machine.

## Amendments

- Amends [ADR-0046](0046-hypervisor-disk-io.md) point 10: Virtualization.framework machines pause before their
  volume fills, and the engine's serial console no longer writes on a vCPU thread.
- Amends [ADR-0023](0023-optical-discs.md): the drive reads the disc on a thread of its own and answers NAK
  meanwhile.
- Amends [ADR-0049](0049-shut-down-through-the-guest-agent.md) point 5: a machine paused before its volume
  filled is shut down, not cut; and its point 2: the macOS agent takes `power/off` and runs `shutdown -h now`.
- Amends [ADR-0015](0015-linux-machines-from-cloud-images.md) points 5 and 6: every disk of a
  Virtualization.framework machine, the seed too, is attached cached, and Linux machines log their kernel
  console from their second boot.
- Adds room checks to the snapshots of [ADR-0013](0013-live-snapshots.md), with the one a revert takes first
  ([ADR-0079](0079-snapshots-and-machine-settings.md)) and an agent session's
  ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 10), and the clones and runs of
  [ADR-0033](0033-clones-and-runs.md), and checks the memory rule of
  [ADR-0064](0064-hypervisor-memory-and-suspend.md) point 14 in `osmatesd` as well.
- [ADR-0088](0088-growing-machine-disks-and-guest-volumes.md) adds the purpose
  `diskGrowth`, which needs the growth and what the host writes, through `checkRoom`'s `needing`.
- Point 7 is amended by [ADR-0079](0079-snapshots-and-machine-settings.md) point 13: the script then freezes
  and thaws the file system holding `/boot`, so that GRUB, which reads the disk without its journal, finds the
  new menu after a power cut or on a snapshot's disk alone.
- [ADR-0073](0073-guest-disk-space-and-kernel-faults.md): Point 3 was amended on 2026-10-27, where
  launchd ended the macOS agent before its answer went out: the agent answers `power/off` first and runs
  `shutdown -h now` after.
- Point 2 was amended on 2026-10-27, where `vm exec` on a Debian 13 machine paused for room was still waiting
  for its agent after 120 s: a wait for the agent and a start that would run a new program are refused with
  the hold's reason, which amends points 7 and 9 of [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md);
  the person's pause and a snapshot's hold keep their wait.
- Point 8 is amended by [ADR-0102](0102-guest-content-is-marked-and-bounded.md): a
  panicked machine's detail no longer quotes the kernel; it points to its `guestKernelFault` event and the
  console log, which hold the message.
- Amended by [ADR-0104](0104-shared-errors-and-recovery-actions.md): room is worded
  as what to free, a write that fills the volume says so, and a refusal while a machine is paused for room can
  work later.
- Point 1 is amended by
  [ADR-0110](0110-daemon-decides-app-delivers-notifications.md): osmatesd warns the
  person when the library's volume has less than the reserve plus 10 GiB free, and names the machines paused
  for room.
- Point 4 is amended by [ADR-0159](0159-machine-libraries-on-any-volume.md) on 2026-11-09: the room checks read the
  volume of the machine's own library, and a creation's the volume it is made on; the room warning still reads the
  startup volume.
- Point 7, 2026-11-22: the arguments are `console=<serial> console=tty0 systemd.tty.rows.<serial>=24
  systemd.tty.columns.<serial>=80` (`hvc0`, or `ttyAMA0` on the engine), from the seed's script, the kickstart and
  Agama's profile. A unit on the serial console with no size of its own asks the terminal for one with cursor position
  reports and waits for the answers (systemd.exec(5), `TTYRows=`); nothing answers there, and with the size on the
  command line (kernel-command-line(7)) systemd does not ask. `/dev/console` keeps no size, so tty0's stays its own.
  Whether this ends the installations that stopped right after that query is not proven yet.
- Point 7 is amended on 2026-11-22: a clone's new instance that finds the settings and a newer menu in place rebuilds
  no menu and skips the freeze, about 0.35 seconds of a run's clone of the template for agents
  ([ADR-0162](0162-template-for-agents.md)). Point 7 has the rule for each tool.
