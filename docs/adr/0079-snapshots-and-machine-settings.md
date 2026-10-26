# ADR-0079: The app shows each machine's snapshots and settings; snapshots keep the screen and come before reverts

- Status: accepted. Roadmap UI-04 and UI-05. Amends [ADR-0013](0013-live-snapshots.md) points 4 and 6 (a revert
  saves the machine first and brings a memory snapshot's hardware back), [ADR-0014](0014-machine-bundles.md) point 2
  (`config.json` has `snapshotPolicy` and, for macOS, `requirements`; a snapshot keeps `screen.png`),
  [ADR-0033](0033-clones-and-runs.md) points 5 and 7 (an ephemeral clone and a throwaway run take no automatic
  snapshot, another clone keeps its source's policy) and point 10 of
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md) (a session's snapshot the person keeps outlives the last
  3, and Undo Agent Session saves the machine first, then ends the session). Amends point 9 of
  [ADR-0047](0047-library-window-and-machine-creator.md) (a request's processors and memory meet `ResourceLimits`)
  and point 11 of [ADR-0055](0055-windows-suite-on-a-base-install.md) (`vm set` changes memory), and adds
  `settings-and-session` to its point 1. Adds to point 2 of [ADR-0036](0036-mcp-surface.md):
  `vm_snapshots` names snapshots by identifier with their origin, and `vm_revert`'s result names the snapshot taken
  before. Extends [ADR-0045](0045-clipboard.md), whose `MachineSettingChange` gains the settings below;
  [ADR-0043](0043-shared-folders.md), whose Read Only flag the window switches through a share of the same name;
  [ADR-0044](0044-display-follows-the-window.md), whose sizes the window offers; and
  [ADR-0046](0046-hypervisor-disk-io.md), whose paused machine can be reverted. Builds on the library window and the
  presentation module of [ADR-0047](0047-library-window-and-machine-creator.md), the machine window and UI tests of
  [ADR-0048](0048-the-machine-window.md), and the session snapshot, Undo Agent Session and URL scheme of
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md). [ADR-0064](0064-hypervisor-memory-and-suspend.md) part 2
  gives the engine snapshots with memory, so the window's Include memory and the policy's memory hold on both engines.
  Point 6 is amended by [ADR-0084](0084-port-forwards-through-the-guest-agent.md): forwards apply live too, the worker
  first, then the record, and the Network pane lists them.
  Point 8 is amended by [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): the Sharing pane's shares are on
  every library machine, and a share the guest has not mounted says why.
  [ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md) checks the snapshot a revert takes first for room as
  any snapshot: a revert whose snapshot is refused is not made.
  [ADR-0088](0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md) adds the Storage pane after Hardware
  and a snapshot's `partitionGrowth`, and a clone of a snapshot takes the snapshot's disk size. It amends point 6: the
  disk grows through the `grow-disk` job, not `MachineSettingChange`.
  Point 7 is amended for the engine's GIC layout (2026-10-26), with decision 2 of
  [ADR-0018](0018-hypervisor-engine.md): the redistributor region's room runs from `0x0A00_0000` to the TPM, 32 MiB,
  not below the UART, where this Mac's 32 MiB region did not fit and every engine machine was refused.
- Date: 2026-10-26
- Evidence: `SnapshotPolicyTests` (with `SavedBeforeRevert`), `SnapshotOriginTests`, `MachineHardwareSettingTests`,
  `DisplaySizesTests`, `ResourceLimitsTests`, `MachineRequestValidationTests`, `MachineConfigurationTests`,
  `HypervisorLimitsTests`, `HypervisorRestoreTests`, `VirtualMachineSupervisorTests` (the snapshot, revert, undo,
  setting and retention tests of `VirtualMachineSupervisorSnapshotTests.swift`),
  `VirtualMachineSupervisorLeaseTests.anUndoWhoseSaveFailsKeepsTheSession`, `AutomaticSnapshotsTests`,
  `VirtualMachineRunnerTests.stopsWithoutBootingWhenSavedMemoryDoesNotLoad` and `failsWhenResumeFailsAfterARestore`,
  `MachineLibraryTests`, `FileMachineStoreTests` (`FileMachineStoreSnapshotTests.swift`), `SnapshotMessageTests`,
  `AppLinkTests`, `PeerRoleTests`, `VirtualMachineToolboxSnapshotTests`, `AgentGateTests`, `SnapshotsModelTests`,
  `MachineSettingsModelTests`, `MachineWindowModelTests`, `MachineCreatorModelTests`; `SnapshotBrowserUITests`,
  `MachineSettingsUITests` and `AppLinkUITests` in `UITests.xctestplan`, written and not run;
  `IntegrationTests.Snapshots`, `MachineSettings`, `AgentSafety.theFirstChangeTakesASessionSnapshot`,
  `DaemonRestart.aLeaseOutlivesADaemonRestart` (now comparing the session snapshots, not the listing's sizes) and
  `AgentCore`'s revert, clone and throwaway-run tests on the Linux test guest, the `settings-and-session` step of `IntegrationTests.Windows` and `IntegrationTests.MacOS` (the restore
  image's minimums kept, fewer processors refused), compiled and not run yet. Steps of the group run, not measured yet:
  the time `vm_snapshots` takes to list a Windows clone's snapshots with their sizes, which the design bounds at 200 ms;
  the size a deleted snapshot frees against the drop in the volume's used space, within 10%; the session snapshot's
  time on a Windows clone and a macOS machine, as an agent's first change against its second, which now includes the
  full-size screenshot of point 1 (`settings-and-session` prints it, the guest check logs it); and processors, memory,
  network, display and reverts on a new macOS machine through the CLI.
  `HypervisorEngineTests.pausesWhileTheHostDiskIsFull` is not extended to snapshots: the machine it starts from a spec
  file has none. The revert of a machine held paused is unit-tested only, by
  `VirtualMachineSupervisorTests.revertsAPausedMachineWhenTheSnapshotBeforeIsRefused`. The Network pane's note for a
  shared network is the view's text while `MachineSettingsModel.network` is shared, which `offersKnownSharedNetworks`
  checks; only `MachineSettingsUITests.testSharedNetworkShowsTheRestartNote` sees the note.
  On this Mac (macOS 27, 12 cores, 24 GiB): Hypervisor.framework reports 64 vCPUs, a 36-bit default and a 40-bit
  largest guest address size and 128 KiB redistributors in a region of 32 MiB, so the host's 12 cores and 24 GiB bind
  first. The GIC layout's amendment: `HypervisorLimitsTests.runsMachinesOnThisMacsRedistributorRegion` and
  `refusesARegionPastTheNextDeviceNamingBothSizes`, and ADR-0018's probe.

## Context

UI-04 asks for snapshots in the app: a list with images, create, revert, delete, automatic snapshots and undoing an
agent's session. UI-05 asks for settings per machine: CPUs, memory, display, network, shares and clipboard, with disk
resize once ST-01 lands and USB once WE-16 and NW-07 do.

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
   - A listing gives what deleting each snapshot frees: the sum of `ATTR_CMNEXT_PRIVATESIZE` (`getattrlist(2)`) over
     its files, a lower bound, since blocks two snapshots share count for neither. The saved memory's size shows
     apart.
   - A snapshot is found by identifier, or by a name only it has; a name several share is refused with their
     identifiers. Take Snapshot and Rename refuse a name in use. Automatic snapshots may share names.
2. **Reverting.**
   - First osmatesd snapshots the current state, unless the policy says no or the machine is ephemeral. If that fails,
     nothing is reverted. A machine the host holds, for disk space or its TPM, cannot be snapshotted (ADR-0046); it is
     reverted without, the result says so, and an `automaticSnapshotFailed` event follows. A machine that is starting
     is waited for, as ADR-0077's session snapshot waits; one that is shutting down is stopped, its disks are saved,
     and it stays stopped.
   - One domain rule, `MachineConfiguration.savedBeforeRevert`, says what is saved first: the disks, the whole
     machine, nothing because the host holds it, or nothing asked. osmatesd acts on it, and the app's alerts, the
     machine window's and `vm undo-session`'s question say it.
   - The machine counts as being reverted from that snapshot on, so that hardware changes, starts and other snapshots
     are refused meanwhile. Retention never deletes the snapshot the revert goes to, and deleting it is refused until
     the revert ends.
   - Undo Agent Session reverts the same way: it saves the machine first, and only then does ADR-0077 end the session,
     so that a save that fails leaves the session going and nothing reverted. The snapshot before it is named "Before
     undoing <client> session", so that the undo can be taken back.
   - A memory snapshot brings back its CPUs, memory and display, so that memory meets the configuration it was saved
     with. A disk-only snapshot keeps today's. The disk size follows the snapshot's.
   - Saved memory that does not load (`MachineRestoreFailure.notRestored`: Virtualization's
     `restoreMachineStateFrom` failing, or the engine's saved state not fitting before anything is built) leaves the
     machine stopped, and osmatesd starts the reverted disk in a new worker from the configuration; the machine's
     status says why. A failure after the memory loaded stops the machine and fails.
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
   window takes every link: a question's goes to ADR-0077's sheet, a machine's (`AppLink`, parsed strictly) opens or
   brings forward that machine's window. The link and the window name panes with one domain enum,
   `MachineSettingsPane`. The machines' windows match no event and have no File > New Window. A link never changes a
   machine.
6. **One path for settings.** `MachineSettingChange` (ADR-0045) gains CPUs, memory, network (private NAT or a shared
   network by name, with the same MAC address) and the snapshot policy. A share's Read Only flag changes through the
   share of the same name, which already replaces the share live. ST-01 adds the disk size.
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
   - Storage and USB come with ST-01, and WE-16 and NW-07. Agents' grants stay in the app's Settings, where ADR-0077
     put them. Shares on Virtualization machines stay with DV-02.
9. **Surfaces.** The CLI has `vm set --cpus --memory --network`, and `snapshot list`, `edit` and `auto`
   (`--[no-]before-reverting`, `--every`, `--[no-]memory`, `--keep`); `vm undo-session` asks with what is saved first
   and says which snapshot it saved, or why none. MCP gets no tool: `vm_snapshots` and `vm_revert` tell agents what
   was taken, and settings stay the person's.
10. **Code.** `AutomaticSnapshots` is a use case beside `JobQueue`; retention and limits are the library's; the
    supervisor's `takeSnapshot(of:origin:)` takes every snapshot, ADR-0077's session snapshot among them. The app's
    models, `SnapshotsModel` and `MachineSettingsModel`, live in `OSMatesPresentation` with unit tests; the app and the
    worker compose and draw.
11. **UI tests.** They join `UITests.xctestplan` and run through `make uitest` against the signed app and the daemon.
    Each test makes its own Debian machine with `vm create` and deletes it, rather than the prepared Linux machine the
    owner's decision named: nothing to prepare or keep in step. The session test first allows the test runner with
    `osmates agents allow`, as CONTRIBUTING says. They need Automation Mode, once, on the Mac that runs them.
12. **Bundles.** Nothing is released, so `config.json` needs `snapshotPolicy` and each manifest needs `origin`,
    `hardware` and `isKept`; existing bundles are edited by hand, and one osmatesd cannot read is left out of the
    library with a log line.

Not chosen:

- Snapshots as a tab of the library window: little room, and the machine window could not show it.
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
- Shares on macOS machines now: they move the guest tools' installer and belong to DV-02.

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
