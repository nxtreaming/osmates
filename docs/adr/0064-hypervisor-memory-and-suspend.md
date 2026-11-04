# ADR-0064: The engine saves a running machine's processors, devices and memory, for snapshots with memory and to suspend it

- Status: proposed. Parts 1 to 4 of roadmap WE-03. Part 1: the day-0 probes, and the save and restore of the vCPUs,
  the GIC, the guest's counter and the memory. Part 2: every device's state, snapshots with memory of a running
  machine and their revert, and the VM Generation ID. Part 3 (points 15 to 19): suspend and resume on both engines,
  quitting by suspending, `vm suspend`, and the event of a resume from saved memory. Part 4 (points 20 to 23) is for
  the 50 reverts in a row of the roadmap's criterion. Point 2 uses the snapshot hold of
  [ADR-0053](0053-disk-image-copies-take-the-clone-work.md) as it is. Part 2 supersedes
  [ADR-0029](0029-hypervisor-snapshots.md) point 2's refusal of memory and its consequence that `--memory` fails,
  and amends:
  - [ADR-0013](0013-live-snapshots.md) points 1 and 3: a snapshot with memory first needs the machine's memory and
    1 GiB more of the volume's space for important use, on either engine;
  - [ADR-0021](0021-hypervisor-acpi.md) point 2: the DSDT has the VM generation counter when the machine has a
    generation;
  - [ADR-0050](0050-hypervisor-battery.md) and [ADR-0027](0027-power-button.md) point 1: bit 11 of the event
    selector is the generation's change;
  - [ADR-0028](0028-windows-guest-agent.md) point 2: a restored serial port has no connection and drops DCD and DSR;
  - [ADR-0033](0033-clones-and-runs.md) point 3: a clone of a Windows machine gets a new VM generation;
  - [ADR-0042](0042-virtio-net.md) point 7: a restored network device takes its link down and up again;
  - [ADR-0043](0043-shared-folders.md): a share's FUSE session goes with the saved machine;
  - [ADR-0044](0044-display-follows-the-window.md): a restored display keeps its saved size and scale, which the
    machine's configuration follows before the agent answers;
  - [ADR-0048](0048-the-machine-window.md) point 14: the window's Include Memory is on by default on the engine too;
  - [ADR-0055](0055-windows-suite-on-a-base-install.md) point 1: `memory-snapshot` after `snapshot-revert`, 48 steps
    in all; and point 11: a revert waits as a start does, and its new worker runs the run's own machine, not a second
    guest;
  - [ADR-0057](0057-device-ids.md): the generation counter's `_HID` `OSMT0001`, unregistered, joins its table.

  Saves the state of the devices of [ADR-0018](0018-hypervisor-engine.md) decision 2,
  [ADR-0020](0020-hypervisor-devices.md), [ADR-0023](0023-optical-discs.md), [ADR-0030](0030-virtio-gpu.md),
  [ADR-0046](0046-hypervisor-disk-io.md), [ADR-0051](0051-firmware-trust-setup-and-tpm-state.md) point 8,
  [ADR-0059](0059-usb-remote-wakeup.md), [ADR-0065](0065-windows-clock-keeps-local-time.md) and
  [ADR-0066](0066-keys-at-a-measured-pace.md), as each one's status says. Does what
  [ADR-0022](0022-hypervisor-tpm.md) and [ADR-0039](0039-hypervisor-smbios.md) left for later: the TPM's volatile
  state in a snapshot, and the VM Generation ID. [ADR-0075](0075-disks-give-freed-blocks-back.md) adds to part 2's
  NVMe state, in place, whether Identify offers Dataset Management, which a restore keeps.
  [ADR-0105](0105-the-engines-tpm-is-a-crb-except-for-windows.md) adds the TPM's CRB state to part 2.
  [ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md) checks point 14's room for memory in osmatesd too,
  before it asks the worker, waiting for the library's trash, and adds 6 GiB of free space for every snapshot.

  Part 3 amends:
  - [ADR-0005](0005-process-model.md) point 3: a worker asked to quit suspends its machine, and osmatesd stops a
    machine through the worker's session instead of asking it to quit;
  - [ADR-0027](0027-power-button.md): `vm stop` asks the worker's session to stop the machine, not the worker to quit;
  - [ADR-0013](0013-live-snapshots.md): a Virtualization.framework machine suspends with `saveMachineStateTo` when
    `validateSaveRestoreSupport` takes its configuration, and a suspended machine's snapshot with memory clones its
    suspension;
  - [ADR-0014](0014-machine-bundles.md) points 1 and 2: a bundle holds `suspended/`, which the machine's worker writes
    and deletes;
  - [ADR-0036](0036-mcp-surface.md) point 1: `vm_suspend` joins the machines and `vm_stop` takes `discard_memory`,
    39 tools;
  - [ADR-0048](0048-the-machine-window.md) points 2, 3, 15 and 16: the Machine menu and the Dock menu have Suspend,
    the subtitle says Saving Memory and Suspended, Quit suspends, and a suspended machine's window offers Resume;
  - [ADR-0049](0049-shut-down-through-the-guest-agent.md)'s first consequence: the worker's Quit suspends;
  - [ADR-0055](0055-windows-suite-on-a-base-install.md) point 1: `suspend` after `memory-snapshot`, 59 steps in all;
  - [ADR-0060](0060-stops-wait-for-windows-servicing.md) point 5: a Quit shuts down only a machine that cannot suspend;
  - [ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 9: what reaches a suspended machine's guest is
    refused before the session takes its lease;
  - [ADR-0085](0085-the-agents-pointer-and-taking-control.md): a suspended machine has no agent to take control from
    or resume, so Take Control and Resume Agent are refused with how it resumes, and End Agent Session ends the lease;
  - [ADR-0088](0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md): a suspended machine's disk does
    not grow.

  Suspending a Virtualization.framework machine is the same decision as the engine's, with the framework's own save,
  so it has no ADR of its own.

  Points 14 and 15 are amended by [ADR-0079](0079-snapshots-and-machine-settings.md) point 13 (2026-10-27). Point 14:
  the guest agent flushes before a snapshot with memory too, on both engines, so that its disks boot on their own
  should the memory not load. Point 15: a Linux machine on Virtualization.framework with USB devices, such as a
  display's keyboard and pointer, cannot suspend while its guest leaves their USB controller without a driver, or
  while its agent has not told; its memory would never load. The suspend is refused before anything is staged, with
  the reason, and a quit can only shut it down.

  Point 15 is amended by [ADR-0091](0091-quitting-a-machine-asks-first.md) too: a person's quit asks, or suspends or
  shuts down as the setting says, and a suspend the person chose that fails keeps the machine; macOS's quit at a
  logout, restart or shutdown keeps suspend-else-shut-down unless the setting is Shut Down. The runner's refusal to
  suspend is the typed `SuspendRefusal`, ADR-0079's refused memory among its reasons, so a person's question about a
  machine whose memory is refused offers only Shut Down, with the reason.

  Part 4 is for the roadmap's criterion: a snapshot with memory and a revert of an 8 GiB machine, each under 10
  seconds, 50 times in a row. Probes set what it builds (Context, part 4): a revert turns the machine off, holes are
  whole mebibytes, the guest agent's flush before a snapshot has a bound, and `memory-snapshot-loop` measures it. A
  restore that maps the memory file, a read-ahead of that file and incremental saves were probed and not built. Part 4
  amends:
  - [ADR-0060](0060-stops-wait-for-windows-servicing.md) point 4 and [ADR-0013](0013-live-snapshots.md) point 4: a
    revert turns a running, paused or starting machine off once the snapshot its policy takes first is saved, on
    either engine, without the guest's shutdown; one already shutting down is still waited for;
  - the first consequence of [ADR-0049](0049-shut-down-through-the-guest-agent.md): a revert of a running machine no
    longer shuts Windows down through its agent;
  - points 6, 14 and 17 of this ADR, and its consequence that a revert lets Windows shut down first;
  - [ADR-0079](0079-snapshots-and-machine-settings.md) point 13: the guest agent's flush before a snapshot waits 2
    seconds at most;
  - [ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 10: Undo Agent Session turns a running machine
    off instead of stopping it, and starts it again;
  - [ADR-0055](0055-windows-suite-on-a-base-install.md) point 1: `memory-snapshot-loop` after `memory-snapshot`, which
    only a run that names it takes, 61 steps in all.

  Records a grey area under [ADR-0002](0002-public-apis-only.md): `MINCORE_PAGED_OUT` (point 21). It does DV-11's
  resume step in `IntegrationTests.Unattended`.

  Point 20 was amended on 2026-10-27, after part 4's review: a revert of a machine whose worker has not checked in
  force-quits that worker, where it failed for want of the worker's session, and an ephemeral machine that stops
  during a revert waits for the revert's end to be deleted.

  Points 1, 7 and 16 are amended by [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md):
  the engine's saved state records the engine's revision, and before 1.0 a restore refuses another revision as another
  format; memory that an update saved and that does not load, or whose record cannot be read, is discarded and the
  machine boots from its disk.

  Point 7 is amended by [ADR-0096](0096-a-machine-on-the-engine-keeps-the-processor-it-was-made-with.md): the MIDR_EL1 a
  restore checks is the machine's, which the restore's vCPUs get as a start's do; memory saved where
  Hypervisor.framework took it does not restore where it does not, since the MIDR_EL1 differs.

  Points 6 and 8 are amended by [ADR-0097](0097-the-engines-guest-memory-counts-once.md): a save reads and a restore
  writes guest memory from `hv_vm_allocate`, which nothing maps from the file, and the state probe reports the pages it
  never touched.

  Point 16 was amended on 2026-10-28, after group run 5, where a machine from a spec file without
  `machineIdentifierFile` suspended on Virtualization.framework and its memory never loaded ("invalid argument"): the
  framework restores memory only into the machine identifier it was saved with, and such a spec got a new identifier
  at every start. Its suspend keeps the platform's identifier in the saved state as `machine-identifier.bin`, and a
  start from that saved state takes it. A library machine keeps its identifier in its bundle as before, and its saved
  state holds none; only a library machine takes snapshots, so a snapshot never holds one.

  Points 9 and 10 are amended by [ADR-0099](0099-engine-machines-play-and-record-through-a-usb-audio-device.md): the USB
  audio device saves its standard requests' state and alternate settings, the xHCI each endpoint's type and payload,
  each isochronous endpoint's judged TDs and last target, each port's slot and the guest's counter at Run/Stop; the
  quiesce parks the isochronous scheduler.
  Amended by [ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md): saved memory that does
  not load names the build it was saved on and this Mac's, and offers a start from the disk; the Mac's macOS is
  recorded as "27.0.1 (26A434)".
  Whether the guest's counters behave across a sleep of the host:
  [ADR-0109](0109-a-machine-pauses-while-the-mac-sleeps-and-may-keep-it-awake.md), under Measurements.
  Point 15 is amended by [ADR-0111](0111-the-menu-bar-extra-lists-running-machines-while-osmates-runs.md): the
  worker records a `suspendable` event when it can or cannot suspend the machine now, and osmatesd lists it as the
  status's `canSuspend`.
  Point 9 is amended by
  [ADR-0113](0113-engine-wheels-turn-by-parts-of-a-notch-and-capture-pointer-holds-a-relative-mouse.md): a HID device
  saves its feature reports, the xHCI its ten ports and virtio-gpu its cursor's hot spot.
  Point 18 is amended by [ADR-0123](0123-a-machine-can-start-when-the-person-logs-in.md): a suspended machine whose
  Start at Login is on resumes at the next login.
  Amended by [ADR-0114](0114-windows-drivers-change-after-a-snapshot-and-the-firmware-framebuffer-is-the-way-back.md): a
  run on the basic display saves no memory, so suspend and snapshots with memory are refused and a quit shuts it down.
  Point 16 is amended by
  [ADR-0134](0134-a-linux-machine-runs-x86-64-programs-through-rosetta-when-the-person-turns-it-on.md):
  a suspension records whether its run had Rosetta's share, and its resume has it so whatever the setting says; a Mac
  without Rosetta refuses that resume with the action that starts the machine from its disk.
  Point 16 is amended by
  [ADR-0144](0144-a-macos-machine-on-virtualization-plays-and-records-with-the-sound-it-started-with.md) (2026-11-03):
  a suspension of a Virtualization.framework run records the streams the worker built for it, its source included,
  and its resume has them whatever the settings say, as the framework restores no other sink.
  Point 16 is amended by
  [ADR-0086](0086-egress-is-filtered-in-the-worker-and-on-virtualization-only-while-a-policy-limits-it.md)
  (2026-11-04): a suspension records its run's network path, `direct`, `detached` or `filtered`, which its resume
  takes under the policy of the moment; a record without it is not resumed, and the machine stays suspended.
  Point 12 and part 2's DVD drive bullet are amended by
  [ADR-0152](0152-a-disc-goes-in-and-out-while-the-machine-runs.md) (2026-11-04): the shape counts the DVD drives and
  not their discs; the drive's state names its disc's size or none, and a restore with another disc or none is a
  change or a removal the guest is told of, never a refusal. Point 16: a suspension of a Virtualization.framework run
  records whether it had the xHCI controller for discs, and its resume attaches the discs between the restore and the
  resume.
- Date: 2026-10-19; part 2 2026-10-23; part 3 2026-10-26; part 4 2026-10-27
- Evidence: `MachineStateTests`, `GuestCounterTests`, `MemoryImageTests`, `MachineProcessorsTests`, `MachineHoldsTests`,
  `VirtualCPUTests`, `VirtualCPUThreadsTests`; `IntegrationTests.HypervisorEngine.restoresEveryRegisterAndTheGIC`, which
  runs the state probe, `OSMatesStateProbe`, both ways; the day-0 probes of `docs/spikes/probes/we03`. Every run below
  was on 2026-10-19 on an M4 Pro Mac with 24 GB of memory and FEAT_SME2, macOS 27.0.1 (26A434), its internal SSD under
  APFS. The Windows runs were on throwaway clones of `winbase-409f8a5` (Windows 11 build 26300.9457), one with a log of
  each vCPU's timer registers added to `VirtualCPU` for the run and not kept.
  - Part 2: the save and restore tests in `DeviceStateTests.swift`, which extend `VirtqueueTests`, `VirtioPCITests`,
    `VirtioNetTests`, `VirtioGPUTests`, `VirtioFileSystemTests`, `XHCITests`, `USBInputTests`, `USBSerialPortTests`,
    `USBMassStorageTests`, `OpticalDriveTests`, `TPMInterfaceTests` and `TPMCommandResponseBufferTests` and hold
    `SavedDevicesTests`; `NVMeTests` (`restoresQueuesAndOutstandingEventRequests`,
    `keepsTheCompletionQueuesPhaseAndHead`, `keepsTheCompletionsThatWaitForRoom`, `quiescesBeforeSaving`,
    `refusesAQueueOutsideMemory`); `MachineStateTests` (`roundTripsEveryDeviceKind`, `refusesAnotherMachine`);
    `MachineDisplayTests.announcesARestoredScanoutWithoutShowingIt`; `GenerationCounterTests`; `ACPITablesTests`
    (`describesTheGenerationCounter`, `linksTheGenerationBlob`, `leavesTheCounterOutWithoutAGeneration`); `TPMTests`
    (`restoresVolatileState`, `forgetsVolatileStateAtTheNextReset`); `FUSEServerTests`
    (`restoresTheGuestsNodesAndOpenFiles`, `answersNoEntryForAFileReplacedSinceTheSave`); `MachineGenerationTests`;
    `MachineLibraryTests` (the generation's tests);
    `VirtualMachineSupervisorTests.revertsAWindowsMachineToItsMemoryWithANewGeneration`; `VirtualMachineRunnerTests`
    (`refusesAMemorySnapshotWithoutRoom`, `takesAMemorySnapshotWithRoom`,
    `takesAMemorySnapshotWhenItsRoomCannotBeRead`);
    `VirtualMachineRunnerDisplayTests.takesTheDisplayOfTheRestoredState`; `FileMachineStoreTests`
    (`reportsTheBundlesVolume`, `readsTheVolumeOfAFolderNotYetMade`); one run of `OSMatesHypervisorTests` under the
    Thread Sanitizer, which reported no race (its one failure, a 20 ms window of
    `USBInputTests.typingStopsAtTheNextKeyChangeWhenCancelled` at a host load of 19, passed when the suite ran again);
    the Windows suite's `memory-snapshot` step.

    On 2026-10-23, on the same Mac and macOS, on throwaway clones of `winbase-dd8add0` (Windows 11 build 26300,
    8 GiB, 4 vCPUs) under a host load of 12 to 40, with the Mac's memory compressor holding up to 18 GB: Windows bound
    `OSMT0001` at the first start as the Microsoft Hyper-V Generation Counter. Five snapshots with memory and their
    reverts followed, three by a script and two through the `memory-snapshot` step of `IntegrationTests.Windows`. The
    four restores whose worker log was kept took 2.0 to 2.2 s in the new worker for 3.5 to 5.8 GiB of data, the GIC
    through its data. The agent answered 26 to 49 s after the script's reverts began (16 to 25 s after the command
    returned), and 80 and 45 s after the step's began. The script's saves held the guest 15.8, 79.2 and 42.7 s, of
    which writing 3.5, 4.7 and 5.4 GiB took 15.0, 61.5 and 34.3 s; the step's held it 155.6 s, 136.4 s of it writing
    5.8 GiB, in its second run, and took 261 s from the command in its first, whose hold was not logged. After every
    revert `IOCTL_VMGENCOUNTER_READ` read a new value, Windows' uptime went on from the saved one, its clock was within
    2 s of the Mac's, the TPM was ready, the adapter had an address after the link's bounce, a file written after the
    snapshot was gone, and the display was 2880x1800 at 200% as saved. In the step's second run a read left waiting
    in event-driven mode since before the snapshot returned the new value at the revert, so the generic event device's
    Notify reaches `vmgencounter.sys`.

    Not checked: keys after a revert. In the step's second run, the one that tried, 100 characters typed into the
    Notepad that was open reached no document, and the focused window after them was no longer Notepad but one of a
    single element. The step read Notepad's text from the focused window only, so that run cannot tell keys that never
    came from keys that reached Notepad before the focus moved. The step now types into Notepad before the save too,
    and a miss after the revert records where the keys went: a screenshot, Notepad's document in any window, the
    focused window, the foreground window's process, title and class, the modifiers Windows holds down, Caps Lock, the
    time since Windows' last input, `vm info`, the events since the revert and the worker's lines since it, the USB
    ports restored in U3 among them. The runs of 2026-10-24 below check it. Shares across a revert, the keyboard's and
    the tablet's reports that wait at a save, and a keyboard whose port the guest had suspended at the save, have unit
    tests only.

    On 2026-10-24, on the same Mac and macOS: `restoresEveryRegisterAndTheGIC` had failed in 2 of 8 runs on
    2026-10-23, with vCPU 0's and vCPU 1's redistributors swapped through the data each time. The state probe saving
    with its vCPUs created in index order and restoring with them created in reversed order swapped them 3 times of 3:
    vCPU 0 took the SGI left pending for vCPU 1, and through the registers alone every register came back while the
    data read back differed from the saved. With the vCPUs created on their threads all at once, as before, 5 runs of
    20 at a host load of 14 to 26 had a restoring process create them in another order than the saving one: 3
    restores through the data swapped the redistributors, and 4 through the registers read back other data. Created
    one at a time in index order, 20 of 20 runs passed at a load of 15 to 51, and the test passed 3 of 3.

    On 2026-10-24, on the same Mac and macOS, the `memory-snapshot` step passed 4 times of 4 on throwaway clones of
    `winbase-dd8add0` with the desktop signed in: keys typed into Notepad reached it before the save and after the
    revert, a read left waiting since before the snapshot returned the new generation, and the other checks above held.
    The snapshot took 4.57 to 54.23 s, the revert 5.15 to 20.07 s, and the agent answered 8.96 to 32.70 s after the
    revert. On a calm host (load 4.5 to 5.3) they were 4.57, 19.62 and 23.36 s, with the Mac's swap growing from 4.9 to
    6.3 GB during the revert, so the revert is over part 4's 10 s gate. In 3 runs a Ubuntu 26.04 disk prepared on the
    engine, in a bundle made by hand since no product path puts Linux on the engine yet, took two snapshots with memory
    in a row while a program wrote and counted. Each revert resumed the program at the saved count without a boot, in
    3.5 to 3.8 s on a calm host; a marker written after the snapshot was gone, the link went down and came back with an
    address, keys reached evdev through the USB ports restored in U3, the tablet moved, the display stayed live, and the
    generation changed. Ubuntu binds no driver to `OSMT0001`.
  - Part 3: `VirtualMachineRunnerSuspendTests`, `VirtualMachineSupervisorTests` (the tests in
    `VirtualMachineSupervisorSuspendTests.swift`, `stopsThroughTheWorkerNotByQuitting`,
    `anEphemeralStopTheWorkerDoesNotTakeIsForcedPastTheBound` and `refusesASuspendedMachine`),
    `VirtualMachineSupervisorLeaseTests` (`aSuspendedMachineHasNoAgentToTakeOrGiveBack`,
    `anUnreadableSuspensionNamesItsDiscard`), `AgentGateTests.anAgentsInputOnASuspendedMachineTakesNoLease`,
    `JobQueueTests.suspendsAsAJob`, `MachineLibraryTests`
    (`specCarriesTheSuspensionPlace`, `installSpecsHaveNoSuspensionPlace`, `readsAndDiscardsASuspension`,
    `readsASuspensionItCannotDecodeAsHeld`, `sameGenerationOnResume`), `FileMachineStoreTests` (the tests in
    `FileMachineStoreSuspensionTests.swift`), `SuspensionTests` with `VirtualMachineSpecTests` and
    `MachineConfigurationTests` (`ephemeralMachinesHaveNoSuspensionPlace`), `HypervisorRestoreTests`,
    `MessageEnvelopeTests` (`encodesSuspendAndStopForTheWorker`, `encodesSuspendMachineAndAStopThatDiscards`),
    `VirtualMachineToolboxSuspendTests`, `MachineCommandsTests` (`enablesSuspendOnlyWhenTheMachineCanSave`,
    `aSuspendedMachineOffersOnlyTheEndOfItsAgentsSession`),
    `LibrarySuspendedEntryTests`, `LibraryModelTests.aResumeThatStaysSuspendedShowsNoWindowLater`,
    `MachineSettingsModelTests` (`hardwareIsNotEditableWhileSuspended`, `asksToResumeAndShutDownASuspendedMachine`),
    `SnapshotsModelTests.memoryIsOnForASuspendedMachine` and `WindowsSuitePlanTests.listsTheSuitesSteps`. The engine's
    order, a state this host refuses after the machine is built leaving the suspension in place, needs the hypervisor
    entitlement, which the unit tests lack; the group run checks it on a Windows clone. Its guest checks run in the
    group run on main: `IntegrationTests.Suspend` (`suspendsAMachineFromASpecFile`,
    `suspendsAndResumesADebianMachine`), `IntegrationTests.HypervisorEngine.suspendsAndResumesLinuxWritingToItsDisk`,
    the Windows suite's `stops`, `desktop-run` and `suspend` steps on a clone of `winbase-dd8add0`, and the suspend of
    `IntegrationTests.MacOS`. `stops` and `desktop-run` check point 17 on Windows: `vm stop` at the desktop and at the
    login screen through the agent within 28 s, and an ephemeral clone's end.
    The engine's test suspends a machine from a spec file while it writes, hashes and counts on its NVMe disk without
    a pause, so that the queues point 15 saves run on the same disk after the resume. Where the design named Ubuntu
    26.04, it boots Debian 13 with Secure Boot and the TPM, as `bootsLinuxWithSecureBootAndATPM` does, to compare PCRs
    0, 1 and 7, and it checks no VM generation, which no Linux machine has in this build.

    After group run 5 (2026-10-28, main `e11e29d`): point 16's amendment has `VirtualMachineConfigurationBuilderTests`
    (`aResumeWithoutAnIdentifierFileTakesTheSavedOne`, `aSaveKeepsTheIdentifierOnlyWithoutAnIdentifierFile`,
    `refusesASavedIdentifierItCannotRead`), and the group run on main runs `suspendsAMachineFromASpecFile` again. The
    run's other failures were the tests': `suspendsAndResumesADebianMachine`'s counting loop died with `vm exec`'s
    process group and now runs under `setsid`; `suspendsLinuxOnTheEngineInARow` read the save's line from `vm logs`,
    which holds only the resumed worker's lines, and now reads the unified log; and the engine test's PCRs read
    `ENOENT` before any suspend. A probe on 2026-10-28 found why: the kernel of Debian's `generic` image,
    6.12.113+deb13-arm64, which the catalog has used since `d5a3f0a3` on 2026-10-27 (ADR-0079 point 13), builds no
    `tpm_tis` (`CONFIG_TCG_TIS` not set, `tpm_crb` built in), so `MSFT0101` has no driver and no `tpm0`. The
    `genericcloud` image's 6.12.113+deb13-cloud-arm64 bound it on 2026-10-25 (`tpm_tis MSFT0101:00: 2.0 TPM` in
    `bootsLinuxWithSecureBootAndATPM`'s console), and Ubuntu 26.04's 7.0 kernel binds it and lists the engine TPM's
    sha1, sha256, sha384 and sha512 banks. Both engine tests that boot `debian-13` with a TPM lost their driver with
    that move. The TPM's banks stayed as they were; the test printed what the guest had of a TPM and recorded a known
    issue when it had none. That left open the engine's TPM over a CRB, or an image whose kernel has `tpm_tis`, for
    the engine's TPM tests. [ADR-0105](0105-the-engines-tpm-is-a-crb-except-for-windows.md) answers it: a machine
    whose guest is not Windows gets a CRB, which `tpm_crb` binds, and the test fails again without `tpm0` or with
    PCRs 0 and 7 unmeasured. Group run 6 (2026-10-29, main `8da8bfb`): `suspendsAMachineFromASpecFile`,
    `suspendsAndResumesADebianMachine`, `suspendsAndResumesLinuxWritingToItsDisk` (with `tpm_crb`, no known issue)
    and `suspendsLinuxOnTheEngineInARow` passed; the five saves wrote 1496 to 1500 MiB.
  - Part 4: `MemoryImageTests` (`writesWholeMebibytesAndLeavesBlocksWithoutDataAsHoles`,
    `writesUntouchedPagesAsZerosWithoutTouchingThem`, `readsBackEveryByte`, `leavesHolesAsZeros`,
    `writesARunOfBlocksInFewCalls`, `finishesShortWrites`, `failsCleanlyWhenAWriteFails`), also under the Thread
    Sanitizer, and `writesUntouchedPagesAsZerosWithoutTouchingThem`, the test of the zero buffer, fails when the writer
    reads the untouched pages; `VirtualMachineSupervisorTests` (`revertTurnsTheRunningMachineOffWithoutAskingItsGuest`,
    `revertsWithNothingSavedFirstByTurningItOffAtOnce`, for a policy that saves nothing and an ephemeral machine,
    `revertsAMachineWhoseWorkerHasNotCheckedInByForceQuittingIt`, `deletesAnEphemeralMachineARevertLeavesStopped`
    (its files fail, no room to start it, or it was shutting down), `stopsAMachineThatShutsDownBeforeSavingIt`,
    `aFailedSnapshotBeforeRevertingStopsTheRevert`, `revertsAStartingMachineOnceItRuns`,
    `revertsAPausedMachineWhenTheSnapshotBeforeIsRefused`, `revertTurnsOffAMachineThePersonPausedOnceItIsSaved`,
    `revertingToMemoryTurnsTheMachineOffAndResumesItFromTheSnapshot`,
    `aRevertOfAMachineThatShutsDownForcesOnlyPastTheOldBound`, `aRevertOfAMachineWhoseShutdownEndsIsNotForced`,
    `aRevertOfAMachineThatDoesNotTurnOffRevertsNothing`, `aCancelledRevertRevertsNothing`),
    `VirtualMachineSupervisorLeaseTests.undoTurnsOffAndStartsARunningMachine`, `VirtualMachineRunnerTests`
    (`takesTheSnapshotOnceTheAgentsFlushOutlastsItsBound`, with and without memory,
    `countsTheDisksFlushedWithinTheBound`) and `WindowsSuitePlanTests.runsTheMemorySnapshotLoopOnlyWhenNamed`; the
    probes of Context, part 4. Its guest checks run in the group run on main: the Windows suite's
    `memory-snapshot-loop`, with `snapshot-revert`, `memory-snapshot`, `suspend`, `settings-and-session` and `shares`,
    on a clone of `winbase-dd8add0`; `IntegrationTests.HypervisorEngine.suspendsLinuxOnTheEngineInARow`, the canary of
    point 21; `IntegrationTests.Snapshots.timesMemorySnapshotsInARow` and `IntegrationTests.MacOS`, which report
    Virtualization.framework's times; and `IntegrationTests.Unattended`'s resume.

## Context

[ADR-0013](0013-live-snapshots.md) saves a Virtualization machine's memory with `saveMachineStateTo` and restores it
into a new machine. The engine of [ADR-0018](0018-hypervisor-engine.md) has nothing to save it with, so
[ADR-0029](0029-hypervisor-snapshots.md) refuses `--memory` and a revert boots the disk. Roadmap WE-03 asks for the
vCPUs, the GIC, the timers, every device and the memory; suspending a machine when its app quits; a VM Generation ID
that changes at a revert; and a snapshot with memory and a revert of an 8 GiB machine, each in under 10 seconds, 50
times in a row. It is done in four parts. This one saves and restores what the processors hold and the memory.

What Hypervisor.framework gives, from the macOS 27 SDK's headers and Apple's documentation:

- `hv_gic_state_create` takes the GIC's state while no vCPU runs, and `hv_gic_state_get_data` gives "the complete
  serialized state of the device, except for the GIC cpu registers", stable and versioned. `hv_gic_set_state`
  restores it after the GIC and the vCPUs exist and before any vCPU runs, and "can fail if a software update has
  changed the host". The distributor's and redistributors' registers can also be read and written one by one, by
  their GICv3 offsets; there is no GICR_WAKER.
- The ICC registers and every vCPU register are read and written on the vCPU's own thread: the general, SIMD and
  system registers, SME's from macOS 15.2, a pending SError from macOS 27. Entering or leaving streaming mode zeroes
  the Z and P registers and sets FPSR's flags.
- `hv_sys_reg_t` has the EL1 registers, the pointer authentication keys, the debug registers, MIDR_EL1, the ID_AA64
  registers, the virtual timer, and the physical timer when the machine has a GIC. It has no PMU register.
- `hv_vcpu_set_vtimer_offset` sets `CNTVCT_EL0 = mach_absolute_time() - offset`, and `mach_absolute_time` counts from
  the host's last boot.
- `hv_vm_map` maps one region made with `mmap` or `mach_vm_allocate`.

The engine already holds its vCPUs out of the guest for a snapshot of its disks, with the guest's counter standing
still ([ADR-0053](0053-disk-image-copies-take-the-clone-work.md)), and every vCPU follows one count of the time the
machine was held.

The day-0 probes measured what the design could only assume:

- **Memory to a file.** 8 GiB of memory without zeros, written in 64 MiB stripes with `F_NOCACHE`, then
  `F_FULLFSYNC`: 16.3 s on one thread, 3.9 s on four, 4.5 s on eight. Read back into new memory: 2.2 s on one or four
  threads, 2.7 s on eight. With half the 1 MiB blocks zero and a quarter of the other blocks' 16 KiB pages, leaving out
  the zero pages wrote 3,060 MiB in 50,195 runs in 3.5 s, and reading them back took 2.3 s. APFS had filled 50 MiB of
  the gaps after the sync, and no more 35 s later; punching the 50,181 runs of zeros took 1.3 s on one thread and gave
  that room back. Leaving out only whole zero 1 MiB blocks wrote 4,082 MiB in 2.6 s, which APFS took as 5,053 MiB until
  it was punched, and read back in 0.7 s.
- **What the framework takes.** All 109 EL0 and EL1 registers of `hv_sys_reg_t` that the engine saves read and take
  their value back, 16 breakpoints and 16 watchpoints among them, but ACTLR_EL1 takes only its TSO bit. A vCPU starts
  with a vtimer offset of 0. Every ID_AA64 register takes its own value back, and every one with a field above zero
  takes a lower value too. The vCPU configuration's ID_AA64PFR0_EL1 leaves out the GIC (bits 27:24 at 0) that a vCPU
  of a machine with a GIC reads as 1. The GIC has SPIs 32 to 1019, and its data takes 126,529 bytes. SME's largest
  vector is 64 bytes.
- **Restoring in another process.** The state probe saved two vCPUs running a small guest and restored them into a new
  VM in another process, through the GIC's data and through its registers alone. Both ways every register read back as
  saved: the system, ICC, SME, debug and timer registers, the running priority, the SError and every register of the
  GIC. The GIC's data, read again after the registers alone restored it, equalled the saved data when both processes had
  created their vCPUs in the same order (decision 4). The guest then took its pending SPI and SGI, its virtual timer and
  its physical timer on both vCPUs. Its virtual count when it unmasked interrupts was within 0.1 ms of the saved count
  plus the time since the probe let it run.
- **The physical counter.** The guest's CNTPCT_EL0, read right after CNTVCT_EL0, was 8 to 78 µs above it, while it
  trailed `mach_absolute_time` by the 56 to 60 ms the saving process held its machine before the guest ran, and by
  0.16 s and 3.8 s in one run's restoring processes. Hypervisor.framework offsets the guest's physical counter by the vtimer offset
  too, on this Mac.
- **Windows.** Build 26300.9457 ships `wgencounter.inf`, which binds `VM_Gen_Counter` on Arm64 to `vmgencounter.sys`,
  the service `gencounter`. The log read each vCPU's CNTV_CTL_EL0, CNTP_CTL_EL0 and CNTP_CVAL_EL0 as it powered off,
  at the restart of a clone's first start and at its shutdown 3 minutes later, after a pause and a resume, and at its
  thread's end. Each time each of the 4 vCPUs had CNTP_CTL_EL0 at 4, disabled, and CNTP_CVAL_EL0 at 0: Windows did
  not set the physical timer. CNTV_CTL_EL0 was 2, masked and disabled, at the shutdown. The log would also have
  counted the timers at each WFI the engine handled, but the engine handled none: with the GIC, Hypervisor.framework
  waits at WFI inside `hv_vcpu_run` ([ADR-0046](0046-hypervisor-disk-io.md)). So it has no count of the timers' use
  in between.
- **Not checked.** The counter's base across a sleep of the host: the development Mac is in use and is not put to
  sleep.

Part 2 saves the devices too, and has the product take snapshots with memory. What it builds on:

- The devices keep their state in Swift objects, and some of them work off the vCPU threads: the TPM's commands, the
  NVMe I/O threads, virtio-net's two directions, the virtio GPU's and the file system's queues, and the wakes the
  serial port and the input send the USB controller. Each may write guest memory or raise an interrupt after the vCPUs
  left the guest.
- libtpms 0.10.2: `TPMLIB_GetState(TPMLIB_STATE_VOLATILE)` of a running TPM returns `TPM2_VolatileAllStore`.
  `TPMLIB_SetState(TPMLIB_STATE_VOLATILE)` before `TPMLIB_MainInit` loads the permanent state through the callbacks,
  checks the blob and caches it, and `_TPM_Init` takes the cached blob, which then leaves the cache
  (`src/tpm_tpm2_interface.c`, `src/tpm2/StateMarshal.c`). The next `_TPM_Init`, at a reset, reads the NV state alone.
- Microsoft's "Virtual Machine Generation ID" (2012) asks for a 16-byte value in memory the OS does not use and never
  maps uncached, a device with `_CID` and `_DDN` `VM_Gen_Counter`, a `_HID` of the vendor's own, an `ADDR` method that
  gives the value's address as two Dwords, and Notify 0x80 when the value changes. The value changes when a machine
  starts executing a snapshot, is restored from a backup, or is imported, copied or cloned; it stays at a pause, a
  resume, a reboot and the host's reboot. Windows 11 Arm64 binds `VM_Gen_Counter` with `wgencounter.inf` (part 1).
- QEMU's vmgenid (`docs/specs/vmgenid.rst`): the table loader allocates `etc/vmgenid_guid`, 4096 bytes with the value
  at offset 40, patches its address into the DSDT's `VGIA`, a DWord, and writes the value's address into the
  guest-writable `etc/vmgenid_addr` with WRITE_POINTER. EDK2's loader, which ArmVirtQemu uses, allocates a blob a
  32-bit pointer refers to below 4 GiB and measures each allocated blob into PCR 1 before it is consumed, so a value
  in the blob would move PCR 1 with every generation.
- Linux's vmgenid driver matches `VM_GEN_COUNTER` with `strcmp`; ACPICA's repair of a `_CID` string makes it upper
  case, so QEMU's `VM_Gen_Counter` matches.
- The machine's generic event device has the event selector of [ADR-0050](0050-hypervisor-battery.md), whose `_EVT`
  notifies by its bits; QEMU's GED has one interrupt for all its events.

Part 3 suspends machines. What it builds on:

- macOS asks an app to quit from the Dock and at a logout, a restart or a shutdown; `applicationShouldTerminate` may
  answer later. `NSWorkspace.extendPowerOff(by:)` "currently does nothing". `disableRelaunchOnLogin()` keeps macOS
  from launching the app again at the next login, where a worker would have no machine. The HIG asks that a Dock
  menu's commands be in the menu bar too.
- Until now osmatesd stopped a machine by asking its worker to quit, and a quit shut the machine down
  ([ADR-0049](0049-shut-down-through-the-guest-agent.md), [ADR-0060](0060-stops-wait-for-windows-servicing.md)).
- `VZVirtualMachineConfiguration.validateSaveRestoreSupport()` says whether the framework can save a configuration;
  when it cannot, `saveMachineStateTo` is to be expected to fail.
- A snapshot's saved state stays in its folder after a revert; a suspension's must be used once.

Part 4 is for the roadmap's 10 seconds, 50 times in a row, which part 3 did not meet. What it builds on:

- On a calm host a snapshot with memory took 4.57 seconds and its revert 19.62, the agent answering 23.36 seconds
  after the revert began; other runs reverted in 5.15 to 13.15 seconds, and in 19.6 to 50.1 under load. One revert's
  events show where its time went: the snapshot its policy took first, 5 seconds; Windows' shutdown, 42 seconds, part
  of it installing updates; then 3 seconds to the new worker's restore, of which splitting the reverted disk from the
  snapshot's took 1.2 and reading 2,983 MiB of memory 0.85, and the agent 1 second after. A forced stop first waits up
  to 2 seconds for the screen's thumbnail.
- A save under load held the guest up to 155.6 seconds, 136.4 of them writing 5.8 GiB: the writer reads pages the Mac
  had compressed or swapped. Point 6 reads `MINCORE_PAGED_OUT` to find those, a bit the SDK's `sys/mman.h` defines and
  `mincore(2)` does not list.
- The guest agent's flush before a snapshot had no bound; a suspend's has 5 seconds. Flushing a share's whole volume
  ends Windows' virtiofs service ([ADR-0043](0043-shared-folders.md)), so the flush reaches only the guest's disks.
- Apple's page for `hv_vm_map` asks for "a single VM region, typically allocated with mmap or mach_vm_allocate"; the
  engine already maps its firmware's files into its guests. A private mapping of the memory file could restore a
  machine without reading it, and a clone of that file with the changed mebibytes rewritten could save it. Restoring
  from a private mapping of the memory file and saving what changed against it is a known technique for virtual
  machine snapshots.

Five probes, on 2026-10-27 on the same Mac and macOS, decided what part 4 builds. They ran from patches that were never
merged, the Windows ones on throwaway clones of `winbase-dd8add0` (8 GiB, 4 vCPUs, signed in), one guest at a time:

- **Turning the machine off (P5).** Five reverts each way, interleaved, at a host load of 6 to 16: with the guest's
  shutdown a revert took a median of 7.27 s (6.91 to 13.26 s), the agent answering 11.76 s after it began; turned off
  without the last thumbnail, 1.39 s (1.28 to 2.54 s) and 5.41 s. The snapshot before the revert took 0.88 to 2.01 s
  (the screenshot 0.21 to 0.24 s, the agent's flush 0.06 to 0.95 s, the copies' split 0.6 to 0.8 s), the power-off
  0.26 s; the new worker then split the reverted disk in 0.9 to 1.5 s and read the memory in 1.3 to 2.2 s. Of 134
  flushes before a snapshot in all the probes, the 30 on a calm host took 1.903 s at most, and on a busy host up to
  10.2 s.
- **A restore that maps the file (P1, P3).** Hypervisor.framework takes a private `mmap` of the memory file, fixed over
  the machine's memory, as one region: the guest reads the file, its writes and the host's reach each other, the file
  never changes, and `mincore` marks the written pages anonymous and copied. A mapped Windows of 8 GiB had a footprint
  of 1.9 to 2.6 GiB 30 s after its restore, against 11.0 GiB after the read, since a page both the host and the guest
  touched counts twice. But in 10 cycles of each, the agent answered 14.98 s after a mapped revert began, 11.00 s with
  a read-ahead of the file, and 9.82 s after a read. A write with `F_NOCACHE` from a private file mapping copies every
  page it writes, so a save of mapped memory needs a buffer between; with one, a full save of mapped memory was 2.2 to
  7.4 s slower than one of the same memory read, in 4 of 5 interleaved pairs.
- **Incremental saves (P4).** 75 to 92% of Windows' mebibytes changed within 25 s of a revert, and 90% within 10 s. A
  clone of the file with the changed mebibytes written again took a median 0.84 of a full save's time, never half; the
  two files were equal in 3 compares of 3.
- **Hole sizes (P2, P4).** On a real Windows memory file, holes of whole mebibytes left 8,096 extents against 35,521
  with 16 KiB holes; a clone's first write split in 0.044 s against 0.403 s, and the file was freed in 0.07 s against
  0.26 s. Saves took as long with either size, beyond the host's noise.

So part 4 does not map the memory file, read it ahead, save incrementally, or keep a mapped file out of the trash while
its machine runs. Mapping and the read-ahead cost the agent's answer and the save's time that the 10 seconds need, for
the footprint alone. Incremental saves gained too little, a median 0.84 of a full save and never half, and without the
mapped restore they have no base to save against.

The probes also put the 10 seconds near what the Mac gives: a calm host saved 8 GiB of Windows' memory in 2.3 to
2.8 s, a load of 8 to 20 in 5 to 30 s, and spikes took up to 114 s; splitting the disk's copies took up to 13.2 s; and
only 2 of 28 cycles started with a load of 8 or less and 8 GiB of free, inactive, speculative and purgeable memory.

## Decision

1. **A saved state.** A folder with two files:
   - `memory.bin`: the guest's RAM from `0x4000_0000`, a sparse file of the machine's memory size;
   - `machine.plist`: a binary property list of `MachineState`, with its format number, when it was saved, the host's
     macOS build, the processor the guest saw, the guest's virtual counter, the machine's reset count, the GIC and
     each vCPU. Part 2 adds the machine's shape, its devices, its display and its VM generation (point 9).

   A property list keeps the GIC's data and the registers raw, where JSON would need base64. Both files are the user's
   only and on permanent storage (`F_FULLFSYNC`) when the save returns. Nothing is released, so the format stays 1
   whatever its shape, and no older shape is read. After 1.0, each release resumes the previous release's saved
   state, with a test at each change of the format.

2. **Holding.** A save takes the snapshot hold of [ADR-0053](0053-disk-image-copies-take-the-clone-work.md): no vCPU is
   in the guest, and the guest's counter stands still from when the last one left, so the value saved is the one the
   guest reads. Each vCPU has a mailbox. Work posted to it runs on the vCPU's own thread, which Hypervisor.framework
   requires for its registers, while the vCPU waits out the hold at the machine's gate or waits to power on. Whoever
   posts holds the machine first. A vCPU whose thread has ended fails the work. The gate, `MachineGate`, has the
   holds, the count of vCPUs in the guest and the stop; the engine's machine and the state probe both hold their
   vCPUs with it.

3. **vCPUs.** Each vCPU saves, on its own thread:
   - X0 to X30, PC, CPSR, FPCR, FPSR and Q0 to Q31;
   - every EL0 and EL1 register of `hv_sys_reg_t` that it read and took back at its creation. That leaves out the ID
     registers, MPIDR_EL1 and CNTP_TVAL_EL0, which is CNTP_CVAL_EL0 seen from the count;
   - the ICC registers SRE, CTLR, IGRPEN0, IGRPEN1, PMR, BPR0, BPR1, AP0R0 and AP1R0, and the read-only RPR to compare;
   - a pending SError, the vtimer's mask, and whether the engine injected the timer's interrupt;
   - with SME, PSTATE.SM and PSTATE.ZA; the Z and P registers while streaming, and ZA and ZT0 while ZA is on, at the
     largest vector length;
   - whether it is on and since which reset, or the CPU_ON start it has not taken yet.

   vCPU 0 also gives the ID registers its guest reads. With its MIDR_EL1 and the host's CTR_EL0, CLIDR_EL1 and
   DCZID_EL0 they are the processor's identity.

   A restore first writes the ID registers into every vCPU on its thread and reads them back to check them, but
   ID_AA64DFR0_EL1, which stays as at creation like MPIDR_EL1. After the GIC it writes, on each vCPU's thread, in this
   order:
   1. the system registers;
   2. the SME state, which zeroes Z and P and sets FPSR's flags, then Z, P, ZA and ZT0;
   3. Q, unless streaming, where Q is the low bits of Z; then the general registers;
   4. the ICC registers that differ;
   5. the SError, the counter's offset, the vtimer's mask.

   The vCPU then starts where it was, without the warm reset's registers: on, or with the CPU_ON start it had not
   taken, as of the restoring machine's last reset, which stands for the saved machine's. A start of an earlier reset
   is dropped, as the saved machine would have. A running priority that differs after the restore is logged.

4. **GIC.** It is saved both ways:
   - `hv_gic_state`'s data, which leaves out the CPU interfaces;
   - the registers: GICD_CTLR and, for every SPI of the host, IGROUPR, ISENABLER, ISPENDR, ISACTIVER, IPRIORITYR,
     ICFGR and IROUTER; and for each vCPU, on its thread, its redistributor's IGROUPR0, ISENABLER0, ISPENDR0,
     ISACTIVER0, IPRIORITYR0 to 7, ICFGR0 and ICFGR1.

   A restore calls `hv_gic_set_state` after the vCPUs exist and before any runs. When the framework refuses it, or the
   save had no data, the registers go back: GICD_CTLR, then each redistributor on its vCPU's thread, then the
   distributor. Each register's interrupts are disabled first; then come their group, route and configuration, their
   priority, their pending and active state, and their enables last. The ICC registers follow either way. A refusal
   on both paths fails the restore with the framework's result code. The engine has no ITS, so no LPI tables are
   missing from the registers.

   Every machine creates its vCPUs one at a time, in index order. The framework's data keeps the redistributors in the
   order their vCPUs were created, and its restore gives each to the vCPU created in that place. Created on their
   threads all at once, the vCPUs of a restored machine could come in another order than the saved machine's: vCPU 0
   then got vCPU 1's SGIs and PPIs, and took an SGI left pending for vCPU 1.

5. **The guest's counters.** The machine saves one value of the virtual counter. A restore reads `mach_absolute_time`
   once and gives every vCPU the same offset, `now &- saved`. The subtraction wraps: after a host restart `now` is
   usually below the saved counter. The machine's holds keep that offset apart from the time the counter stood still,
   which the guest agent's reply deadlines leave out, and stand the counter still until the restored machine runs, so
   the guest's counter goes on from the saved value then. Each vCPU enters the guest with the two added.

   The guest's physical counter reads as its virtual one, so both timers' compare values are saved and restored as
   they are, and each deadline keeps its distance. The state probe checks that the two counters agree, so a Mac or a
   macOS on which the physical count were the host's fails `restoresEveryRegisterAndTheGIC`.

6. **Memory.** Four threads of `DispatchQueue.concurrentPerform` write `memory.bin` in 64 MiB stripes with `pwrite` to
   a file opened with `F_NOCACHE`. They leave out the 16 KiB pages of zeros. A page that `mincore` finds neither in
   memory nor paged out was never touched, and is left out without being read, as a read would have the host fill
   it. XNU reports a page its compressor holds as paged out, so such a page is read. After `F_FULLFSYNC` they punch the runs between the data they wrote into holes, as APFS fills some of the
   gaps, and `F_FULLFSYNC` again. A failed write removes the file, and a full volume is named as such. Point 21 makes
   the holes whole mebibytes.

   A restore reads the regions that `SEEK_DATA` and `SEEK_HOLE` give, cut at the stripes, with four threads and
   `F_NOCACHE`, into memory nothing has written since it was mapped. Holes stay zero there and are not even touched.

7. **Checks.** A restore refuses a state, naming what differs, when it has:
   - another format;
   - another processor model: MIDR_EL1, CTR_EL0, CLIDR_EL1 or DCZID_EL0;
   - an ID register field above this host's, at the field widths of Arm's ID scheme: a bit for most of SME's features,
     8 bits for the debug counts, 4 bits elsewhere, the fields Arm makes signed compared as signed;
   - an ID register the framework does not take back;
   - another number of vCPUs, registers missing or of another size, a system register the vCPUs here do not take, or
     SME on a host without it or at another vector length;
   - a vCPU on from an earlier reset than the machine's last, or no vCPU on or about to start, as in a save during a
     reset;
   - a GIC of other interrupts;
   - a GIC redistributor region at another base or of another size ([ADR-0018](0018-hypervisor-engine.md) decision 2);
   - a file that does not decode.

   Nothing is written into the machine before these pass, but the ID registers, which only their writes check. Every
   vCPU's are written and read back before the GIC or any other register. A restore that fails after them leaves a new
   machine, which is discarded.

8. **The state probe.** `OSMatesStateProbe` is an executable of the package. It imports the engine for testing, so it
   builds in Debug only, and `make integration` signs it ad hoc with the hypervisor entitlement.
   - `save` runs a small guest on two vCPUs of a machine that counts two resets. It gives every register it can a value
     of its own, the GIC SPIs and SGIs enabled, pending, active and routed to either vCPU, SME's registers, and both
     timers. Then it holds the machine and saves it with the engine's code, its gate included, and lists what the
     framework accepts.
   - `restore` restores into a new VM in another process, of a machine that never reset, preferring the GIC's data or
     with its registers alone. It reads everything back and compares it, the GIC's data included, then lets the guest
     run: the guest takes the pending interrupts and both timers, on counters that went on from the save.

   `IntegrationTests.HypervisorEngine.restoresEveryRegisterAndTheGIC` runs both ways on every `make integration`. A
   macOS update that takes away a register the engine saves, SME or the GIC's data shows up there.

9. **Devices (part 2).** Every device saves and restores its own state: the memory bus's devices, the PCI functions
   and the USB devices conform to `StatefulDevice`, which has no default, so a device a later change adds does not
   build without its state. `DeviceState` has one case for each kind of device, each with its own fields, and
   `MachineState` holds the bus's devices in order, the PCI host its functions by device number and the USB
   controller each port's device. A restore checks every value as if the guest had written it, and refuses a state of
   another kind:
   - PCI functions: the configuration space, of which only what the guest can write may differ from the function's
     own, the MSI-X table and its pending bits, and the legacy line's level, which the restore drives again after the
     GIC.
   - The virtio transport: features, status, selectors, the configuration vector and generation, each queue's size,
     vector, rings and positions with the event index, and the notifications that wait (point 10). Rings outside
     memory, a vector past the table and more chains outstanding than a ring holds are refused.
   - virtio-net: the guest's offloads and the receive buffers it holds, by their heads, which the restore walks again
     in the restored memory. Frames read from the link and not yet delivered are not kept. A restored device is on
     this run's link, and takes it down and up after 2 seconds once it runs, as at a move to another network
     ([ADR-0042](0042-virtio-net.md) point 7), so the guest takes an address. Another MAC address is refused.
   - The virtio GPU: its resources with their pixels and backing, the scanout, the cursor's shape and place, the
     preferred size and its event, up to the 256 MiB the commands allow and with backing in memory. A size the host
     asked for and waited on does not outlive the run.
   - virtio-fs: the transport and the FUSE session of [ADR-0043](0043-shared-folders.md), its nodes by share name,
     parent, name and identity and its open files, which a restore opens again. The shares are found again by name and
     folder; a node of a share gone since, or whose file another took the place of, answers ENOENT as an evicted node
     does, and so does a file that cannot be opened again.
   - NVMe: the registers, the features of the queue set, the queues with their heads, tails, phase and vectors, the
     completions that wait for room and the outstanding Asynchronous Event Requests, each checked as queue creation
     checks it, and whether Identify offers Dataset Management, which a restore keeps
     ([ADR-0075](0075-disks-give-freed-blocks-back.md)). A disk of another size is refused. Commands the driver rang
     during the save wait for the machine to run.
   - xHCI: the registers, the command ring, the slots and endpoints with their progress, the interrupter with the
     events that wait for room, the time the microframe index had counted, which goes on from there, and each port's
     device. A restored controller serves every port once the machine runs, as a device's wake does, and logs each
     port the guest had in U3 with its device's remote wakeup, beside the link lines of
     [ADR-0059](0059-usb-remote-wakeup.md).
   - The keyboard and the tablet keep the reports that wait for the guest ([ADR-0066](0066-keys-at-a-measured-pace.md)),
     so a guest restored from a save takes what was typed before it. The restoring host holds no key: after the
     queue, one report lets go of what the last report had down.
   - The serial port keeps its line coding and DTR, and has no connection: a program the saved port served is told
     that DCD and DSR dropped, and lowers DTR and raises it again for the next one
     ([ADR-0028](0028-windows-guest-agent.md)).
   - The DVD drive and its transport keep the drive's sense, attentions, power state, mode pages and a data phase
     part way through; its timers go on from the time they had run. A disc of another size is refused.
   - The TPM: its interface's state, the FIFO's or the CRB's
     ([ADR-0105](0105-the-engines-tpm-is-a-crb-except-for-windows.md)), and libtpms' volatile state, which the
     restored TPM starts with through `TPMLIB_SetState` before `TPMLIB_MainInit`, beside the permanent state its folder
     holds. libtpms hands it to that one `_TPM_Init`, so a reset starts from the NV state.
   - fw_cfg: the selector, the offset and the files the guest wrote, given back without their callbacks. The flash
     banks: their command state. The PL011: its registers and input. The PL031: its offset from the Mac's clock. The
     generic event device: the events the guest has not read. The battery and the AC adapter: what the guest saw,
     which the update after the restore changes to the Mac's. The display: which framebuffer it shows, the ramfb's
     mode and the scale.

   What a device keeps while it runs stays within what its restore takes, so that a save never holds a state its own
   restore refuses: the xHCI keeps 4096 events that wait for room and loses the next; the serial port keeps its last 64
   notifications, each of which says the whole state; the keyboard's SET_REPORT takes its 1-byte output report and
   no more, and the tablet, which has none, stalls it; the ramfb takes no stride over 64 KiB or height over 16384.

10. **Quiescing and the save (part 2).** A snapshot with memory takes the hold once no reset is under way, as a save
    during one would have no vCPU to start again, and every disk finishes its commands, its reads too. The other
    devices that work off the vCPU threads quiesce: the generic event device's edges, the USB controller's wakes and
    the checks that come due, and every virtio transport's notifications wait; virtio-net takes no buffers or frames
    and its passes end; the GPU's and the file system's queues finish what they began. A host request meanwhile, a
    press of the power button or a new display size, changes the device and notifies once it resumes. Then the GIC,
    each vCPU and each device are saved, then the memory (point 6), the files get `F_FULLFSYNC`, the variable store's
    mapping is written back with `msync`, and the disks, the variables, the TPM's folder and the clock are cloned as
    before. The devices then resume and send what waited.

11. **Restore (part 2).** Into a new worker's machine, as [ADR-0013](0013-live-snapshots.md) point 4 has it:
    1. the saved shape is checked against the machine's (point 12) before anything is made;
    2. a hold keeps every vCPU out of the guest;
    3. the machine is built without writing its memory: the device tree goes in only when vCPU 0 starts the firmware,
       which a restore never does. The TPM starts with the saved volatile state;
    4. the memory is read;
    5. the processors come back (points 3 to 5);
    6. every device, the display and the VM generation come back, after the GIC;
    7. the devices resume, then the hold ends, the display tells the size it shows, and a new generation is notified.

    A restore that fails leaves the machine failed with the reason, on the disks the revert put back, which
    `vm start` boots. The worker's log names when the state was saved, on which macOS build, and whether the GIC came
    back through its data or its registers; the machine's events do not yet. Part 3, whose resume from a suspend takes
    the same restore, adds the event that the machine resumed from memory saved at that time, with the GIC's way back.

12. **The machine's shape (part 2).** A restore refuses a state saved for another machine, naming what differs: the
    number of vCPUs, the memory's size, the disks and discs with their media and read-only flag, whether it has a
    display, a TPM and a VM generation counter, its MAC address, and the SHA-256 of its firmware, whose code the guest's
    memory holds parts of. The display's size is not part of it: a restored display keeps the size and scale it had.
    The worker takes the first size the restored machine shows, with the saved scale, as the machine's display,
    before the agent answers, where a size the guest shows later waits for it
    ([ADR-0044](0044-display-follows-the-window.md)); the configuration and the window follow it as they follow any
    change of the display.

13. **VM Generation ID (part 2).** As Microsoft's paper asks, in QEMU's layout:
    - **Where it lives.** A machine's configuration holds its generation: a random UUID and the persistent UUID of the
      volume it was given on. A Windows machine gets one at its first start, and a new one at every revert, with
      memory or without, at a clone, and at a start that finds its bundle on another volume: a copy, a move or a
      backup restored elsewhere. Restarting it and moving it within its volume keep it. A backup restored in place
      cannot be told apart, and the next revert or clone gives it a new one. The spec carries it; a spec without one
      has no generation device.
    - **How the guest finds it.** fw_cfg has `etc/vmgenid_guid`, 4096 bytes of zeros that are the same for every
      generation, so the firmware's measurement into PCR 1 does not change with it, and `etc/vmgenid_addr`, 8 bytes the
      guest writes. The table loader allocates the first below 4 GiB, patches its address into `VGIA`, a DWord first
      in the DSDT's body, before the DSDT's checksum, and writes the value's address, the blob's plus 40, into the
      second. When the guest writes it, the engine writes the value there in Microsoft's GUID order, checked to be in
      memory. A reset forgets the address until the firmware writes it again, and so does a write of 0, with which
      EDK2 revokes it when it rolls its tables back, before it frees the blob.
    - **The device.** `\_SB.VGEN` has `_HID` `OSMT0001`, a vendor prefix unregistered as the rest of the table of
      [ADR-0057](0057-device-ids.md), `_CID` and `_DDN` `VM_Gen_Counter`, a `_STA` that is 0 until the loader patched
      `VGIA`, and `ADDR`, a package of the value's address filled in place, as Windows mishandles one a method builds.
      Bit 11 of the event selector of [ADR-0050](0050-hypervisor-battery.md) notifies it with 0x80: the generic event
      device keeps its one interrupt.
    - **At a restore.** A machine whose generation is not the one the saved guest holds writes it at the saved
      address before any vCPU runs, and raises the event once they run.

14. **Snapshots with memory (part 2).** `snapshot create --memory` and `vm_snapshot` with `include_memory` work on the
    engine: point 10 into the snapshot's staged folder, then ADR-0013's commit. The worker first checks that the
    volume's space for important use holds the machine's memory and 1 GiB more, as Apple asks for data a person asks
    to store, and refuses the snapshot otherwise; this holds for Virtualization machines too. It reads the volume of
    the snapshot folder's nearest existing parent; a volume whose space cannot be read is logged, and the save goes
    ahead. The guest agent does not
    flush first; the worker sets the guest's clock after the hold. A revert turns the machine off (point 20), puts the
    files back, gives the machine a new generation and resumes it in a new worker from the snapshot's folder, which
    stays.

15. **Suspending (part 3).** `osmates vm suspend` and `vm_suspend`, jobs, Machine > Suspend and Suspend in the Dock
    menu, and a worker asked to quit (the Dock's Quit, a logout, a restart, a shutdown) save a running machine and turn
    it off, on either engine. A person's quit asks first or follows the setting
    ([ADR-0091](0091-quitting-a-machine-asks-first.md)); macOS's quit suspends.
    1. Point 14's room for memory is checked, in osmatesd for `vm suspend` and in the worker for every suspend.
    2. The guest agent writes the guest's cached data to its disks, for at most 5 seconds, when it is connected.
    3. The worker saves into `.suspended.saving/` in the bundle: on the engine as point 10 saves, without copying the
       disks, the variable store written back before the commit; on Virtualization.framework the machine pauses as for a
       snapshot and `saveMachineStateTo` writes `state.vzvmsave`, which then goes to permanent storage with the disks.
    4. `suspension.json` records when, the host's build, the bytes saved, whether the disks were flushed and whether
       the run had no network; it is written with `F_FULLFSYNC` and the folder is renamed to `suspended/`.
    5. The machine then turns off without its guest running again: the engine keeps its hold, and its disks and other
       devices take no request rung meanwhile, which the saved queues hold. Its events end with `suspended`, never
       `stopped`.

    A save or a commit that fails lets the guest run on, and a quit then shuts down. So does a quit of a machine that
    cannot suspend: a throwaway clone or an installation, which has no place for it; a machine whose configuration
    `validateSaveRestoreSupport` refuses, read once when the machine is made; one that waits for host space; one still
    starting. A machine the person paused suspends. A forced stop during the save ends the machine stopped, and the
    staged folder goes.

16. **Resuming (part 3).** A start of a suspended machine resumes it: osmatesd finds `suspended/suspension.json`, gives
    the spec `savedState` `.suspension`, an explicit source that never stands for a snapshot's folder, does not
    rewrite a Linux machine's seed, and leaves the network out when the save had none. The worker reads the state
    with point 11's restore and takes the folder away once the whole state loaded, on the engine after the processors
    and devices took it, and before any vCPU runs, so that a crash after it is a power cut and never a second resume.
    The folder's rename into the library's trash is on permanent storage before the guest runs, and the trash removes
    its files at throttled I/O ([ADR-0053](0053-disk-image-copies-take-the-clone-work.md)); what a worker that ended
    first left there, osmatesd removes when it starts. A state that does not load, this host's processors or devices
    refusing it included, leaves the machine suspended with the reason, where a snapshot's lets osmatesd boot the
    reverted disk. A worker refuses to boot a machine whose place holds a suspension, on either engine, also one whose
    record it cannot read, and leaves the machine suspended with why. Every resume from saved memory, a revert's too,
    is the event `resumedFromMemory`: when the memory was saved and, on the engine, whether the GIC came back through
    `hv_gic_set_state` or its registers, which point 11 left to the worker's log.

17. **Stopping is not quitting (part 3).** osmatesd stops a machine through the worker's session: `vm stop`, an owner's
    exit and an ephemeral machine's end ask the guest to shut down as before, a revert turns the machine off (point 20),
    and the worker ends with the machine. A worker that has not checked in is asked to quit, and an ephemeral machine
    whose worker does not take the stop is forced past [ADR-0060](0060-stops-wait-for-windows-servicing.md)'s bound, as
    one whose guest does not stop. A stop that arrives during a suspend waits for it, and the machine ends suspended;
    when the save fails, the stop goes on and the worker still ends with the machine.

18. **A suspended machine (part 3).** Its state is `suspended`, a final state that osmatesd reads from the bundle, so
    it outlives a restart of osmatesd and of the Mac; workers call `disableRelaunchOnLogin`, and the machine stays
    suspended until someone starts it. `vm list` and `vm info` show when it was saved, what it takes and whether its
    disks were flushed; the library shows when and what it takes.
    - `vm stop` and `vm_stop` refuse it unless asked to discard its memory (`--discard`, `discard_memory`); the
      refusal names both ways. The discard takes the machine's turn, as a start does, so that a start finds the
      suspension before the discard or none after it.
    - A record that cannot be read, as after a change of its format, still keeps the machine suspended: it is listed
      with the read error, a start is refused, and `vm stop --discard` discards it.
    - Guest requests, input, screenshots, the clipboard, elements, `vm pause` and `vm resume` are refused, by
      osmatesd and by the CLI's and MCP's lookup of a running machine alike, naming `vm start` (`vm_start`) and
      `vm stop --discard` (`discard_memory`), or the record's read error. So are changes of its processors, memory,
      network and display, which its memory was saved with, the growth of its disk
      ([ADR-0088](0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md)), whose Storage pane says to
      resume it and shut it down, and a workspace's diff, whose stop would shut it down.
    - Its agent's lease stays as it was, but nothing runs to take from the agent or give back until it resumes
      ([ADR-0085](0085-the-agents-pointer-and-taking-control.md)): Take Control and Resume Agent are refused with the
      same words, and are off in the library and the window; End Agent Session ends the lease. An agent's input,
      programs and file requests are refused so before its session takes the lease or a snapshot. A quit while the
      person holds an agent's machine suspends it as any other; a run's clone kept for the person is temporary, so a
      quit shuts it down, and it goes as a kept clone that stops does.
    - A revert discards its suspension before it puts the files back. A delete deletes it. A clone takes its disks.
    - A snapshot with memory clones its saved state with `clonefile`; one without has its disks as the suspend left
      them, crash-consistent unless the agent flushed them. A revert whose policy saves memory first takes it so.
    - A machine from a spec file suspends where its spec names a place, whose discard goes through a trash beside
      it; it is listed while osmatesd has its record. Its worker refuses to boot over the suspension and leaves it
      suspended, a spec with `savedState` `suspension` resumes it, and `vm stop --discard` discards it through the
      place its record names.

19. **Surfaces (part 3).** CLI: `vm suspend` follows its job and prints the bytes saved; `vm stop --discard`; `vm start`
    says it resumes; `vm list` and `vm info` show the suspension. MCP: `vm_suspend`, a job of the operator profile as
    the stop it is; `vm_stop`'s `discard_memory`; `vm_start`, `vm_info` and `vm_snapshot` describe suspended machines.
    The library's Start reads Resume for a suspended machine. The worker's Machine menu and Dock menu have Suspend,
    enabled while the machine runs or the person paused it, has a place and an engine that saves it, and takes no
    snapshot.

20. **A revert turns the machine off (part 4).** A revert of a running, paused or starting machine takes the snapshot
    its policy asks for, as before, then turns the machine off as a forced stop does, without the screen's last
    thumbnail, and after the forced stop waits up to 10 seconds more for it to stop; a machine that does not stop
    leaves the revert not made.
    The guest is not asked to shut down: its state is being thrown away, and the snapshot before the revert keeps its
    disks, with its memory when the policy says so. Its events show the forced stop. A worker that has not checked in,
    as one whose start outlasted the revert's wait, has no session to power the machine off: osmatesd force-quits it as
    it does a creation's, SIGTERM, which the worker answers as a forced stop
    ([ADR-0060](0060-stops-wait-for-windows-servicing.md)), and SIGKILL past its bound, and the machine's state says
    "osmatesd force-quit the worker, which had not checked in." It is never quit as the Dock does, which asks or
    suspends ([ADR-0091](0091-quitting-a-machine-asks-first.md)). An ephemeral machine that stops during a revert is
    not deleted while the revert runs, which starts it again; one the revert leaves stopped, because the revert failed
    or the machine was shutting down, is deleted at the revert's end, as at any stop
    ([ADR-0033](0033-clones-and-runs.md)); one that was stopped before the revert stays. A machine that was already shutting down is waited for as
    [ADR-0060](0060-stops-wait-for-windows-servicing.md) has it, then saved, so a revert never cuts servicing that had
    begun. A snapshot that fails leaves the machine running and the revert not made.
    Undo Agent Session reverts the same way, and so do both engines, as osmatesd does it. The other stops of ADR-0060
    point 4, an ephemeral machine's end and an installing creation's delete, keep the guest's shutdown.

21. **Holes are whole mebibytes (part 4).** `memory.bin` keeps the guest's memory at its offsets in blocks of 1 MiB. A
    block that holds a page of data is written whole: its pages of data from the memory, and its pages of zeros and
    those the guest never touched from a buffer of zeros, so that the untouched ones are never read. A block without a
    page of data is a hole, punched after the first `F_FULLFSYNC` as point 6 has it. Each run of blocks is written with
    `pwritev`, as few calls as `IOV_MAX` allows. A restore reads the file's data as point 6 has it. The format stays 1.

    `MINCORE_PAGED_OUT`, which point 6 reads to find the pages the Mac compressed or swapped, is in the SDK's header and
    not in `mincore(2)`: a grey area under [ADR-0002](0002-public-apis-only.md). Its canary is
    `IntegrationTests.HypervisorEngine.suspendsLinuxOnTheEngineInARow`: before the first suspend it pauses the guest and
    has the Mac push the worker's memory out, as [ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md)'s
    probe does and only on a Mac nobody uses, requires some of it compressed or swapped, and the guest then checks all
    of the 1 GiB it keeps; a page saved as zeros for want of the bit is a `BAD` round. On a Mac in use it squeezes
    nothing, a known issue, and leaves the bit unchecked.
    `MemoryImageTests.writesUntouchedPagesAsZerosWithoutTouchingThem` tests the zero buffer, not the bit. The fallback
    is a save that reads every page, as when `mincore` fails.

22. **The flush's bound (part 4).** The guest agent's flush before a snapshot of a running machine waits 2 seconds at
    most, the longest flush of a calm host in the probes rounded up; past it the snapshot goes on, and its disks count
    as not flushed. One bound serves every snapshot, as the worker is not told why a snapshot is taken.

23. **Measuring (part 4).** The Windows suite's `memory-snapshot-loop`, after `memory-snapshot`, runs only when
    `OSMATES_WINDOWS_STEPS` names it: 50 cycles, `OSMATES_MEMORY_SNAPSHOT_CYCLES` for another number, on the run's
    machine with 8 GiB, set while it is stopped and set back after, and the standard snapshot policy. Each cycle types
    into Notepad, takes `snapshot create --memory`, writes a marker, takes `snapshot revert` and waits for the agent's
    answer; then the marker is gone, the uptime went on from the saved one, the VM generation is new, Notepad holds its
    text and takes new keys, the clock is within 2 seconds, the network has an address, the display kept its size, and
    the snapshot is deleted. The revert is timed until the machine runs again, the new worker's split of the disk and
    read of the memory included, and `snapshot revert`'s return, once that worker is launched, is kept beside it. It
    reports the snapshot, the revert and the agent's answer apart, with their median, p95 and maximum, and for each
    cycle the Mac's load, its free, inactive, speculative and purgeable memory, its swap and the swap-ins of each
    operation, in `memory-snapshot-loop.json`. Any error fails it. A cycle counts toward the 10 seconds when, at its
    start, the Mac's load is 8 or less and that memory makes 8 GiB; a counted snapshot or revert of 10 seconds or more
    fails the step, and with fewer than 9 in 10 cycles counted the gate is not judged, a known issue that lists the
    cycles left out with their numbers and swap-ins. Virtualization.framework's save and restore are Apple's: the
    worker logs how long each took, and `IntegrationTests.Snapshots.timesMemorySnapshotsInARow` and
    `IntegrationTests.MacOS` report them, not gated.

## Consequences

- Saving and restoring the processors and memory works across processes on this Mac, through either way of restoring
  the GIC. Part 2 has the product call it for snapshots with memory and their revert; parts 3 and 4 add suspend.
- Writing 8 GiB of memory takes about 4 s and reading it about 2 s on the development Mac, inside WE-03's 10 seconds
  with the devices and a worker's start still to come. A guest whose memory has many scattered pages of zeros writes
  a smaller file and reads its data back at about a third of the dense rate, so reading it takes about as long as a
  dense guest's memory.
- Saved memory takes the room of the guest's pages that hold data. Pages the guest never touched stay out of the
  host's memory through a save, and pages a restore leaves as holes until the guest touches them.
- The PMU is not saved: a guest that counted with it finds its counters started over.
- A state saved while the guest reset is refused at its restore. Part 2, which saves running machines, keeps a save
  from overlapping a reset.
- A state saved on one Mac model is refused on another. After a macOS update that changes the GIC's data, the
  registers restore it; an update that takes away a feature the guest saw, or no longer takes an ID register back,
  makes the state unusable.
- The guest's physical counter follows its virtual one, and Windows does not set its physical timer, so nothing of
  the physical timer needs rebasing on this Mac. If another Mac's physical count were the host's, the probe's
  integration test shows it, and its deadline would then need rebasing.
- Windows 11 has the driver for the VM Generation ID's device that part 2 adds.
- Whether the guest's counters behave across a sleep of the host is still to check, with WE-08.
- The state probe needs ad hoc signing with the hypervisor entitlement on the Mac that runs the integration tests.
- Part 2: a Windows machine on the engine takes snapshots with memory and resumes from them; its restore takes 2 to 3
  seconds in the new worker.
- A save reads every page of data the guest has, at the speed the host gives the pages back: with the Mac's memory
  compressor holding up to 18 GB, 4.7 GiB of Windows' memory took 61.5 s, where the day-0 probe wrote 8 GiB of
  resident memory in 3.9 s. The 10 seconds of the roadmap need a host with memory to spare.
- A snapshot with memory holds the guest while its memory is written, and needs the machine's memory and 1 GiB more
  of the volume first.
- The roadmap's 10 seconds are measured per operation, the snapshot and the revert each, on an 8 GiB Windows guest,
  as the owner decided. That measure is part 4's gate; part 2 does not claim it.
- Frames the network device read from the link and had not delivered are lost with a save, as on a network that
  drops them, and a restored guest renews its address after the link's bounce.
- A restored machine's agent connects again after DCD drops, so the jobs and process ids of before are gone; the
  guest's processes run on.
- A state saved for one machine is refused by any other shape of it, and by other firmware: a firmware update makes
  the memory snapshots taken before it unusable, and their disks remain.
- Every Windows machine finds the VM generation counter at its first start in this build, a new device, and PCR 1
  changes once with the DSDT; a new generation does not change it. Windows sees a new VM Generation ID after every
  revert and in every clone or copy to another volume, which its cryptography and Active Directory use. Linux binds
  `VM_Gen_Counter` too, but no Linux machine has a generation in this build: only a Windows machine gets one, and
  library Linux machines run on Virtualization.framework.
- `OSMT0001` is not a registered ACPI ID, as the table of [ADR-0057](0057-device-ids.md) records.
- A device a later change adds does not build without its saved state, and every change of a device's saved shape is
  a change of the format, which before 1.0 makes older saved states unusable.
- Part 3: quitting a machine's window from the Dock, or logging out of the Mac, keeps the machine as it was instead of
  shutting it down, and the machine waits, suspended, until someone starts it. A logout waits for the save, which can
  take minutes when the Mac's memory is short (part 2's measures).
- A suspended machine takes the room of its guest's memory on the library's volume until it resumes or is discarded.
- A suspension that no longer loads, after a macOS update or on another Mac, keeps the machine suspended; `vm stop
  --discard` turns it into a machine stopped on its disks, as after a power cut unless they were flushed.
- A suspended machine's disk does not grow until it is resumed and shut down, or its memory is discarded.
- Part 4: a revert no longer waits for the guest to shut down. Writes to the Mac's shares that the guest still held in
  its cache are lost, as at a power cut, on every guest; the snapshot before the revert keeps the guest's disks.
  Servicing that waits for a shutdown does not run in the state the revert discards. A revert asked while the machine
  shuts down still waits for it.
- The 10 seconds hold on a calm host and depend on the host otherwise: in the probes `snapshot revert` returned in 1.3
  to 2.5 s and the new worker then split the disk and read the memory in 2.2 to 3.7 s, and a snapshot with 8 GiB of
  Windows' memory took 2.3 to 2.8 s, while a busy Mac saved it in 5 to 30 s and splitting the disk's copies took up to
  13.2 s. The loop's 9 counted cycles in 10 need a Mac with more memory to spare than the development Mac had while it
  was in use.
- Until [ADR-0097](0097-the-engines-guest-memory-counts-once.md), a restored worker counted each restored page twice,
  the host's read and the guest's own, 10.3 to 13.5 GiB for an 8 GiB Windows; memory from `hv_vm_allocate` counts it
  once.
- `memory.bin` takes more room for data in scattered pages and holds fewer pieces, which keeps a clone's first write
  and a delete's free short; a restore reads whole mebibytes, their pages of zeros too, into memory.
- A snapshot whose guest agent does not flush within 2 seconds takes crash-consistent disks.
- A later macOS whose `mincore` stops reporting compressed pages fails the canary on a Mac nobody uses; saves then read
  every page until that is fixed. A run on a Mac in use does not check the bit.
