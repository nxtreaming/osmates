---
status: proposed
date: 2026-11-09
---

# ADR-0158: A machine's watchdog restarts it when its guest agent stops answering

## Context

People who keep a machine running all the time, such as a server or a Mac mini nobody watches, want a hung guest
started again without them, and a sign that the machine is alive.

What OSMates had:

- The worker's heartbeat. The worker records `agentLost` once the agent has been silent 10 seconds, and
  `guestUnresponsive` once the screen also stood still 30 seconds. A display macOS does not draw never counts as still
  ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) points 4 and 11). While the Mac's displays sleep, a
  Virtualization.framework machine's display is not drawn, so a Mac mini with its display asleep never reports one.
- The hang notice, 90 seconds after `guestUnresponsive`, about 2 minutes into the silence
  ([ADR-0110](0110-daemon-decides-app-delivers-notifications.md) point 8). The supervisor pushes every event to it.
- The Mac's sleep pauses a machine, and osmatesd's waits count `SuspendingClock` less the time it held the guest
  ([ADR-0109](0109-machine-sleep-and-wake-behavior.md) point 7). The supervisor keeps that held time per run.
- One restart path for the person and for programs in the guest: stop, then a cold boot with the run's window and
  network choice, which another request cancels ([ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md)).
- A stop gives the guest 30 seconds before it is cut ([ADR-0049](0049-shut-down-through-the-guest-agent.md)); a
  Windows stop may wait for servicing ([ADR-0060](0060-stops-wait-for-windows-servicing.md)); a revert forces a stop
  past `stopTimeout` ([ADR-0064](0064-hypervisor-memory-and-suspend.md) point 20).
- The login job's starts are recorded as calls of the actor `osmatesd` with the session `login`
  ([ADR-0123](0123-machine-start-at-login.md) point 6).

## Decision

1. **The setting.** `config.json` has `watchdog`, absent and off by default. It changes at any time through
   `MachineSettingChange.watchdog`, which osmatesd only records: no worker takes it. A change is a `settingsChanged`
   event and an audit line `watchdog`. A temporary machine refuses it: "A temporary machine is deleted when it stops,
   so its watchdog can't start it again." Clones never take it; a revert keeps it. A machine from a spec file has none.
   Agents cannot change it ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 11).
2. **Where it shows.** `osmates vm set --watchdog` and `--no-watchdog`, the form of the command line's other switches.
   `vm info` and `vm_info` say it when it is on; `vm info --json` and `vm_info`'s structured content have the key in
   the configuration. Machine Settings > Power has a third section, Restart When Not Responding, with a footer that
   says what counts and the cap; it is off for a temporary machine, with the refusal. No tool, no creation option.
3. **What counts.** The guest agent's silence, from the worker's `agentLost`, not `guestUnresponsive`: a server's
   screen says nothing, and an undrawn display never reports. The watchdog acts 170 seconds after `agentLost`, about 3
   minutes since the agent last answered. It counts on `SuspendingClock`, less the time osmatesd held the guest: the
   person's pause, a hold for room or the TPM, the Mac's sleep and a snapshot. The agent's answer, a restart of the
   guest, a resume from memory and any state but running and paused end the silence. A run whose agent never answered
   has no loss and is not watched; the start's wait says why (ADR-0071 point 9). An agent update and Windows' driver
   pass are no silence (ADR-0071 point 4, [ADR-0114](0114-windows-driver-updates-and-display-recovery.md)). Turned
   on during a silence, the 170 seconds count from then; turned off, the count stops.
4. **No new loop.** `MachineWatchdog`, a use case of osmatesd, is a second event sink of the supervisor, beside
   Notices. It holds one timer per silent machine with the setting.
5. **Restart.** With the setting still on and the machine running, the watchdog restarts through the supervisor's
   restart path (`Restarter.watchdog`). Once the supervisor's checks and the launch gate let it go, before the stop,
   the watchdog records `watchdogRestarting` with the restart's number in the hour. The stop is the one `vm stop` asks
   for, with the guest's grace and ADR-0060's wait for a Windows at work on its shutdown, which only the worker ends,
   by its stall and its cap. Past `stopTimeout` with no such wait reported, also when the worker does not take the
   stop, osmatesd forces it; the bound counts again from the end of each wait. The start is a cold boot with the
   run's window and network choice, through the launch gate and the room check, keeping a macOS machine's place.
   Another request's stop, start, suspend, revert or delete meanwhile cancels it. A guest that failed on its way down
   boots again.
6. **The cap.** At most 3 restarts in any hour, by the wall clock. osmatesd keeps each machine's restarts of the hour
   in `~/Library/Application Support/OSMates/watchdog-restarts.json`, reads it at its start and drops a deleted
   machine's; a record it cannot read counts no restart. The fourth time within the hour the watchdog makes the same
   stop, starts nothing, and records `watchdogLeftStopped` with an explanation and Start. A restart or stop refused
   before it acts, as during an update or a workspace's diff, is no restart: the watchdog records
   `watchdogRefused` with why, once a silence, and the silence counts again. A restart whose start fails, or whose
   new run fails before it runs, leaves the machine stopped, and `watchdogLeftStopped` carries why.
7. **Audit.** Each attempt is a call and a result of the actor `osmatesd` with the session `watchdog`: op
   `restartMachine` or `stop`, the machine, `silence` 180 and `restartsInHour`. The call is written before the
   supervisor's checks, as any caller's, so a refused one ends `failed`. The state events record the stop and the
   start. The watchdog's own events are not audited: the calls hold them.
8. **Telling the person.** `watchdogLeftStopped` becomes the notice `watchdog-<id>`, "<name> stopped responding", with
   the explanation and its nondestructive actions, in the machine's thread. It always posts, withdraws when the
   machine starts or is deleted, and follows ADR-0110's rate. A machine with the watchdog gets no hang notice while
   the watchdog can act: it acts a minute after the notice would come. Once it records `watchdogRefused` in a
   silence, the hang notice comes as for any machine, at once when the guest was already reported unresponsive. Its
   events still show `guestUnresponsive`. Each restart notifies nothing; events and the audit trail say it.
9. **Layers.** Domain: the key, the change, `Watchdog` (its times, words and record's name), `WatchdogRestarts`, the
   three events, the notice. Application: the ports `WatchdogTarget` and `WatchdogRestartStore`, `MachineWatchdog`,
   `SupervisorWatchdogTarget`, the supervisor's `restartForWatchdog`, `stopForWatchdog`, `heldTime(of:)` and its list
   of event sinks. Storage: `FileWatchdogRestartStore`. osmatesd's composition root wires it after Notices.
   Interface: the Power pane's section. Command line and MCP: the flag and the line.

## Consequences

- A machine with the watchdog whose guest hangs runs again about 4 minutes later; one that hangs again and again
  stops after 3 restarts in an hour, and the person is told.
- A restart is a cold boot: what the guest had not written is lost, as when a stop runs past its grace.
- A guest whose agent alone hangs restarts too, also while the person uses it; the pane says the agent is what counts.
- A program in the guest can stop the agent and so restart its own machine, at most 3 times an hour, on a machine the
  person opted in. It gains nothing a reboot from inside would not give it.
- A guest that hangs before its agent first answers, as at boot, is not restarted.
- A relaunch of osmatesd keeps the hour's count. A silence that began before it counts only once the agent answers
  and goes silent again.
- A Windows that installs updates as it shuts down for a restart may hold it up to ADR-0060's 2 hours.

## Alternatives

- `guestUnresponsive` as the trigger: it needs a drawn, still screen, which a Mac with its display asleep never gives
  a Virtualization.framework machine.
- The worker restarting its own machine: a new run is osmatesd's, and the hour spans runs.
- Polling each worker's silence: the events already carry it.
- The hour's count in `config.json`: a write to the bundle for a rate.
- The hour's count in osmatesd's memory alone: an update or launchd's restart after a crash within the hour would
  start it over.
- Forcing the restart's stop past `stopTimeout` while Windows works on its shutdown: ADR-0060's incident, on a disk
  the restart keeps.
- `watchdogRestarting` before the supervisor's checks: a refused attempt would read as a restart.
- Suspending the machine the fourth time: what hung is in its memory.
- Force Stop at once: the grace lets a guest whose agent alone hung shut down cleanly.
- A notice for each restart: the person acts only when the watchdog gives up.
- A setting for the silence or the cap: none is asked for yet.

## Amendments

- Amended by [ADR-0164](0164-free-pro-and-team-editions.md): turning the watchdog on needs OSMates Pro; without it the watchdog's restart and stop are
  refused before the stop, as during an update, so the hang notice comes as for a machine without one, and the
  setting stays.
- [ADR-0133](0133-macos-snapshots-before-os-updates.md) (2026-11-10): while Update macOS… installs an update, the
  watchdog's restart and stop are refused with `macOSUpdate` (`updating`), as an agent silent through the install's
  restart is no hang.

Tests: `MachineWatchdogTests`, `MachineWatchdogTests.restartsThreeMinutesIntoTheSilence`, `MachineWatchdogTests.noRestartWhileTheMacSleeps`, `MachineWatchdogTests.theFourthTimeInAnHourStopsItAndLeavesItStopped`, `MachineWatchdogTests.isOffByDefault`, `WatchdogTests`, `NoticeTests`, `NoticesTests.aMachineWithAWatchdogGetsNoHangNotice`, `NoticesTests.noticesAMachineItsWatchdogLeftStoppedUntilItStarts`, `NoticeModelTests.postsRoomAndDiffsAlways`, `VirtualMachineSupervisorTests.pushesEveryEventToItsNoticeSink`, `VirtualMachineSupervisorTests.aWatchdogRestartStopsThenStartsWithTheRunsChoices`, `VirtualMachineSupervisorTests.aWatchdogRestartForcesAGuestThatDoesNotShutDown`, `VirtualMachineSupervisorTests.aWatchdogStopForcesPastTheBoundAndStartsNothing`, `VirtualMachineSupervisorTests.aWatchdogRestartLeavesAWindowsAtWorkToTheWorker`, `VirtualMachineSupervisorTests.aWatchdogRestartOfAWindowsAtWorkStartsOnceTheWorkerEndsIt`, `VirtualMachineSupervisorTests.aWatchdogStopLeavesAWindowsAtWorkToTheWorker`, `MachineWatchdogTests.aRestartRefusedBeforeItsStopIsNoneAndTheSilenceCountsAgain`, `MachineWatchdogTests.aRefusalOfANewSilenceIsToldAgain`, `MachineWatchdogTests.keepsTheHoursRestartsAcrossARelaunch`, `NoticesTests.aMachineWhoseWatchdogCannotActGetsTheHangNotice`, `NoticesTests.aRefusalWithoutAStillScreenWaitsForOne`, `NoticesTests.theAgentsAnswerEndsTheRefusal`, `FileWatchdogRestartStoreTests`, `MachineLibraryTests.clonesHaveNoWatchdog`, `MachineLibraryTests.aTemporaryMachineHasNoWatchdog`, `MachineConfigurationTests.anAbsentWatchdogIsOff`, `MachineSettingChangeTests.watchdogIsRecordedOnly`, `MachineSettingsModelTests.setsTheWatchdog`, `VirtualMachineEventTests.saysWhatTheWatchdogDid`, `VirtualMachineToolboxPowerTests.saysWhenAWatchdogRestartsTheMachine`, `IntegrationTests.Watchdog`.
