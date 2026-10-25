# ADR-0072: Only the guest's own stop ends an installation

- Status: accepted. Roadmap FX-11. Amends point 4 of [ADR-0024](0024-windows-machines.md) and the consequence of
  [ADR-0063](0063-a-creations-worker-ends-with-its-creation.md) that a stop of a creation's machine counts as Setup
  done. Amends point 15 of [ADR-0048](0048-the-machine-window.md): a machine whose guest answers Shut Down reports
  `stopping` before it stops. Amends point 5 of [ADR-0060](0060-stops-wait-for-windows-servicing.md): the stop of a
  SIGTERM reports `stopping` before `stopped`. Amended by
  [ADR-0080](0080-a-new-macos-machine-installs-its-guest-agent-in-its-creation.md): a macOS set-up's own stop
  request, after its last step, makes the machine, and a stop before that step fails the creation.
- Date: 2026-10-22
- Evidence: `VirtualMachineSupervisorTests` (in `VirtualMachineSupervisorSetupEndTests.swift`:
  `aStopBeforeTheInstallationFinishesFailsTheCreation`, `aForcedStopBeforeSetupFinishesFailsTheCreation`,
  `aStopTheWorkerWasAskedForFailsTheCreation`, `aStopBeforeSetupStartsFailsTheCreation`,
  `anAdoptedInstallationThatRejoinsStoppingFailsWhenItStops`, `aRestartLoopDuringSetupFailsTheCreationWithItsDetail`;
  `aCancelledRevertRevertsNothing` in `VirtualMachineSupervisorStopTests.swift`; the creation tests that expect
  `installationFailed`), `VirtualMachineRunnerTests` (`aGuestThatShutsDownWhenAskedReportsStoppingFirst`,
  `aStopAfterAPressThatOutlastedTheLastNoticeWasAskedFor`, `aRequestKeepsTheMachineRunning`,
  `aGuestThatStopsAfterAFailedPressStopsByItself`, `aLoopDuringAShutDownRequestIsReportedAsALoop`,
  `terminationTurnsTheMachineOffAndSaysWhy`, `terminationStopsTheMachineBeforeItReports`,
  `shutDownAsksTheGuestFirst`, `reportsRunningAndThenStoppedWhenTheGuestShutsDown`),
  `IntegrationTests.Library.stoppingAnInstallFailsItsCreation`.
  - Without the change the stopped creations of these tests joined the library, the runner's stops asked for gave no
    `stopping`, and the cancelled revert reverted the files and started the machine again 65 seconds later.
    `aRequestKeepsTheMachineRunning`, `aGuestThatStopsAfterAFailedPressStopsByItself` and
    `aLoopDuringAShutDownRequestIsReportedAsALoop` pass without the change and fail once their part of it is taken
    out.
  - On a clone of `winbase-dd8add0` (Windows 11 Pro 26H2), SIGTERM to a worker of this build gave the events
    `stopping` and then `stopped`, where main's worker gave `stopped` alone. Windows' own `shutdown /s` gave `running`
    and then `stopped`.
  - From the Windows ISO, `vm stop` of a creation whose guest agent answered, late in Setup, had the agent shut Windows
    down: `vm create` failed 27.6 s later with "Windows was stopped before Setup finished.", and the creation kept its
    staged bundle and Keychain item for Resume or Delete. `vm stop --force` of the resumed creation failed it the same
    way in 1.1 s. A creation nobody stopped still joined the library once Setup shut the machine down.

## Context

A creation's machine joins the library once its guest stops and its worker has exited
([ADR-0063](0063-a-creations-worker-ends-with-its-creation.md)). Setup shuts the machine down when it is done, and a
macOS installation's worker reports `stopped` when the installer is done. But any stop ended the installation the
same way: `vm stop`, `vm stop --force`, Shut Down and Force Stop in the install window, and Quit and Force Quit of the
worker. Each made a half-installed machine a library machine.

The worker reports `stopping` before it stops a machine someone asked it to stop: osmatesd's stop and Quit through
its shutdown, osmatesd's power-off and Force Stop through the forced stop. Two paths did not:

- Force Quit's SIGTERM turned the machine off and reported only `stopped`
  ([ADR-0060](0060-stops-wait-for-windows-servicing.md)).
- Shut Down in the window presses the power button and keeps the machine `running`, since the guest may decline
  ([ADR-0048](0048-the-machine-window.md)). A guest that answered went from `running` to `stopped`, as Setup's own
  shutdown does.

`vm create`'s Control-C already ended the creation's wait since ADR-0063. A cancelled revert job (`vm_revert`,
cancelled with `job_cancel` or `osmates job cancel`) did not: its wait for the stop swallowed the cancellation and went
on until the machine stopped, up to the stop's bound and the forced stop after it, about 3 minutes, and then reverted
the files and started the machine again.

## Decision

1. **Only the guest ends Setup.** The supervisor marks a machine once its state becomes `stopping`: its own stop,
   forced or not, an owner's exit, and every stop the worker reports. An installation that rejoins a restarted daemon
   in `stopping` is marked too. A staged machine joins the library only when it stopped unmarked. A marked one fails
   the creation with "Windows was stopped before Setup finished." or "macOS was stopped before its installation
   finished.", whether it ended `stopped` or `failed`, and also before Setup started. The creation stays for Resume
   or Delete, as a failed installation does ([ADR-0047](0047-library-window-and-machine-creator.md)).
2. **Every stop someone asks for says so first.** SIGTERM turns the machine off first, as before, since the worker
   exits 10 seconds after it whether osmatesd answers or not, and then reports `stopping` and `stopped`. A guest that
   stops while the window's Shut Down is in flight, from a press until the last request's notice says the guest did
   not shut down, reports `stopping` with "The guest was asked to shut down." before `stopped`. A guest that stops
   later, or by itself, still goes from `running` to `stopped`, and a restart loop that OSMates cuts reports `failed`
   alone, also during a Shut Down request.
3. **Installation failures say so.** A creation's install waits fail with `ServiceError.installationFailed`, "The
   installation failed: <reason>", where they used `launchFailed`, which keeps "The worker could not be launched" for
   launches.
4. **A cancelled revert ends.** The wait for a stop throws once its task is cancelled, so a cancelled revert neither
   waits out the stop nor reverts after it.

Not chosen:

- A field in the worker's report that says who stopped the machine: the order of the states carries it once every
  stop someone asks for reports `stopping`.
- Discarding a stopped creation, as a cancelled one is: a stop is not a cancel, and a failed installation stays for
  Resume or Delete.
- Marking an installation for good once the window asked for Shut Down: Setup may not take the power button, and its
  own shutdown later still finishes it.
- Reporting `stopping` before SIGTERM's stop: the report waits for osmatesd's answer, and the stop must not.

## Consequences

- `vm stop`, `vm stop --force`, Shut Down and Force Stop in the install window, and Quit and Force Quit of the worker
  fail the creation, which waits for Resume or Delete.
- A Setup that shuts the machine down by itself before its first logon is done still counts as finished, as when a
  step of the first logon fails before its `shutdown /s` (roadmap FX-41).
- A Shut Down from the window that the guest answers after its notice ended counts as the guest's own stop.
- `vm events` shows `stopping` before every stop someone asked for, the worker's termination and a Shut Down the guest
  answers among them.
- Install failures read "The installation failed: …" where they read "The worker could not be launched: …".
- A cancelled revert job returns at once; the machine goes on stopping, and nothing is reverted. `osmates snapshot
  revert` is no job: osmatesd does not cancel its revert when the CLI exits.
