# ADR-0109: A machine pauses while the Mac sleeps, sets its guest's clock when the Mac wakes, and may keep the Mac awake while it runs

- Status: proposed. Roadmap WE-08.
  - Amends points 13 and 15 of [ADR-0048](0048-the-machine-window.md): the Mac's sleep is one more reason of the paused
    state, after the host's volume and TPM and the person's pause, and Resume, the window's Shut Down and Quit end it.
  - Amends point 5 of [ADR-0049](0049-shut-down-through-the-guest-agent.md): a stop waits through the Mac's sleep.
  - Amends point 3 of [ADR-0010](0010-workers-rejoin-a-restarted-daemon.md): its network move and a join after a wake
    share one task.
  - Amends point 2 of [ADR-0060](0060-stops-wait-for-windows-servicing.md): a hold for the Mac's sleep reads no
    screen and does not turn Windows off, the guest is asked once the Mac is awake, and the grace's end moves out by the
    hold.
  - Amends points 8 and 9 of [ADR-0078](0078-network-start-and-readiness.md): a guest that was connected before the Mac
    slept and is not after it joins its network again; an attachment dropped after the start window joins again, at
    most once a minute, once the guest runs; the clock is also set after every full wake.
  - Amends points 6, 8 and 9 of [ADR-0079](0079-snapshots-and-machine-settings.md): `keepsMacAwake`, the Power pane and
    `vm set --keep-awake`.
  - Adds the step `host-sleep` after `activity` to point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md), 67
    steps.
  - Answers the question [ADR-0064](0064-hypervisor-memory-and-suspend.md) left about the guest's counters over a sleep
    of the host, under Measurements, once the night run is in.
  - Guest sleep, which point 10 of [ADR-0059](0059-usb-remote-wakeup.md) handed to this item, is not part of it:
    roadmap FX-44.
  Point 8 is amended by
  [ADR-0086](0086-egress-is-filtered-in-the-worker-and-on-virtualization-only-while-a-policy-limits-it.md)
  on 2026-11-03: a run whose network is detached on purpose is not joined again, and its attachment's loss is not a
  lost network.
- Date: 2026-10-29
- Evidence: `MachineHoldsTests`, `FrameworkHoldsTests`, `PausedTimeTests`,
  `GuestAgentClientTests.theDeadlineCountsTheClockItIsGiven`, `HostSleepFollowerTests`,
  `VirtualMachineRunnerHostSleepTests`, `VirtualMachineRunnerKeepAwakeTests`,
  `MachineSettingChangeTests.keepsMacAwakeIsLiveOnBothEngines`, `MachineConfigurationTests.anAbsentKeepsMacAwakeIsOff`,
  `MachineLibraryTests.clonesAndRunsKeepKeepsMacAwakeButNotAgents`, `AuditDetailTests.recordsKeepsMacAwake`,
  `VirtualMachineStateTests`, `CommandLineRecoveryTests.aPauseForTheMacsSleepIsTemporaryWithNoAction`,
  `MachineCommandsTests.resumesAndShutsDownAMachineHeldWhileTheMacSleeps`,
  `MachineSettingsModelTests.setsKeepsMacAwakeAndSaysWhenItHolds`, `VirtualMachineToolboxPowerTests`,
  `AgentGateTests.specFilesPasswordsSettingsAndSharesAreRefused`, `ActivityIdleSleepPreventionTests`,
  `SystemSleepNoticesTests`, `PathMonitorInternetPathTests`, `PowerAssertionsTests.findsTheWorkersKeepAwakeByName`,
  `WindowsSuitePlanTests`; a probe of 2026-10-29 that read `pmset -g assertions` for a process's activities. To come,
  in a group run: `IntegrationTests.HostSleep` on a Debian 13 machine and the Windows suite's `host-sleep` step on a
  clone of its base, both through the Debug worker's `TestHostSleep` default. The owner's `make uitest`:
  `MachineSettingsUITests.testPowerPaneSaysTheLidStillSleepsTheMac` and
  `VirtualizationHostSleepWindowUITests.testResumesAPauseForTheMacsSleepFromTheWindow`. Then 50 real sleeps of the
  development Mac and one of 70 minutes with a clone of the Windows suite's base, the same with a Debian 13 machine,
  `scripts/sleep-cycles.swift`, recorded under Measurements.

## Context

A guest's time over a sleep of the Mac:

- An engine guest reads its counter as `mach_absolute_time()` less its vCPU's offset (`hv_vcpu.h`), and
  `mach_absolute_time` does not advance while the Mac sleeps. The counter stands still over a sleep, and the guest's
  wall clock falls behind by it. A guest reads its real-time clock only when it boots.
- Apple documents nothing about what a Virtualization.framework machine does while the Mac sleeps, nor whether
  `VZVirtualMachine.pause()` stands the guest's counter still.

What macOS tells a process:

- `IORegisterForSystemPower` sends `kIOMessageSystemWillSleep` before a sleep that cannot be cancelled. The process
  answers with `IOAllowPowerChange` and the message's ID; without an answer the Mac sleeps 30 seconds later.
  `kIOMessageCanSystemSleep` asks before an idle sleep. `kIOMessageSystemHasPoweredOn` comes when a wake completes.
  Swift does not import `iokit_common_msg`, so the values are spelled as `IOMessage.h` gives them.
- In xnu, apps get `kIOMessageSystemWillSleep` when the Mac goes from full wake to dark wake, nothing when a dark wake
  sleeps again or when the Mac wakes straight into one, and `kIOMessageSystemHasPoweredOn` when a dark wake becomes a
  full wake. Apple's engineers say there is no API for a dark wake. Processes run in a dark wake, for Power Nap or
  maintenance.
- An observer of `NSWorkspace.willSleepNotification` delays the sleep only while its handler runs. A
  Virtualization.framework machine pauses on the main queue, where that handler runs.

What OSMates did over a sleep:

- Nothing held a machine, so a guest also ran in every dark wake, and its clock stayed behind until something else set
  it.
- The agent channel's reply deadline counted `ContinuousClock`, which runs while the Mac sleeps, less an engine guest's
  frozen time in `mach_absolute_time` ticks, which do not. A request in flight could run out at the wake, and so could
  the runner's waits for the agent and its update.
- `withDeadline` counted `ContinuousClock` too. The macOS set-up stood its bounds still for time held on
  `SuspendingClock`, so a held set-up ran out at the wake. osmatesd's waits for a start, a sign-in, Windows Setup, an
  ssh address, a revert's stop and a throwaway run's settle counted the sleep as well, and a finished job's hour ran
  through it.
- A stop under way turned a machine paused by anything but the person off as by a power cut.
- A Virtualization.framework attachment the framework dropped stayed dropped.

Sleep and assertions:

- `kIOPMAssertPreventUserIdleSystemSleep` keeps the Mac from sleeping for lack of the person's input. The display still
  sleeps; a lid, the Apple menu and a low battery still sleep the Mac; it does nothing in a dark wake. A `ProcessInfo`
  activity with `idleSystemSleepDisabled` takes it in the process's name. Apple says most apps should not prevent idle
  sleep.
- Scheduling a wake needs root. Putting the Mac to sleep needs the console user.

## Decision

1. **Sleep notice.** Each worker registers with `IORegisterForSystemPower` on a queue of its own (`SystemSleepNotices`,
   behind the `HostSleep` port), and `HostSleepFollower` answers. It answers `kIOMessageCanSystemSleep` at once and
   never vetoes. On `kIOMessageSystemWillSleep` it holds its machine and waits until osmatesd has the machine's paused
   report, then answers; after 5 seconds it answers whatever is still under way, which goes on in a task of its own. On
   `kIOMessageSystemHasPoweredOn` it lets the hold go once the hold itself was taken, never waiting for the report. The
   machine stays held through every dark wake until the Mac is fully awake. The worker logs each answer's time and
   outcome ("held", "held, osmatesd has not taken the report", "not held: why") and each wake with how long the Mac
   slept.
2. **The hold.** On the engine the Mac's sleep is a hold of `MachineHolds`, which stands the guest's counter still as
   every hold does; the disks are not synced, since a guest's Flush already reaches permanent storage
   ([ADR-0046](0046-hypervisor-disk-io.md) point 7). On Virtualization.framework it is `VZVirtualMachine.pause()`, taken
   while the framework can pause the machine or has it paused, pausing, resuming or saving; a machine still starting or
   restoring is not held and runs into the sleep. A shutdown's lift of a hold for room
   ([ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md)) does not run down while the Mac sleeps: its end
   moves out by the time held. The runner reports the pause itself when the machine's event has not reached it yet, and
   each change of the pause is numbered, so that the answer waits for the report of the pause under way, whoever sent
   it.
3. **Reason and requests.** The reason is "the Mac is asleep; the machine continues once the Mac is awake", after the
   host's volume and TPM and the person's pause, so a person's pause outlasts a sleep. The window says "Paused: the Mac
   is asleep" and "It continues by itself once the Mac is awake." osmatesd refuses new requests as for any pause, with
   "It continues by itself once the Mac is awake; try again then.", a temporary failure with no action, which the
   command line ends with 75; requests in flight and followed programs wait. Snapshots and suspends are refused, as for
   every hold but the person's.
4. **Resume, Shut Down and Quit.** Resume, from the window, the Dock menu or `vm resume`, ends the hold with the
   person's pause. The window's Shut Down and the person's Quit end it first. Only a full wake shows them, so the Mac is
   awake. A script's `vm resume` in a dark wake runs the guest until the next full wake; agents have no resume tool.
5. **Stops.** A stop through osmatesd (`vm stop`, `vm_stop`, the library's Shut Down) waits while the Mac sleeps,
   without "Turning the paused machine off.", and counts its grace without that time; one asked while the hold stands
   asks the guest after the wake, on both stop paths. A hold that starts during a stop is not reported: the machine
   shows stopping through it.
6. **Clock.** After every full wake, held or not, the worker sets the guest's clock through `clock/set` and reads it
   back ([ADR-0078](0078-network-start-and-readiness.md) point 9): a held machine's resume does, as after any pause, and
   a machine that was not held gets the same step at the wake. A person's pause that outlasts the sleep sets it at its
   resume. The agent does not change.
7. **Time that counts.** The agent channel's deadline counts `SuspendingClock` less the time the guest was held, on both
   engines, through a clock it is given; Virtualization.framework's paused time counts `SuspendingClock` too. The
   runner's waits for the agent, for its update and for its tunnels count `SuspendingClock` less the host's holds, as
   its other waits on a guest do ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md)): the person's pause, the
   Mac's sleep and a snapshot stand them still, and a hold for the volume's room or the TPM's state ends a wait for the
   agent with its reason ([ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md) point 2). A wait for an
   agent that answers, whose end tells a follower the guest is held, counts `SuspendingClock` alone. `withDeadline`,
   osmatesd's held time and osmatesd's waits on work of the Mac or a guest count `SuspendingClock`, and so does a
   finished job's retention. A client's own wait for news, which ends empty and is asked again, and leases stay on the
   Mac's time.
8. **Network.** A wake leaves the link as it is: the guest's network is its own NAT behind the Mac, and a drop would
   make it drop its addresses and the person's ssh sessions. After a wake, a guest that was connected and has no
   address, no name service or no internet, in two checks 10 seconds apart, joins its network again, once per wake, when
   the Mac's own path has been usable for 10 seconds (Network.framework's path monitor, behind the `HostInternetPath`
   port; at most 2 minutes of waiting for it) through a route that is not a tunnel. So does a guest whose attachment
   Virtualization.framework drops after the start window, once the guest runs and at most once a minute. The join and
   ADR-0010's move after a restart of osmatesd are one task, one join at a time, each taking the assignment's lease when
   it runs: the link goes down for 2 seconds and the guest renews its address. The details say "The network did not come
   back after the Mac woke (<verdict>); joining it again." and "Joined the network again."
9. **Guest sleep.** A guest's own sleep is not this decision's; a Linux guest that suspends to idle on the engine is
   roadmap FX-44.
10. **Keeping the Mac awake.** Each machine has `keepsMacAwake` in `config.json`, absent and off by default, and on a
    spec file's machine in its spec; it changes at any time, live, on either engine, in Machine Settings > Power,
    "Prevent automatic sleeping while this machine runs", and with `osmates vm set --keep-awake` or `--no-keep-awake`;
    `vm info` and `vm_info` show it for a library machine, not for a running spec file's, and agents cannot change it
    ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 11). While it is on and the machine starts, runs
    or stops, the worker holds a `ProcessInfo` activity with `idleSystemSleepDisabled` named "OSMates keeps the Mac
    awake while <name> runs" (`ActivityIdleSleepPrevention`, behind the `IdleSleepPrevention` port), the name cut at 64
    characters; a pause, the Mac's sleep, a stop, a failure and the worker's end let it go. It is apart from the
    worker's App Nap activity ([ADR-0053](0053-disk-image-copies-take-the-clone-work.md) point 8) and from coreaudiod's
    assertions for an engine machine's sound. The pane, the help and `vm info` say that closing the lid, the Apple
    menu's Sleep and a low battery still put the Mac to sleep, and that the display still turns off. The person's clones
    and throwaway runs keep it, so a CI runner's base can carry it; machines agents make or clone never have it. A
    revert keeps it. A change is a `settingsChanged` event and an audit line `keepsMacAwake`.
11. **Tests without a sleep.** A Debug worker also takes the notice from its `TestHostSleep` default, keyed by
    machine, `asleep` or `awake`, of which it takes changes only; a Release build never reads it. Real sleeps need a
    scheduled wake, which only root can set: `scripts/schedule-wakes.sh` schedules a night's wakes under `sudo`, and
    `scripts/sleep-cycles.swift` sleeps the Mac with `pmset sleepnow` and judges each wake by a numbered stream from the
    guest, the worker's log and `pmset -g log`, not by the guest's counter.

## Consequences

- The Mac sleeps and wakes hours later: the guest goes on where it was, its clock within a second of the Mac's once its
  agent answers, its network as it was, and a `vm exec` that streamed goes on.
- Power Nap and other dark wakes do not run guests.
- `vm events` and the audit trail show `paused` and `running` around each sleep; the reason says the Mac slept.
- The Mac waits at most 5 seconds for the workers before it sleeps, and they answer together. If osmatesd does not take
  the report in time, the machine is still held and shows running there until the report lands.
- A worker launched during a dark wake is not told of the sleep that follows; its clock is set at the next full wake.
  Nor is a macOS installation held; whether it survives a sleep is not known.
- A guest without an agent keeps its clock behind until its own time service sets it, and gets only the framework's
  attachment rule for its network.
- A guest can make its own network join again once per wake by reporting a false verdict, and a Mac behind a captive
  portal still counts as usable.
- A guest held longer than its DHCP lease keeps an address the Mac's DHCP server counts by wall time.
- A stop of a throwaway workspace machine while the Mac sleeps keeps it without its diff, as any hold of the host's does
  ([ADR-0082](0082-workspaces-and-shares-on-virtualization.md)).
- With the option on, a laptop on battery stays awake while the machine runs, and still sleeps when its lid closes,
  unless it is in closed-display mode; the display still sleeps.
- No agent's work keeps the Mac awake by itself; its harness can run under `caffeinate`.
- A machine renamed while it keeps the Mac awake is listed under its old name in `pmset -g assertions` until the
  activity ends.
- After a missed `kIOMessageSystemHasPoweredOn` and the person's Resume, the next `kIOMessageSystemWillSleep` is
  answered at once without a hold; the next `kIOMessageSystemHasPoweredOn` puts it right.

## Measurements

To come from the group run and the night run: the answers' times, release times, clock offsets, network times, dark
wakes and where they fell, and the guest's counter over each hold, over 100 short sleeps and two of 70 minutes.
