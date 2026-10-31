# ADR-0060: A stop waits while Windows works on its shutdown, a restart loop stops the machine, and a stop can be forced

- Status: accepted. Roadmap FX-29. Amends [ADR-0049](0049-shut-down-through-the-guest-agent.md) points 4 and 5 and
  its consequences on the grace, and [ADR-0027](0027-power-button.md) point 3: a Windows machine on the engine whose
  agent has taken the shutdown, or that shows its update screen, is not turned off at the end of the grace or when the
  host holds it, and input turns a Windows display on before every press. Amends point 5 of
  [ADR-0033](0033-clones-and-runs.md): the stop of an ephemeral machine is forced once it outlasts ADR-0049's old
  bound. Adds two event kinds to point 7 of [ADR-0035](0035-frames-events-and-input.md) and `force` to `vm_stop` in
  point 1 of [ADR-0036](0036-mcp-surface.md).
  Amends points 15 and 16 of [ADR-0048](0048-the-machine-window.md): Shut Down turns the display on before its press
  and says when the guest did not shut down, Force Stop warns while Windows works on its shutdown, the library shows
  the window of a machine that shuts down and can force its stop, a Quit that meets such a wait is refused, a forced
  stop through osmatesd ends the worker, and Force Quit's SIGTERM stops the machine as a forced stop does. Adds two
  steps to point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md) and replaces its consequence on servicing.
  Amends point 4 of [ADR-0029](0029-hypervisor-snapshots.md) and point 3 of [ADR-0024](0024-windows-machines.md):
  new Windows machines fail over to Windows RE after a failed start. Points 3, 4 and 7 are amended by
  [ADR-0063](0063-a-creations-worker-ends-with-its-creation.md): a creation's end shares the forced stop's power-off,
  which reports "osmatesd turned the machine off." and ends a macOS installation, and its force-quit, the deletion of
  an installing creation turns its machine off at once instead of stopping as `vm stop` does, and an installation's
  worker does not wait for a stop code read after a restart loop, whose detail then promises none. Point 5 is amended by
  [ADR-0072](0072-guest-side-faults.md): the stop of a SIGTERM reports `stopping` before `stopped`.
  Roadmap FX-02 adds to point 4, in place, the deletion of a machine that is stopping, which waits for that stop
  instead of refusing, and amends point 1 of [ADR-0031](0031-jobs.md): `vm_delete` runs as a job; evidence:
  `VirtualMachineSupervisorTests` (`deletesAMachineOnceItsStopEnds`,
  `deletesAMachineWhoseStopOutlastsTheOldBoundOnceItIsForced`, `stillRefusesToDeleteAMachineThatRuns`,
  `refusesToStartAMachineWhoseDeleteWaitsForItsStop`, `refusesAtOnceToDeleteAMachineWhoseRevertStopsIt`,
  `aCancelledDeleteLeavesAMachineThatStops`), `VirtualMachineToolboxCreationTests.vmDeleteWaitsForAStopUnderWayAsAJob`,
  and on 2026-10-22 a `vm delete` sent right after `vm stop` of a Debian machine, which waited 3.7 s for the stop and
  deleted it. Roadmap FX-02 also adds to point 3, in place, a stop of the worker's own that Virtualization.framework
  ends as a failure; evidence: `VirtualMachineRunnerTests` (`powerOffStopsAMachineWhoseEngineEndsTheStopAsAFailure`,
  `forceStopStopsAMachineWhoseEngineEndsTheStopAsAFailure`,
  `terminationOfAMachineWhoseEngineEndsTheStopAsAFailureSaysWhy`, `aShutdownCutThatTheEngineEndsAsAFailureStops`,
  `aMachineThatFailsWithoutAStopReportsTheFailure`), and on 2026-10-22 `IntegrationTests` `AgentCore`, `AgentUpdate`
  and `DaemonRestart` at host load 40 to 80, every teardown's forced stop ending stopped; the framework's failure did
  not recur then, nor in five forced stops of a Debian machine at load 106 to 130 with this build or main's.
  Point 11 and the last consequence are amended by [ADR-0055](0055-windows-suite-on-a-base-install.md) point 11 (roadmap
  FX-40): the suite runs one guest at a time, so `restart-loop` runs its clones with the machine stopped, and
  `servicing-stop` clones the machine stopped and stages the update on that clone once the machine has stopped for the
  last time. Point 4 is amended by [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): the stop of an ephemeral
  machine with a workspace takes its diff first, and the bound starts once the diff ends. Point 5 is amended by part 3
  of [ADR-0064](0064-hypervisor-memory-and-suspend.md): a Quit suspends a machine that can, and osmatesd stops a
  machine through the worker's session. Point 5 is amended by [ADR-0091](0091-quitting-a-machine-asks-first.md): a
  person's Quit is answered at once and the worker quits once its machine ended; only macOS's quit at a logout, restart
  or shutdown is refused while a stop waits for Windows. The consequences are amended by
  [ADR-0092](0092-user-docs-live-in-this-repository-and-osmates-com-publishes-each-releases.md):
  the stop's wait and the recovery key, which they say the README covers, are in `docs/guide/windows.md`. Point 4 is
  amended by part 4 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) (point 20): a revert turns a running, paused
  or starting machine off once the snapshot its policy takes first is saved, without the guest's shutdown, and still
  waits for a machine that was already shutting down. Point 7 is amended by
  [ADR-0102](0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md): the loop's detail names the stop
  code's number only, or says a stop code showed; its `stopCodeShown` event keeps the name read off the screen.
  Point 2 is amended by [ADR-0109](0109-a-machine-pauses-while-the-mac-sleeps-and-may-keep-it-awake.md): a hold for
  the Mac's sleep reads no screen and does not turn the machine off, the guest is asked once the Mac is awake, and the
  grace's end moves out by the hold.
  [ADR-0118](0118-every-release-passes-a-nights-soak-of-windows-on-the-engine.md) has the release soak install the
  pinned cumulative update too, and a release refresh the pin before its soak when Microsoft has a newer one for the
  base's version.
  Amended by [ADR-0114](0114-windows-drivers-change-after-a-snapshot-and-the-firmware-framebuffer-is-the-way-back.md): a
  stop screen on the ramfb is no display fall back, since its agent does not answer before the reset.
- Date: 2026-10-18
- Evidence: `WindowsScreenTests`, `GuestRestartsTests`, `ShutdownWaitTests`, `DeadlineTests`,
  `TextRecognitionDeadlineTests`, `TerminationSignalTests`, `NVMeTests.countsTheBytesOfWritesThatWentThrough`,
  `ForcedStartOutcomeTests`, `StopPolicyTests`, `LibraryModelTests` (`forcesTheStopOfAMachineThatShutsDown`,
  `aRunningMachineCannotBeForcedFromTheLibrary`), `WindowsSuitePlanTests`,
  `MessageEnvelopeTests.roundTripsForcedStopsAndShutdownWaits`, `ToolSchemaTests.vmStopTakesForce`,
  `VirtualMachineToolboxTests.stopsAMachineOrPowersItOff`, `VirtualMachineSupervisorTests`
  (`aForcedStopPowersOffWithoutTheGuest`, `aWorkerThatDoesNotAnswerIsForceQuit`,
  `aWorkerThatRefusesThePowerOffIsForceQuit`, `aForceQuitWorkerThatOutlastsItsBoundIsKilled`,
  `aForcedStopOfAMacInstallationIsRefused`, `aForcedStopOfAMachineWithoutAWorkerIsNotReady`,
  `aRevertOfAMachineThatShutsDownForcesOnlyPastTheOldBound`, `aRevertOfAMachineWhoseShutdownEndsIsNotForced`,
  `anEphemeralStopForcesOnlyPastTheOldBound`,
  `aStopOfAKeptMachineIsNeverForced`,
  `showsTheScreenOfAStopThatWaitsForWindows`, `aReportCarriesTheShutdownWait`), `VirtualMachineRunnerTests`
  (`waitsForAWindowsThatTookTheShutdown`, `showsTheUpdatePercent`, `cutsAShutdownWithoutProgress`, `cutsAtTheCap`,
  `keepsWaitingWhileTheDiskIsWritten`, `cutsAFlatUpdateScreenAtTheStall`, `keepsAHeldWindowsShutdownHeld`,
  `holdsAPressedStopWhileTheUpdateScreenShows`, `pressesAgainOnceTheUpdateScreenIsGone`,
  `keepsAPressedWaitThroughAFailedRead`, `readsTheScreenAgainAfterARestartInAPressedWait`,
  `waitsForAWindowsThatRestartsInAPressedStop`, `readsTheScreenOfAWindowsHeldBeforeTheStop`,
  `turnsOffAHeldWindowsWithoutUpdateWork`, `cutsAPressedStopWithoutUpdateWork`, `givesALateAgentPowerOff`,
  `repeatsPowerOffAtMostOnceAMinute`, `asksTheAgentAgainAfterARestartInAnAcceptedStop`, `powerOffEndsAWait`,
  `forceStopEndsAWait`, `reportsTheWaitAgainOnRejoin`, `keepsTheWindowsShutDownNoticeWhileUpdatesShow`,
  `movesThePointerBeforeThePress`, `linuxKeepsTheGrace`,
  `stopsAWindowsMachineThatRestartsFiveTimesBeforeItsAgent`, `turnsOffAtOnceWhileTheReadIsSlow`,
  `countsAStopCodeAfterTheAgentAnswered`, `doesNotCountUpdateRestarts`, `doesNotCountLongBoots`,
  `recordsRestartsOfOtherGuestsWithoutACount`, `aLoopEndsAWaitingStop`, `preparesTheRecognizerForWindowsOnly`,
  `powerOffStopsTheMachineWithoutAskingTheGuest`, `forceStopKeepsTheWorker`,
  `terminationTurnsTheMachineOffAndSaysWhy`, `terminationDuringAStopSaysWhy`), and ADR-0049's runner tests unchanged;
  `IntegrationTests.Windows` steps `restart-loop` and `servicing-stop`, `IntegrationTests.HypervisorEngine`
  (`resetsAndBootsAgain` with its `restarted` event). Checks on throwaway clones of the suite's base, Windows 11 26H2
  at 26300.9457, on 2026-10-18: with KB5127648 (26300.9711) staged by DISM, which took 7 minutes and answered 3010,
  `vm stop` had the agent's `power/off` taken, waited past the grace with "Windows is installing updates" while the
  screen read "You're 30% there. Please keep your computer on." and the disk image changed in every 5-second sample,
  and Windows powered off by itself after 57 seconds; in an earlier run, with the display off, the stop said "Windows
  is still shutting down" and Windows powered off after 6 minutes 11 seconds. Both booted to the agent in 27 seconds
  at 26300.9711 with no Kernel-Power 41 or EventLog 6008; the next stop took 27 seconds after the first run and 8
  after the second. Under `DisplayBootFailures` with Windows RE on, two restarts and two forced stops within 2 minutes
  of boot completion, and two reverts in a row of a snapshot taken 30 seconds after sign-in and of one at the login
  screen, each booted Windows; a start without `stornvme` stopped at INACCESSIBLE_BOOT_DEVICE twice, which the worker
  read from the restarts' last frames, and Windows RE then showed Automatic Repair and waited. With failed starts
  ignored, the worker turned such a clone off after 5 restarts in 296 seconds, naming the stop code. With the display
  off for up to 2 minutes and the agent's service stopped, the pointer move and the press of `vm stop` shut Windows
  down in 4 and 7 seconds; in a third run, the agent's service still stopping, Windows recorded the press but neither
  turned its display on nor shut down, for a reason not established, and was cut at the grace. In a fourth, at the
  login screen, Windows took the press within 2 seconds, the Windows Update service outlasted its preshutdown time
  (Service Control Manager 7043, 18 seconds after the press), and with no update screen read the machine was cut at
  the grace, 9 seconds after EventLog 6006. The window's Shut Down was not measured. Force Quit's SIGTERM turned a
  clone off, with its reason, in 2 seconds. `servicing-stop` forced the clone's stop at 24% in a base run, at 26% in
  an ISO run and at 28% on a kept clone with this policy. In the base run the next start booted Windows after 2 quick
  restarts. In the other two Windows stopped at CRITICAL_PROCESS_DIED, then at PHASE1_INITIALIZATION_FAILED (0x32). In
  the ISO run Windows RE's Startup Repair found "A recently serviced boot binary is corrupt", took "Abort pending update
  installations" and powered the machine off 33 seconds after the second restart, and the start after that booted
  Windows in 14 seconds at 26300.9457, with no restart pending. On the kept clone Windows RE restarted the machine 30
  seconds after the second restart, and Windows booted to its agent 10 seconds later. On the final tree, on
  2026-10-19, a base run and an ISO run passed every Windows step: the forced clone, at 27% and at 24%, met Startup
  Repair's "Abort pending update installations" and was powered off, and the start after it booted Windows; the stop
  over the update ended by itself after 2.5 minutes and the next stop took 12 to 14 seconds; `restart-loop` stopped
  its first clone after 5 restarts at INACCESSIBLE_BOOT_DEVICE (0x7B) and forced the second off in 1 second.

## Context

On 2026-10-16 a `vm stop` reached a Windows 11 machine as it applied a cumulative update, KB5127648 (26300.9711), in
its shutdown. Windows Update had staged the update with a restart pending. The shutdown started the Windows Modules
Installer (`TrustedInstaller`), which took the preshutdown notification, raised its preshutdown timeout to an hour in
15-minute blocks and ran `poqexec.exe` over `pending.xml` in one NTFS transaction. At 19% the worker's 30-second grace
ended and the machine was turned off ([ADR-0049](0049-shut-down-through-the-guest-agent.md)). The transaction stayed
open. The boot loader reads the volume past it, so it loaded a new kernel, `ci.dll`, `ntdll.dll` and `smss.exe` with
the old `winload.efi`, `ClipSp.sys`, `Classpnp.sys` and `tbs.sys`, and Windows stopped with
PHASE1_INITIALIZATION_FAILED (0x32) every 20 seconds. Nothing told the person: the answer file sets
`bootstatuspolicy IgnoreAllFailures` and `recoveryenabled Off` ([ADR-0029](0029-hypervisor-snapshots.md)), so the
boot manager never started Windows RE, which Setup had put on its own partition. Mounting the volume from Windows PE
rolled the transaction back, and Windows then finished the update by itself.

On 2026-10-17 a person chose Shut Down in another Windows machine's window. Its display was off, so the press only
turned the display on (ADR-0049's measurement), the window said "Shutting Down" and nothing happened, and 37 seconds
later the person force-quit the worker from the Dock. Force Quit sends SIGTERM, which the worker did not handle: its
vCPUs ended with the process, and osmatesd recorded "The worker exited without reporting a final state."

What the host can know:

- The agent's `power/off` answers once Windows has taken the shutdown, or already shuts down. The incident's update
  was applied in such a shutdown, without `SHUTDOWN_INSTALL_UPDATES`. The same work can also run at the next start,
  before any agent.
- Windows shows its update work on the screen, with a percent, in the shutdown and at the next start.
- A servicing Windows writes to its disk all along. A shutdown that hangs writes nothing.
- The registry keys of Microsoft's pending-restart checks say that work is pending, not that the shutdown is doing
  it. The Windows Modules Installer ran for the 8 and 10 minutes watched on clones that installed nothing, and
  `WindowsUpdateManager`'s `IsWorking` stayed true with the Windows Update service stopped
  ([ADR-0055](0055-windows-suite-on-a-base-install.md)). No agent runs during boot-time work, in Setup or right after
  a revert. The accepted shutdown, the disk and the screen are what the host sees in all of these, the first two in
  any display language.

What Windows does after a failed start: the loader sets a flag when Windows starts, and Windows clears it before the
sign-in screen. A flag found at the next start is a failed start, and the boot manager starts Windows RE.
`bootstatuspolicy` chooses which failures fail over; Windows' default, `IgnoreShutdownFailures`, ignores failed
shutdowns, and `DisplayBootFailures` fails over after a failed start and ignores failed shutdowns and failed
checkpoints. Windows RE also starts after two unexpected shutdowns, or two restarts, within two minutes of boot
completion, which `bcdedit` maps to no policy. ADR-0029 turned Windows RE off because two reverts in a row of a
running machine's snapshots landed in it under the default policy.

The engine sees every restart: Windows restarts through PSCI `SYSTEM_RESET`, and the engine resets the devices and
starts the firmware again in the same worker. Windows' stop screen names the stop code. Virtualization.framework
reports no restart.

macOS installs an update to a new snapshot of its signed system volume, and "the old system version can be restored
without reinstallation" (Apple Platform Security). Debian's and Ubuntu's unattended-upgrades upgrades in minimal steps
"for safety against e.g. power failure" and has dpkg finish an interrupted run.

## Decision

1. **Windows at work.** A stop of a Windows machine on the engine treats Windows as working on its shutdown once its
   agent accepted `power/off` in that stop, or once a read of the screen shows Windows' update work: a line with
   "working on updates", "configuring windows updates", "don't turn off your", "do not turn off your" or "keep your
   computer on", with the first percent on it, or on a line of its own, with "complete", or as "You're 30% there."
   in Windows 11 26H2. A stop that pressed the power button reads the screen from the press on, with a pause of 2
   seconds between reads, and the grace's cut waits for the read under way, which has Vision's deadline. A read that
   fails or outlasts the deadline tells nothing. Windows RE's and BitLocker's recovery screens are no update work.
2. **The wait.** At the end of the grace the worker does not turn a Windows at work off. It reports `stopping` with
   "Windows is installing updates (19%, 4 min so far). It turns the machine off when it has finished; forcing the stop
   now can leave Windows unable to start." or "Windows is still shutting down (3 min so far). It is turned off if it
   shows no progress for 10 minutes; …", and the wait in the machine's status (`shutdownWait`), again when the work or
   the percent changes, every minute, and to a restarted osmatesd. Every 20 seconds it reads the bytes the guest has
   written to its disks and, with no read under way, the screen. It waits while either moves, and turns the machine off
   after 10 minutes of neither, or after 2 hours, each with its own reason. While the host holds the machine it never
   turns it off, and neither clock runs; a Windows the host holds when the stop begins has its screen read once first.
   The grace, the stall and the cap are measured on the suspending clock, so a sleep of the Mac counts toward none of
   them. A restart during the stop is progress, and a pressed stop whose guest restarts waits as for update work. An
   agent that answers during the stop gets `power/off`, at most once a minute, which restarts a shutdown that Windows
   aborted. A restart during the stop lets the next boot's agent be asked again, as Windows may boot back to its
   desktop. A wait that began on a pressed stop lasts until two reads in a row, 20 seconds apart, find the update
   screen gone; then the worker presses again, says so, and gives a new grace. Other guests keep ADR-0049.
3. **Force.** `osmates vm stop --force`, `vm_stop` with `force`, and Force Stop in the window and in the library turn
   the machine off at once, also during a wait. osmatesd asks the worker's `powerOff`, which reports `stopped`, and
   force-quits a worker that does not answer in 5 seconds. `NSRunningApplication.forceTerminate()` sends SIGTERM only,
   which the worker answers as point 5 says; a worker still running 15 seconds later, past the bound of its own
   handler, is killed with SIGKILL, as launchd kills a job past its exit timeout. A force-quit worker that ends
   without a report is recorded as "Powered off; the worker did not answer and was force-quit." The window's and the
   library's alerts say, while Windows works, that Windows may not start again. A forced stop through osmatesd ends
   the worker, as any osmatesd stop does; the window's own keeps the window. osmatesd refuses a forced stop of a
   machine that installs macOS.
   Virtualization.framework can end a forced stop, or a stop cut at the end of ADR-0049's grace, as a failure, "The
   virtual machine stopped unexpectedly.", when the machine's process exits before the framework hears the stop; on
   2026-10-22, in a run at host load 40 to 138, it did so about 8 seconds after nine forced stops of Linux machines.
   The worker reports that end as the stop it asked for and logs the framework's error.
4. **Discarded disks.** The stop of an ephemeral machine, the revert of a running one and the deletion of an installing
   creation stop as any stop does, so Windows' shutdown writes the shares, and are forced only once they outlast
   ADR-0049's old bound, 2 minutes and 50 seconds. The deletion of a machine that is stopping waits for that stop the
   same way, then deletes it; a machine that runs, or one a revert stops, is still refused. The machine takes no other
   work from the delete's start, and a cancelled delete job stops waiting and leaves it. `vm_delete` is a job, so its
   call answers within `wait_seconds`; `vm delete` waits in its call, as `snapshot revert` does for its stop
   (roadmap FX-02).
5. **Quit.** The worker's Quit, from its menu, the Dock, osmatesd or a logout or restart of the Mac, shuts down as a
   stop does. A Quit that meets a wait for Windows, or one whose stop comes to wait, is refused, and the worker quits
   once the guest has powered off. SIGTERM, from Force Quit or from osmatesd's force-quit, which a dispatch source
   catches, stops the vCPUs and the disks as a forced stop does, reports `stopped` with "The machine was turned off as
   by a power cut: its worker was terminated.", and exits. A queue of its own ends the worker 10 seconds after the
   signal when a hung main thread or runner keeps the stop from returning.
6. **The press.** Before a Windows machine on the engine is asked to shut down, through its agent or the power
   button, and before every press of its power button, the worker moves the pointer one pixel and back and waits 2
   seconds, so that a Windows whose power plan turned the display off takes the press as a shutdown and not as input
   that turns the display on, and shows its update screen. Input that holds the turn already turns the display on, and
   the move is left out then. Of three `vm stop` presses measured with the display off, two shut Windows down and one
   was not taken, for a reason not established. The window's Shut Down still sends no `power/off`, which closes apps
   without asking to save. Its notice, "Shutting Down", lasts 2 minutes, and on a Windows machine on the engine as
   long as the screen shows update work, as "Installing Updates, 19%"; then the window says "Did Not Shut Down" for 2
   minutes more, which covers a press Windows did not take.
7. **Restarts.** The engine reports every restart, with the frame a Windows machine showed before it. The worker reads
   that frame with Vision, one read at a time, and keeps only a `Stop code:` line, an underscore read as a space taken
   back. A restart counts when the boot it ends lasted under 3 minutes and either no agent answered in it or its frame
   showed a stop code; a frame with update work, or any other restart, resets the count. It counts once its read lands
   or 30 seconds after the restart, unread. At 5 the worker turns the machine off and reports it `failed`: "Windows
   restarted 5 times in a row, each within 3 minutes of starting, so OSMates turned it off. Its screen showed Stop
   code: NAME (0xNN)." Each restart is an event, `restarted` with its count for Windows, and each stop code read is
   one, `stopCodeShown`, also when it lands after the count. The worker readies Vision when a Windows machine starts,
   with a line it draws, and each read has a 3-minute deadline that does not wait for Vision.
8. **Windows RE.** The first logon sets `bootstatuspolicy DisplayBootFailures` and no longer turns Windows RE off, so
   it stays as Setup leaves it, on. A start that fails before the sign-in screen fails over to Windows RE, whose
   Automatic Repair mounts the volume, which rolls back a transaction a cut left open. Reverts, clean restarts and
   forced stops after the sign-in screen boot Windows, as measured. Machines made before this keep their settings.
9. **The screen of a waiting stop.** `vm screenshot`, `vm text` and `screen_capture` show the screen of a machine whose
   stop waits for Windows, so that its update screen can be read.
10. **macOS and Linux.** No change. No documented interface tells the host that macOS or a Linux package manager is
    mid-update, and both are built to survive a power cut there.
11. **Suite.** `restart-loop`, after the disk steps and before `bitlocker`, stops the run's machine, clones it, turns
    the clone's NVMe driver off with failed starts ignored, and checks that the worker stops it within 6 minutes after 5
    restarts, with INACCESSIBLE_BOOT_DEVICE (0x7B) in `vm info` and its events. When the machine's boot entry has the
    answer file's `DisplayBootFailures`, a second clone without the driver, started once the first is off, reaches
    Windows RE instead, with fewer counted restarts than the limit, and `vm stop --force` turns it off within 10 seconds
    and ends its worker. `servicing-stop`, last, stops the machine, clones it and starts it again, stages a pinned
    cumulative update with DISM on the machine, stops it with a plain `vm stop`, and checks that it is still stopping 35
    seconds later with "Windows is installing updates" in its events, is not cut, stops by itself within an hour, starts
    with the update's build, has no Kernel-Power 41 or EventLog 6008 since, and stops next in under 28 seconds. With the
    machine stopped, it starts the clone, stages the update on it once Windows has restarted for the clone's new devices
    and the agent answers ([ADR-0055](0055-windows-suite-on-a-base-install.md) point 1), and repeats the incident there:
    a plain stop, forced once Windows shows 15% or more, and a start that boots Windows, reaches Windows RE, asks for
    the recovery key of the drive `bitlocker` encrypted, or ends as a restart loop that names its stop code, within 20
    minutes; it prints which. A start that Windows RE ends by powering the machine off is followed by one more, which
    boots Windows within 20 minutes and finds Startup Repair's log written since the forced stop; the step prints its
    repairs. A machine whose build is not older than the pin fails the step. It runs from the ISO, and from a base or on
    a kept clone when `OSMATES_WINDOWS_STEPS` names it, which the base run of a change to the stop path, the answer file
    or the agent's power methods does; `make integration` fetches the update for ISO runs and for runs that set
    `OSMATES_WINDOWS_STEPS`. The runner still turns automatic updates off for the other steps.

## Consequences

- `vm stop`, the library's Shut Down, the worker's Quit and a Mac logout never cut a Windows that services in its
  shutdown while it makes progress. Such a stop lasts as long as Windows' work. `vm info`, `vm_info`, the events, the
  window and the library say why, and a forced stop ends it.
- The guest decides how long such a stop takes, up to 2 hours unless forced, and a Mac logout or restart is refused
  meanwhile. A Windows that takes the shutdown and then hangs without writing is turned off after 10 minutes instead
  of 30 seconds.
- A press reaches a Windows whose display is off more often, but not always: one of three measured presses was not
  taken. The window then says "Did Not Shut Down", and Force Stop is left. Whether the window's Shut Down shuts down
  such a Windows is an owner check, as only real input on the window drives it.
- Without its agent, a Windows that took the press but shows no update work still gets ADR-0049's 30 seconds: the host
  does not see that shutdown, and one at the login screen, slowed by the Windows Update service, was cut after
  EventLog 6006. `vm stop --help`, `vm_stop` and the README promise the wait only for a Windows whose agent took the
  shutdown or that shows its update screen.
- Force Quit of a worker, and osmatesd's force-quit, turn its machine off with "its worker was terminated" instead of
  a failure without a final state; a forced stop through osmatesd reports `stopped`. A worker that its handler cannot
  end is gone 15 seconds later.
- A stop that waits through a sleep of the Mac goes on as it was when the Mac wakes.
- A loop of failed starts on a machine made before this decision, or one Windows RE does not end, stops after 5
  restarts and names its stop code. A Windows that cannot start fails over to Windows RE after two failed starts, as
  a PC does, and waits there for input. When Startup Repair rolls back an update that a cut left half applied,
  Windows RE restarts the machine or powers it off instead: the events show the stop codes and then a third restart or
  `stopped`, and Windows boots after the restart or at the next start, at the old build where measured. Two cuts
  within 12 seconds of a start, and a snapshot taken 6 seconds into one and reverted twice, still booted Windows.
- Microsoft documents that Windows RE started after failed starts unlocks BitLocker with the TPM when BitLocker binds
  PCR 7, as it does here ([ADR-0051](0051-firmware-trust-setup-and-tpm-state.md)). Whether it does on the engine is
  not measured yet: on a clone of the base, BitLocker's protection was still off after 15 minutes of encryption. If
  Windows RE or the boot manager asks for the recovery key, the person sees BitLocker's screen, not a silent loop.
  `servicing-stop` takes that screen as an answer and prints what its forced start met, and the README says where
  the key is.
- Every restart of a Windows machine on the engine costs one PNG and one Vision read in its worker. A loop met before
  Vision is ready is stopped without its stop code, which an event adds later.
- The update screen is read in English; in another display language the wait still holds through the agent and the
  disk, and only the percent and the press path's hold are lost.
- `servicing-stop` stages the update on the run's machine and then on a clone, one after the other, and starts the clone
  again after its forced stop, and once more when Windows RE powers it off. On a clone of the base DISM took 7 minutes
  and the stop over the update 1 to 6 minutes. The update, 4.5 GB, is pinned with its SHA-256 and changes when the
  suite's ISO does.
