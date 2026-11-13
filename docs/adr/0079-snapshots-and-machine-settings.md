---
status: accepted
date: 2026-10-26
---

# ADR-0079: The app shows each machine's snapshots and settings; snapshots keep the screen and come before reverts

## Context

The app needs snapshots: a list with images, create, revert, delete, automatic snapshots and undoing an
agent's session. It also needs settings per machine: CPUs, memory, display, network, shares and clipboard, with disk
resize and USB when disk growth and USB passthrough are available.

What existed:

- A snapshot held the disks, the variables, the TPM and, if asked, the memory
  ([ADR-0013](0013-live-snapshots.md), [ADR-0029](0029-hypervisor-snapshots.md),
  [ADR-0064](0064-hypervisor-memory-and-suspend.md)). It had no image, no record of why it was taken, and no name
  change. A name several snapshots shared picked the last.
- Reverting put the files back and left `config.json` alone. Virtualization refuses saved memory that does not fit the
  current configuration and leaves the machine as it was; the worker then reported the machine failed.
- Resources were set at creation. The creator checked them against the host
  ([ADR-0047](0047-library-window-and-machine-creator.md)'s `HostCapacity`), nothing checked them later, and macOS's
  minimums, below which Apple says behaviour is undefined, were checked once at install and forgotten.
- [ADR-0045](0045-clipboard.md) made one path for settings, `MachineSettingChange` with `osmates vm set`.
  [ADR-0043](0043-shared-folders.md) added shares on the engine, [ADR-0044](0044-display-follows-the-window.md) a
  display resize, [ADR-0046](0046-hypervisor-disk-io.md) a paused state when the host disk is full.
- [ADR-0077](0077-agent-permissions-approvals-and-leases.md) takes a disk snapshot when an agent's session first takes
  a machine's lease, keeps the last 3, and has Undo Agent Session in the library, the machine's window and
  `osmates vm undo-session`. Agents' grants per machine are in the app's Settings, and `osmates://approval/<id>` is
  the app's link scheme. Changing settings is the person's.
- The HIG keeps settings buttons out of toolbars and every command in the menu bar, titles a settings window with its
  pane, restores the last pane, and suggests a way to revert many changes at once. Apple asks that a custom URL
  scheme's actions not risk the user's data, since any app may open it.

## Decision

1. **What a snapshot holds.** Beside ADR-0013's files:
   - `screen.png`: the display when the snapshot was taken. For a running machine osmatesd takes a full-size
     screenshot through the worker right before the snapshot, and goes on without one if that fails; for a stopped one
     the store copies the machine's `thumbnail.png`. The PNG is the host's encoding, never a file from the guest.
   - In `manifest.json`: `origin` (manual, an agent's session with ADR-0077's mark, before a revert, a schedule),
     `hardware` (CPUs, memory, disk size, display with its scale) and `isKept`. ADR-0077's `session` is the origin's
     mark, not a field of its own.
   - The Snapshots window, the Snapshots pane and `snapshot list` give what deleting each snapshot frees: the sum of
     `ATTR_CMNEXT_PRIVATESIZE` (`getattrlist(2)`) over its files, a lower bound, since blocks two snapshots share count
     for neither. `vm_snapshots` leaves it out (point 9). The saved memory's size shows apart.
   - A snapshot is found by identifier, or by a name only it has; a name several share is refused with their
     identifiers. Take Snapshot and Rename refuse a name in use. Automatic snapshots may share names.
2. **Reverting.**
   - First osmatesd snapshots the current state, unless the policy says no or the machine is ephemeral. If that fails,
     nothing is reverted. A machine the host pauses, for disk space or its TPM, cannot be snapshotted (ADR-0046); it is
     reverted without, the result says so, and an `automaticSnapshotFailed` event follows. A machine that is starting
     is waited for, as ADR-0077's session snapshot waits; one that is shutting down is stopped, its disks are saved,
     and it stays stopped.
   - One domain rule, `MachineConfiguration.savedBeforeRevert`, says what is saved first: the disks, the whole
     machine, nothing because the host pauses it, or nothing asked. osmatesd acts on it, and the app's alerts, the
     machine window's and `vm undo-session`'s question say it.
   - The machine counts as being reverted from that snapshot on, so that hardware changes, starts and other snapshots
     are refused meanwhile. Retention never deletes the snapshot the revert goes to, and deleting it is refused until
     the revert ends.
   - Undo Agent Session reverts the same way: it saves the machine first, and only then does ADR-0077 end the session,
     so that a save that fails leaves the session going and nothing reverted. The snapshot before it is named "Before
     undoing <client> session", so that the undo can be taken back. Before any of it, a session snapshot that is no
     longer the one the person confirmed is refused.
   - A memory snapshot brings back its CPUs, memory and display, so that memory meets the configuration it was saved
     with. A disk-only snapshot keeps today's. The disk size follows the snapshot's.
   - A machine the revert turned off starts again as its run had it: with its window or without, and from its disk
     without the network device when the run left it out, though the configuration keeps it. Memory takes the network
     it was saved with. A machine that was not running starts from memory with its window.
   - Saved memory that does not load (`MachineRestoreFailure.notRestored`: Virtualization's
     `restoreMachineStateFrom` failing, or the engine's saved state not fitting before anything is built) leaves the
     machine stopped, and osmatesd starts the reverted disk in a new worker from the configuration, with that start's
     window; the machine's status says why. A failure after the memory loaded stops the machine and fails.
   - The result, a `RevertResult`, names the snapshot taken before or why there is none, for a revert and for Undo
     Agent Session.
3. **Automatic snapshots.** Each machine has a `SnapshotPolicy` in `config.json`:
   - before reverting: on; a schedule while running: never, hourly or daily (never); memory: off; keep: 5 of each
     origin, 1 to 50.
   - The snapshot an agent's session begins with is ADR-0077's, taken whatever the policy says, since nothing else
     undoes an agent's changes on the disks; its own rule keeps the last 3 and every live session's. A session snapshot
     the person keeps does not count and stays.
   - Ephemeral machines and throwaway runs have none of the policy's. Other clones keep their source's.
   - After a snapshot before a revert or by schedule, and when keep goes down, the library deletes the oldest of that
     origin beyond keep: never a manual or kept one, or the newest of its origin.
   - `AutomaticSnapshots` checks running machines every minute. The schedule counts from the newest scheduled snapshot,
     so that restarts reset nothing, and skips machines that start, stop or are paused. A memory snapshot that fails is
     taken again without memory; a failure is an event, and the next try waits an interval too.
   - A deletion that fails stops retention with a `retentionFailed` event and leaves the snapshot that caused it.
4. **Snapshots in the app.** One Snapshots window per machine:
   - A list, newest first: the screen at 240 pixels, the name, the date, memory or disk with the saved memory's size,
     the crash-consistent caveat, the origin with a session's times, Kept, and what deleting frees. One accessibility
     label per row.
   - Take Snapshot… runs a job, with the machine window's sheet's rules, and shows a placeholder row until it ends.
     Revert…, Rename, Keep, Quick Look (Space) and Delete… (the Delete key) are in the item's context menu; Take
     Snapshot… and Revert… also in the toolbar; Return renames.
   - Alerts say what is lost, what is saved first, and which hardware changes. Revert is the default button only when a
     snapshot is taken first. No button uses the destructive style, since people chose the action.
   - While the machine has a session snapshot, a banner names the agent and offers Undo Session…, which asks as
     ADR-0077's does, without a default button, and says what is saved first. The app's Machine menu has Take
     Snapshot…, Show Snapshots, Undo Agent Session… and Machine Settings…; the machine window's has Show Snapshots
     and Machine Settings… beside ADR-0077's Undo Agent Session….
   - While osmatesd does not answer, as while it restarts, the window keeps what it showed, or before its first load
     shows that OSMates is not running, and tries again without an alert, as the library window does. It closes when
     its machine is deleted, over a sheet too, and so does a window restored for a machine deleted meanwhile.
5. **Links between the machine window and the app.** Show Snapshots and Machine Settings… in the machine window open
   `osmates://machine/<identifier>/snapshots` or `/settings?pane=<pane>` with `NSWorkspace` in the OSMates.app the
   worker sits in. They share ADR-0077's scheme under a host of their own, so the app registers one scheme. The library
   window takes every link but one for a machine's window that is open, which that window prefers and takes itself,
   coming forward: a question's goes to ADR-0077's sheet, a machine's (`AppLink`, parsed strictly) opens that
   machine's window. The link and the window name panes with one domain enum,
   `MachineSettingsPane`. The machines' windows match no event and have no File > New Window. A link never changes a
   machine.
6. **One path for settings.** `MachineSettingChange` (ADR-0045) gains CPUs, memory, network (private NAT or a shared
   network by name, with the same MAC address) and the snapshot policy. A share's Read Only flag changes through the
   share of the same name, which already replaces the share live. Disk growth adds the disk size.
   - The clipboard, shares and shortcuts apply live: the worker first, then the record. CPUs, memory and network apply
     only while the machine is stopped and not being reverted, one change at a time with its starts, so that a start
     reads what a change recorded. The policy applies at any time.
   - A shared network that runs with other settings, as one a spec file's machine made, is refused when chosen, since
     the machine's start would be; the Network pane lists only those it can join.
   - Every change is a `settingsChanged` event, so the app shows what the CLI changed. A display resize goes through
     ADR-0044's path, and its event follows once the machine records the size, from a request or from the guest.
   - An agent's session changes no setting and renames or keeps no snapshot (ADR-0077 point 11).
7. **Limits.** One `ResourceLimits` rule bounds CPUs and memory by the host's cores and memory, the engine's limits and
   the system's: Windows 2 CPUs and 4 GiB, Linux the cloud images' 1 CPU and 512 MiB, macOS its restore image's
   minimums, now kept in `config.json` as `requirements`. Memory is whole MiB. Creating, cloning, starting and
   changing a machine check it; a new machine's requirements are its template's, raised by the restore image's, and
   the creator's steppers take their ranges from it. Virtualization's limits come from its configuration class, which
   osmatesd reads. The engine checks its own at start: it refuses more vCPUs than Hypervisor.framework allows, runs no
   machine on a host whose GIC redistributor region, which holds a redistributor for every vCPU the framework
   supports, does not end at or below the next device from its base, `0x0A00_0000`
   ([ADR-0018](0018-hypervisor-engine.md) decision 2), and says the region's size and the room, and sizes the guest
   address space for the machine's memory, the default size unless the memory needs more, so osmatesd needs no
   hypervisor entitlement.
8. **Settings window.** One window per machine, a `TabView` with a sidebar, titled with the machine and the pane. It
   opens on the machine's last pane, kept in the user's defaults and forgotten with the machine; a link's pane wins. A
   stepper, toggle or picker applies at once, a text field on Return or when it loses focus. An error shows under its
   control. It waits for osmatesd and closes with its machine as the Snapshots window does.
   - Hardware: processors and memory, with the host's cores and memory, disabled with a note while the machine runs.
   - Display: ADR-0044's resize, with sizes that fit the screen, Custom…, and Retina on Windows, the same points at
     the other scale fitted to the engine's rule; Windows takes a new scale at the next sign-in. A macOS machine's
     window sets its own scale (ADR-0048).
   - Network: private NAT or a shared network, with ADR-0010's note, the MAC address and the guest's addresses.
   - Sharing: ADR-0045's clipboard on Windows, and ADR-0043's shares on engine machines, each showing whether the
     worker is adding it or why it could not open the folder.
   - Snapshots: the policy of point 3, with what automatic snapshots take; a lower keep asks first.
   - Storage and USB come with disk growth and USB passthrough. Agents' grants stay in the app's Settings, where ADR-0077
     put them. Shares on Virtualization machines are covered by ADR-0082.
9. **Surfaces.** The CLI has `vm set --cpus --memory --network`, and `snapshot list`, `edit` and `auto`
   (`--[no-]before-reverting`, `--every`, `--[no-]memory`, `--keep`); `vm undo-session` asks with what is saved first
   and says which snapshot it saved, or why none. MCP gets no tool: `vm_snapshots` and `vm_revert` tell agents what
   was taken, and settings stay the person's.
   - `vm_snapshots` lists without what deleting each snapshot frees. The design bounded a listing with that size at
     200 ms, and `snapshot list` took a median of 416 ms on a Windows clone with 6 snapshots in a measurement; the size
     takes a `getattrlist` of each file's private blocks. A listing asks for the size or not
     (`includingReclaimableBytes`), from `VirtualMachineService` down to `MachineStore`; the app's windows and
     `snapshot list` ask, MCP does not.
10. **Code.** `AutomaticSnapshots` is a use case beside `JobQueue`; retention and limits are the library's; the
    supervisor's `takeSnapshot(of:origin:)` takes every snapshot, ADR-0077's session snapshot among them. The app's
    models, `SnapshotsModel` and `MachineSettingsModel`, live in `OSMatesPresentation` with unit tests; the app and the
    worker compose and draw.
11. **UI tests.** They join `UITests.xctestplan` and run through `make uitest` against the signed app and the daemon.
    Each test makes its own Debian machine with `vm create` and deletes it, rather than a prepared Linux machine:
    nothing to prepare or keep in step. The session test first allows the test runner with
    `osmates agents allow`, as CONTRIBUTING says. They need Automation Mode, once, on the Mac that runs them.
12. **Bundles.** Nothing is released, so `config.json` needs `snapshotPolicy` and each manifest needs `origin`,
    `hardware` and `isKept`; existing bundles are edited by hand, and one osmatesd cannot read is left out of the
    library with a log line.

13. **Saved memory of Linux machines on Virtualization.framework.** A Debian 13 machine made with a display never
    loaded its saved memory: `restoreMachineStateFrom` failed with "invalid argument", the revert booted the disk
    instead, and that boot could sit at GRUB's prompt. A probe on this Mac (M4 Pro, macOS 27.0.1) saved and restored a
    Debian 13 guest with each set of devices, in the same process and in a new one:
    - `validateSaveRestoreSupport()` and the save pass for every set. The restore fails whenever the machine has a USB
      controller no driver in the guest took: a USB keyboard, a USB pointer, both, a USB disk, or an xHCI controller
      alone, under Debian's `genericcloud` kernel, which has no USB support, and under its `generic` kernel booted
      with `module_blacklist=xhci_pci,xhci_hcd`. virtio-gpu alone restores.
    - Under the `generic` kernel every set restores, and 2 keystrokes and 3 pointer moves reach the guest's evdev
      before the save and after the restore, also after a resize. Ubuntu 26.04 (7.0.0-38-generic) and Fedora 44
      (6.19.10) restore with the display, keyboard and pointer.
    - The scanout's size is not the cause: memory saved at 1920x1080 or 1024x768 restores into a configuration of that
      size or of 1280x800, and the guest takes the configuration's. A revert builds the snapshot's display anyway
      (point 2).
    - `VZCustomVirtioDevice` saves and restores, but cannot be virtio-input: the guest reads the same bytes for every
      `select`, as ADR-0011 says. The Mac keyboard and trackpad do not reach Linux. No other input device for Linux is
      documented.
    - A revert whose memory did not load booted 4 first-boot snapshots; one sat at GRUB's prompt. GRUB reads ext4
      without replaying its journal, and the seed's first boot had just rewritten GRUB's menu: read that way, the
      snapshot's disk named the old menu's inode, whose blocks held other data. With the guest's root file system
      frozen across the snapshot, 3 of 3 booted.

    So:
    - The catalog's Debian 13 is Debian's `generic` image, whose kernel drives virtio-gpu, the xHCI controller and HID
      (ADR-0015 point 1). The `genericcloud` kernel had no DRM either: its display never left the EFI stub's text.
    - `RunningMachine.memorySaving` is `whileGuestDrivesUSB` when the guest must drive its USB controller: on
      Virtualization.framework for a Linux guest with any USB device, never on the engine, whose xHCI controller saves
      its own state. For such a machine every save of memory asks the guest's agent first (`usb/controllers`: each
      USB controller's PCI address and the driver bound to it, from sysfs), and is refused before anything is saved
      when a controller has no driver, the guest sees none, or the agent has not answered in this run
      (`SavedMemoryRefusal`, `ServiceError.memoryNotSaved`). The check comes first in the snapshot's turn, so that a
      stop or a host pause that comes while the guest answers is still refused. A guest the person holds paused stands
      on its agent's last answer, which the worker asks at each connection.
    - An automatic snapshot whose memory is refused holds the disks only: a scheduled one (point 3), and the one before
      a revert or an Undo Agent Session (point 2), which then goes ahead. An `automaticSnapshotWithoutMemory` event
      names the reason, and so does the revert's `RevertResult`.
    - A suspend ([ADR-0064](0064-hypervisor-memory-and-suspend.md) point 15) saves memory through
      `saveMachineStateTo` as a snapshot does, and is refused on the same check, in the same order: the runner's
      `suspendRefusal()` asks `savedMemoryRefusal()` first and returns it, as `SuspendRefusal.memoryRefused`, when
      nothing else refuses, before anything is flushed or staged (`ServiceError.cannotSuspend`). A quit can then only
      shut such a machine down, and a person's question offers only Shut Down, with the reason, also before the agent
      answered ([ADR-0091](0091-quitting-a-machine-asks-first.md) points 5 and 9). The window offers Suspend only once
      the guest's agent named every controller driven. A resume (ADR-0064 point 16) loads only memory saved after that
      check passed.
    - A memory snapshot of a running machine flushes through the agent first, as a disk-only one does, on both engines
      and every guest: Windows' agent flushes each fixed volume (ADR-0064 point 14). Linux's `disk/flush` then freezes
      and thaws each writable file system on a device (`FIFREEZE`, `FITHAW`), which writes its journal out to where the
      files live. Once `sync` has written, that is best effort: a file system that cannot be opened or frozen keeps what
      `sync` wrote, with a line in the agent's log, and only a failed thaw fails the flush. The seed's first-boot script
      freezes and thaws the file system holding `/boot` once it rewrote GRUB's menu (ADR-0073 point 7). A memory
      snapshot's disks then boot on their own when the memory does not load (point 2). The probe held the freeze across
      the snapshot; a freeze and thaw before the pause writes the same journal out and leaves nothing frozen in the saved
      memory.

## Consequences

- A person can take back what an agent did to a machine in one step, and take back that step.
- Every revert costs a snapshot. A disk snapshot is a clone that grows as the machine writes; retention keeps five of
  each origin.
- A memory snapshot's revert brings back its hardware; the alert names it first.
- An engine machine's settings within the host's limits can still fail at start on a host whose engine allows less;
  the error names the limit.
- The app's link scheme is open to any app. Machine links only open windows.
- Disk size and USB stay out of the window until their items land.
- Bundles and manifests from before this change are not read until edited.
- The first Debian 13 machine downloads 286 MiB instead of 207 MiB, which unpack to 1115 MiB (the catalog's
  figure keeps 1120 MiB); a cached `genericcloud` image is not used, also offline. Machines made from it before keep
  its kernel: with a display, their memory is refused with the reason, and disk snapshots work.
- A memory snapshot waits for the guest's flush, as a disk-only one did, Windows' on the engine too. The added
  time must be measured against the 10 s suspend limit.
- A machine whose policy saves memory and whose memory is refused gets automatic snapshots of its disks only; a revert
  to one boots its disks.
- Agents do not see what deleting a snapshot would free; `vm_info` gives what the machine's disk takes on the Mac.

## Alternatives

- Snapshots as a tab of the library window: little room, and the machine window could not show it.
- Point 9: keeping the size in `vm_snapshots` from a cache filled in the background. The size changes with every write
  of the machine or a clone sharing the blocks, and agents do not decide on it; deleting snapshots is the person's
  retention.
- Toolbar panes: SwiftUI builds them only for the app's Settings window.
- Panes for disk size and USB before their items: controls that cannot work.
- A per-process agent session with a policy switch, which the design had before ADR-0077's lease: two ways to begin a
  session, and one the person could turn off, though nothing else undoes an agent's disk changes.
- Reusing the session snapshot an agent's revert just took as its snapshot before: the lease takes it in another
  request, and a second clone of the same disks costs little.
- Booting the disk in the worker whose restore failed: its machine has the restore's shape, which lacks the network
  when the memory was saved from a run without it (ADR-0078).
- CPU and memory changes on a running machine: a memory balloon only lowers memory, and the next start would differ
  from the snapshot's hardware.
- Undo and Redo in the Edit menu for reverts: Command-Z would stop a running machine without a question.
- A URL scheme of the app's own beside `osmates`: ADR-0077 already registered it for the app, and a second one would
  be a second router.
- Shares on macOS machines now: they move the guest tools' installer and are covered by ADR-0082.
- Point 13: a configuration without the USB keyboard and pointer for a guest without their driver. The guest's kernel
  is known only once it runs, and a restore needs the configuration the memory was saved with.
- Point 13: holding the guest's file systems frozen across the save. The saved memory would keep them frozen until a
  thaw after each restore, and a restore that never reached the agent would leave the guest unable to write.
- Point 13: keeping `genericcloud` with a refusal alone. Its display never shows more than the EFI stub, and takes no
  input.

## Amendments

- 2026-11-11, [ADR-0148](0148-named-host-only-and-shared-networks.md): points 6 and 9. The network change carries an
  optional fixed address, which its network's record keeps, and `vm set` gains `--address` with `--network`. The
  Network pane sets no address yet.
- Amends [ADR-0013](0013-live-snapshots.md) points 4 and 6 (a revert saves the machine first and brings a memory snapshot's hardware
  back), [ADR-0014](0014-machine-bundles.md) point 2 (`config.json` has `snapshotPolicy` and, for macOS, `requirements`; a snapshot keeps
  `screen.png`), [ADR-0033](0033-clones-and-runs.md) points 5 and 7 (an ephemeral clone and a throwaway run take no automatic
  snapshot, another clone keeps its source's policy) and point 10 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md) (a session's snapshot the
  person keeps outlives the last 3, and Undo Agent Session saves the machine first, then ends the session).
- Amends point 9 of [ADR-0047](0047-library-window-and-machine-creator.md) (a request's processors and memory meet `ResourceLimits`) and point 11 of
  [ADR-0055](0055-windows-suite-on-a-base-install.md) (`vm set` changes memory), and adds `settings-and-session` to its point 1.
- Adds to point 2 of [ADR-0036](0036-mcp-surface.md): `vm_snapshots` names snapshots by identifier with their origin, and
  `vm_revert`'s result names the snapshot taken before.
- Extends [ADR-0045](0045-clipboard.md), whose `MachineSettingChange` gains the settings below; [ADR-0043](0043-shared-folders.md), whose Read Only flag the
  window switches through a share of the same name; [ADR-0044](0044-display-follows-the-window.md), whose sizes the window offers; and
  [ADR-0046](0046-hypervisor-disk-io.md), whose paused machine can be reverted. Builds on the library window and the presentation module
  of [ADR-0047](0047-library-window-and-machine-creator.md), the machine window and UI tests of [ADR-0048](0048-the-machine-window.md), and the session snapshot, Undo Agent
  Session and URL scheme of [ADR-0077](0077-agent-permissions-approvals-and-leases.md).
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) gives the engine snapshots with memory, so the window's Include memory and the policy's memory
  apply on both engines.
- Point 6 is amended by [ADR-0084](0084-port-forwards-through-the-guest-agent.md): forwards apply live too, the worker first, then the record, and the
  Network pane lists them.
- Point 8 is amended by [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): the Sharing pane's shares are on every library machine, and a share the
  guest has not mounted says why.
- [ADR-0073](0073-guest-disk-space-and-kernel-faults.md) checks the snapshot a revert takes first for room as any snapshot: a revert whose snapshot is
  refused is not made.
- [ADR-0088](0088-growing-machine-disks-and-guest-volumes.md) adds the Storage pane after Hardware and a snapshot's `partitionGrowth`, and a clone of a snapshot
  takes the snapshot's disk size. It amends point 6: the disk grows through the `grow-disk` job, not
  `MachineSettingChange`.
- Point 7 is amended for the engine's GIC layout (2026-10-26), with decision 2 of [ADR-0018](0018-hypervisor-engine.md): the
  redistributor region's room runs from `0x0A00_0000` to the TPM, 32 MiB, not below the UART, where this Mac's
  32 MiB region did not fit and every engine machine was refused.
- Point 13 is amended by [ADR-0064](0064-hypervisor-memory-and-suspend.md) (point 22): the flush before a snapshot waits 2 seconds at most, and a
  snapshot whose flush outlasts it takes crash-consistent disks.
- [ADR-0079](0079-snapshots-and-machine-settings.md): Points 1 and 9 are amended on 2026-10-27, after guest checks measured `snapshot list` over the
  bound the design set for a listing with sizes: `vm_snapshots` leaves out what deleting each snapshot frees,
  which the app's windows and `snapshot list` keep.
- Point 13 is added on 2026-10-27, for Linux machines with a display on Virtualization.framework: their saved
  memory loads only while the guest drives the USB controller of its keyboard and pointer, so Debian 13 comes
  from Debian's `generic` image, memory is refused before it is saved when the guest has no such driver,
  and a memory snapshot's disks are flushed first so that they boot on their own. It amends points 1 and 3 of
  [ADR-0015](0015-linux-machines-from-cloud-images.md), point 1 of [ADR-0013](0013-live-snapshots.md), point 7 of [ADR-0073](0073-guest-disk-space-and-kernel-faults.md), point 1 of [ADR-0011](0011-display-capture-and-input.md), point 14 of
  [ADR-0064](0064-hypervisor-memory-and-suspend.md), whose guest agent now flushes first on both engines, point 15 of [ADR-0064](0064-hypervisor-memory-and-suspend.md), whose suspend
  such a machine refuses, and point 5 of [ADR-0032](0032-agent-protocol-2.md), to which it adds `usb/controllers`. A person's quit never
  suspends such a machine, and its question offers only Shut Down, with the reason ([ADR-0091](0091-quitting-a-machine-asks-first.md)).
- Points 1 and 3 are amended by [ADR-0094](0094-snapshots-before-machine-version-changes.md): a snapshot's origin may be `beforeUpdate`, taken before a
  machine's first start on another version of OSMates whatever the policy's switches say and kept by its
  `keep`, as the snapshots before reverts and by schedule are.
- Points 1, 2, 6, 8 and 9 are amended by [ADR-0096](0096-machines-keep-their-processor-model.md): a snapshot's hardware holds an engine machine's
  processor, which a memory snapshot's revert brings back; `MachineSettingChange` gains the processor's name, which
  changes while the machine is shut down, in the Hardware pane and with `vm set --processor-name`; MCP gets no tool for it.
- Point 2 is amended on 2026-10-28, after a revert opened the window of a machine started without one: a
  machine the revert turns off starts again with its run's window choice ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) point 13), and from its
  disk without the network device its run left out ([ADR-0078](0078-network-start-and-readiness.md) point 7), as the update's bring back of
  [ADR-0093](0093-daemon-updates-restore-running-machines.md) point 10 does. A restarted `osmatesd` takes the window choice from the worker's rejoin
  ([ADR-0010](0010-workers-rejoin-a-restarted-daemon.md)). It amends points 4 and 7 of [ADR-0013](0013-live-snapshots.md) and point 7 of [ADR-0078](0078-network-start-and-readiness.md).
- Points 6, 8 and 11 are amended by [ADR-0101](0101-recording-and-exporting-agent-sessions.md): `MachineSettingChange` gains the recording setting, applied at any
  time; the Settings window gains a Recording pane, with its UI test.
- Points 6, 8 and 9 are amended by [ADR-0099](0099-engine-uses-usb-audio.md): `MachineSettingChange` gains `mute` and `microphone`, applied at
  any time and live while the machine runs; the Settings window gains a Sound pane for engine machines;
  `vm set` gains `--[no-]mute` and `--[no-]microphone`.
- Points 4, 5 and 8 are amended by [ADR-0107](0107-agent-window-and-machine-access-settings.md): the Agents pane, with the agents that may use the machine and
  the recording setting, takes the Recording pane's place (`pane=agents`); a machine's links gain `/activity`
  and `/recordings`, which open the Agents window for it, and its window's Machine menu gains Show Agent
  Activity and Show Recordings.
- Points 6, 8 and 9 are amended by [ADR-0109](0109-machine-sleep-and-wake-behavior.md): `MachineSettingChange` gains `keepsMacAwake`, live on either engine; the
  Settings window gains a Power pane; `vm set` gains `--[no-]keep-awake`.
- Point 9 is amended by [ADR-0124](0124-machine-listing-storage-accounting-and-backups.md): `vm_snapshots` gives what each snapshot's files take, and `snapshot list`
  gives what deleting one frees in GiB.
- Points 6, 8 and 9 are amended by [ADR-0123](0123-machine-start-at-login.md): `MachineSettingChange` gains `startsAtLogin`, recorded at any time; the
  Power pane gains Start at Login; `vm set` gains `--[no-]start-at-login`.
- Points 6, 8 and 9 are amended by [ADR-0158](0158-watchdog-restarts-unresponsive-machines.md): `MachineSettingChange` gains `watchdog`, recorded at any
  time; the Power pane gains Restart When Not Responding; `vm set` gains `--[no-]watchdog`.
- Points 1 and 3 are amended by [ADR-0114](0114-windows-driver-updates-and-display-recovery.md): a snapshot's origin may be `beforeDrivers`, which retention counts
  as its own kind; its manifest holds the machine's driver record, and a revert takes it.
- Points 6, 8 and 9 are amended by [ADR-0134](0134-optional-rosetta-for-linux-programs.md): `MachineSettingChange` gains `rosetta`, for a Linux machine while it
  is shut down; the Hardware pane gains Run x86_64 programs with Rosetta; `vm set` gains `--[no-]rosetta`.
- Points 1 to 3 are amended by [ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md): origins `guest` and `beforeGuestRevert`, each kept by the policy's
  Keep on its own, and `config.json`'s `guestNotice`, which every revert raises.
- Points 6, 8 and 9 are amended by [ADR-0148](0148-named-host-only-and-shared-networks.md): the network setting, the Network pane and `vm set --network` gain
  host-only, and a name another library machine uses with the other kind is refused (`networkNameTaken`).
- Point 1 is amended by [ADR-0147](0147-importing-machines-and-exporting-disks.md) on 2026-11-03: a snapshot and a revert take every disk an import brought,
  `disk-2.img` and on.
- Point 8 is amended by [ADR-0144](0144-macos-audio-configuration-at-startup.md) (2026-11-03): the Sound pane on macOS machines on
  Virtualization.framework, saying what this run plays and records.
- Point 2 is amended by [ADR-0086](0086-worker-enforces-network-egress-policy.md) on 2026-11-03: saved memory records the network path it was saved on
  (`networkPath`: direct, detached or filtered) and resumes or reverts on it, under the policy of the moment.
- Point 13 and the manifest of point 1 are amended by [ADR-0152](0152-optical-disc-changes-while-running.md) (2026-11-04): a macOS machine, a Linux
  machine with a display and a Linux machine that starts with a disc get an xHCI controller of the
  configuration for discs, which a Linux run then has to drive before its memory saves, as one with a display
  already does; a memory snapshot's manifest names its disc (`disc`) and whether its run had that
  controller (`discController`), and its revert puts both back. Points 6 and 8: `MachineSettingChange` gains `disc`,
  live while the machine runs and recorded while it is shut down; the library's machine pane gains a Disc row.
- [ADR-0079](0079-snapshots-and-machine-settings.md): Point 5 is amended on 2026-11-05, after a link for an open snapshots window left Settings in
  front of it: an open machine's window prefers its own links, so SwiftUI hands them to it and not to the
  library window, and it comes forward, a settings link's pane selected.
- Points 2 and 4 are amended on 2026-11-06, with point 10 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): Undo Agent Session checks that the
  snapshot the person confirmed is still the latest session snapshot before it saves anything, and the
  Snapshots window's Undo Session… asks again about the one that replaced it.
- Amended by [ADR-0155](0155-library-window-and-shared-engine.md) (2026-11-06): the Snapshots window is gone; a machine's snapshots are its Snapshots
  view in the library, which `osmates://machine/<id>/snapshots` selects, and `osmates://machine/<id>` selects the machine. Machine Settings
  stays a window per machine, titled after it.
- Points 4, 6, 8 and 9 are amended by [ADR-0155](0155-library-window-and-shared-engine.md) (2026-11-07). Point 4: the library's Snapshots view, a
  `ListingTable` of Name, Created, Contents, Origin, Size and Keep with an inspector for the screen, the files
  and the caveat, takes the window's place: Take Snapshot… and Revert… in its toolbar, Revert…, Rename…, Keep
  or Don't Keep, Quick Look and Delete… in a row's context menu, Return and a double-click open Rename… in a
  sheet, Space is Quick Look and the Delete key Delete…; the banner is gone, Undo Agent Session… being in the
  Machine menu and Overview. The machine window's Take Snapshot… now takes the disks of a stopped library
  machine too, its sheet reading the engine's memory rule. Point 6: a share's Read Only changes through
  `shareReadOnly` ([ADR-0043](0043-shared-folders.md)), and the policy through `snapshotPolicy(SnapshotPolicyEdit)`, which sets only the fields it names, so
  each control of the Snapshots pane sends its own and lowering Keep, after its question, sends only Keep.
  Point 8: the window is titled "ubuntu Settings"; the panes' changes run one at a time in the person's order,
  an answer showing only when no later change waits, and the window reads the machine again once they are all
  answered; while osmatesd does not answer, the panes keep their last values, disabled, with a notice.
  Hardware offers Shut Down while the machine runs. Display's Custom… and Hardware's processor name are cut
  from the app ([ADR-0096](0096-machines-keep-their-processor-model.md), [ADR-0044](0044-display-follows-the-window.md)). Point 9: `osmates snapshot auto` sends only the flags it is given.

- Points 1, 3, 4, 8 and 9 are amended on 2026-11-09: a snapshot an agent takes through `vm_snapshot` or
  `osmates agent` has origin `agent(client:)`, with its client's name. It had `manual`, which retention never
  deletes, so an agent could fill the Mac's disk. Keep counts these as one kind, whichever client took them, so they
  never push out the person's, a session's or a guest program's snapshots; one the person keeps stays, and the newest
  stays. As a program's in the guest ([ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md) point 9),
  one needs the volume to keep ADR-0073's 6 GiB floor beside what the machine's disk takes now and, with memory, the
  memory file, or it is refused with both figures (`snapshotFailed`). The person's snapshots from the app and the
  command line stay `manual`. `vm_snapshot` no longer says to take one before each change, since the session's
  snapshot ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 10) already undoes a session; it and the
  guide say the policy keeps the newest of agents' snapshots. The Snapshots view shows the origin as Agent and
  `Taken by <client>`; `vm_snapshots` and `snapshot list` say `taken by agent <client>`; the Snapshots pane's footer
  says Keep counts them. The trail records an agent's snapshot as its request, as a guest program's, not as an
  `osmatesd` event.
- [ADR-0163](0163-coding-agent-machines.md) adds the origin `codeSession(agent, at)`, the snapshot `osmates code` takes at
  each open through the person-only `snapshotCodeSession`, which `osmates code --undo` reverts to. Keep counts these
  as a kind of their own; the trail records each as its request. The Snapshots view shows Coding Session and `Taken as
  you opened <harness> at <time>`; `vm_snapshots` and `snapshot list` say `as osmates code opened <harness>`.
- Points 1 and 3 are amended by [ADR-0133](0133-macos-snapshots-before-os-updates.md) (2026-11-10): a snapshot's
  origin may be `beforeMacOSUpdate`, taken of a running macOS machine while Software Update offers it an update that
  restarts it and before Update macOS… installs one, whatever the policy's switches say, with the policy's memory, and
  kept by its Keep as a kind of its own. The Snapshots view's Origin column says macOS Update; `snapshot list` and
  `vm_snapshots` say why it was taken. A revert drops `config.json`'s `macOS` record.
- [ADR-0167](0167-secure-boot-for-signed-linux-loaders.md) adds a Linux machine's Secure Boot to the settings that
  change only while it is shut down, in Machine Settings > Hardware and `vm set`. A revert puts the snapshot's variable
  store back and keeps the setting, which the next cold start applies.
- Point 3 is amended by [ADR-0170](0170-host-memory-heat-and-displays.md) on 2026-11-10: a due scheduled snapshot
  waits while the Mac's thermal state is serious or critical or its memory pressure critical, up to 30 minutes past its
  time.
- Point 8 is amended by [ADR-0191](0191-usb-devices-of-the-mac-in-virtualization-machines.md) (2026-11-12): the
  Settings window gains a USB pane after Sharing (`pane=usb`), with the devices given to OSMates, Attach, Detach and
  Forget, and the pointer to macOS's Virtual Machine Accessories menu. Point 13's refusal of saved memory gains a case:
  a machine with a passthrough device attached saves none.
- Points 6, 8 and 9 are amended by [ADR-0198](0198-usb-camera-on-the-engine.md) (2026-11-13): `camera` and
  `cameraDevice` join the changes that apply at once on the engine; the Settings window gains a Devices pane after
  Sharing (`pane=devices`) with the camera's switch and the Mac's camera; `vm set` gains `--[no-]camera` and
  `--camera-device`.
- Points 6, 8 and 9 are amended by [ADR-0199](0199-fido-security-key-on-the-engine.md) (2026-11-13): `securityKey`
  joins the changes that apply only while the machine is stopped, and turning it off erases the key's passkeys; the
  Devices pane gains a Security Key section, which asks before it erases them; `vm set` gains
  `--[no-]security-key`.
- Points 1, 2, 6, 8 and 9 are amended by [ADR-0205](0205-nested-virtualization-at-el2.md) (2026-11-13): a snapshot's
  hardware holds the machine's nested virtualization, which a memory snapshot's revert brings back and a disk
  snapshot's leaves as it is; `MachineSettingChange` gains `nestedVirtualization`, for a Windows or Linux machine while
  it is shut down; the Hardware pane gains Nested Virtualization; `vm set` gains `--[no-]nested-virtualization`; MCP
  gets no tool for it.

Tests: `SnapshotPolicyTests`, `SnapshotOriginTests`, `MachineHardwareSettingTests`, `DisplaySizesTests`, `ResourceLimitsTests`, `MachineRequestValidationTests`, `MachineConfigurationTests`, `HypervisorLimitsTests`, `HypervisorRestoreTests`, `VirtualMachineSupervisorTests`, `VirtualMachineSupervisorLeaseTests.anUndoWhoseSaveFailsKeepsTheSession`, `AutomaticSnapshotsTests`, `VirtualMachineRunnerTests.stopsWithoutBootingWhenSavedMemoryDoesNotLoad`, `failsWhenResumeFailsAfterARestore`, `MachineLibraryTests`, `FileMachineStoreTests`, `SnapshotMessageTests`, `AppLinkTests`, `PeerRoleTests`, `VirtualMachineToolboxSnapshotTests`, `AgentGateTests`, `SnapshotsModelTests`, `MachineSettingsModelTests`, `MachineWindowModelTests`, `MachineCreatorModelTests`, `SnapshotBrowserUITests`, `MachineSettingsUITests`, `AppLinkUITests`, `IntegrationTests.Snapshots`, `AgentSafety.theFirstChangeTakesASessionSnapshot`, `DaemonRestart.aLeaseOutlivesADaemonRestart`, `IntegrationTests.Windows`, `IntegrationTests.MacOS`, `HypervisorEngineTests.pausesWhileTheHostDiskIsFull`, `VirtualMachineSupervisorTests.revertsAPausedMachineWhenTheSnapshotBeforeIsRefused`, `offersKnownSharedNetworks`, `MachineSettingsUITests.testSharedNetworkShowsTheRestartNote`, `HypervisorLimitsTests.runsMachinesOnThisMacsRedistributorRegion`, `refusesARegionPastTheNextDeviceNamingBothSizes`, `SavedMemoryRefusalTests`, `CloudInitSeedTests`, `logsTheKernelConsoleFromTheSecondBoot`, `ImageCacheTests.usesTheCachedDiskOfTheSameFileOffline`, `MachineLibraryTests.estimatesTheDownloadTheCopyAndTheSystem`, `GuestAgentClientTests`, `VirtualMachineConfigurationBuilderTests.aLinuxDisplaysUSBDevicesNeedTheGuestsDriverForSavedMemory`, `VirtualMachineRunnerTests`, `flushesTheGuestsDisksBeforeASnapshot`, `VirtualMachineRunnerSuspendTests`, `refusesToSuspendAGuestWithoutItsUSBDriverBeforeSaving`, `quitShutsDownAGuestWithoutItsUSBDriver`, `suspendsAGuestThatDrivesItsUSBController`, `reportsWhetherAGuestThatNeedsItsUSBDriverCanSuspend`, `VirtualMachineSupervisorTests.savesTheDisksBeforeRevertingWhenTheMachineRefusesItsMemory`, `AutomaticSnapshotsTests.saysWhyAScheduledSnapshotHoldsTheDisksOnly`, `checkpoints_each_writable_file_system_on_a_device_once`, `reads_the_escapes_of_a_mount_point`, `keeps_a_mount_point_that_is_not_utf_8`, `lists_usb_controllers_with_their_drivers`, `answers_only_in_linux_guests`, `revertsAMachineWithADisplayToItsMemory`, `refusesTheMemoryOfAGuestThatLeftItsUSBControllerWithoutADriver`, `bootsAMemorySnapshotsDisksWhenItsMemoryDoesNotLoad`, `bootsTheSeedsMenuFromADiskSnapshotTakenWithoutAFlush`, `IntegrationTests.CloudImages`, `snapshotsListIdsOriginAndKeptWithoutWhatDeletingFrees`, `aLineSaysWhatDeletingFreesWhenTheListingHasIt`, `FileMachineStoreTests.readsWhatDeletingFreesOnlyWhenAsked`, `SnapshotMessageTests.roundTripsTheNewRequests`, `PeerRoleTests.aSnapshotListingSaysWhatDeletingFreesOnlyWhenAsked`, `MachineSettingsModelTests.automaticSnapshotsSizeCountsOnlyAutomaticSnapshots`, `aRevertStartsTheMachineAgainWithItsRunsWindow`, `aDiskRevertStartsARunWithoutItsNetworkWithoutIt`, `aMemoryRevertOfAStoppedMachineOpensItsWindow`, `aRevertAfterARejoinKeepsTheRunsWindow`, `bootsTheDiskWithItsNetworkWhenSavedMemoryDoesNotLoad`, `testALinkForAnOpenWindowBringsItToTheFront`, `testAPaneLinkForAnOpenSettingsWindowSelectsThePaneInFront`, `twoFieldsAnsweredInReverseOrderKeepTheNewerValue`, `readsTheMachineOnceTheChangesAreAnswered`, `aChangeFromElsewhereShowsOnceTheWindowsChangesAreAnswered`, `keepsTheLastSettingsWhileOsmatesdIsAway`, `offersShutDownWhereTheHardwareWaits`, `eachPolicyControlSendsItsOwnField`, `theKeepQuestionSendsOnlyTheKeep`, `SnapshotPolicyEditTests`, `VirtualMachineSupervisorTests.aPolicyChangeSetsOnlyItsFields`, `SnapshotSheetModelTests`, `testTitleNamesTheMachine`, `testHardwareWaitsForShutDownWhileRunning`, `testLoweringKeepWritesOnlyKeep`, `testWhileRunningWritesOnlyTheSchedule`, `testShowsEachSnapshotInTheTableColumns`, `testReturnRenamesInASheetThatRefusesANameInUse`, `testTheDeleteKeyDeletesTheSnapshotWhileCommandDeleteIsOff`, `testSpaceShowsQuickLookAndItsCopyGoesWhenItCloses`, `MachineSettings`, `AgentCore`, `settings-and-session`, `memory-snapshot`, `SnapshotPolicyTests.keepsTheNewestOfAgentsSnapshotsAndThoseThePersonKeeps`, `SnapshotRoomTests.anAgentsRefusalSaysAnAgentAskedAndWhy`, `AgentSnapshotTests`, `PeerRoleTests.onlyAnAgentsSessionTakesAgentSnapshots`, `VirtualMachineToolboxSnapshotTests.anAgentsSnapshotSaysWhichAgentTookIt`, `VirtualMachineToolboxSnapshotTests.vmSnapshotNoLongerAsksForASnapshotBeforeEveryChange`, `SnapshotWordsTests.eachOriginHasAColumnWordAndASentence`, `IntegrationTests.AgentCore.anMCPSessionOutlivesRevertsAndDaemonRestarts`, `CodeMachineTests.retentionKeepsThePolicysNumberOfSessionsAndTheNewest`, `VirtualMachineSupervisorTests.aCodingSessionsSnapshotsAreKeptByThePolicysKeep`.
