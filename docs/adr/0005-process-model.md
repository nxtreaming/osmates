---
status: accepted
date: 2026-10-06
---

# ADR-0005: UI app, supervising LaunchAgent and one worker app per VM

## Context

A `VZVirtualMachine` lives only as long as the process that created it: Virtualization.framework runs each VM in
its own XPC service, which exits with its client. Several things must outlive any single VM or the UI:

- the list of machines and their states;
- shared networks;
- later the image store, the policy engine and MCP.

A VM's window, Dock tile and USB passthrough need an app bundle.

## Decision

1. `OSMates.app` is the UI. It never owns a VM.
2. `osmatesd` is a per-user LaunchAgent, registered with `SMAppService.agent(plistName:)` and reached over XPC.
   It runs `VirtualMachineSupervisor`, which:
   - starts a machine by launching a new instance of the worker app;
   - answers the worker's check-in with the machine to run;
   - records every state change the worker reports;
   - notices workers that exit without reporting;
   - keeps the record of a machine started from a spec file while it runs and for an hour after it stops or fails, as
     jobs are kept ([ADR-0031](0031-long-operations-run-as-jobs.md) point 9), and lists and describes it until then, the one that runs
     first and else the one that ended last when names repeat; a library machine is listed from its bundle and
     described from its own record, never from another machine's of its name, and its record lasts until its next
     start or its deletion.
3. `OSMatesWorker.app` sits in `OSMates.app/Contents/Helpers` and is launched once per machine with
   `NSWorkspace.OpenConfiguration.createsNewApplicationInstance` and `--machine <identifier>`. It runs
   `VirtualMachineRunner`: check in, build and start the machine, report its states, shut it down when asked.
4. `osmates`, the command-line tool, and the app are clients of the supervisor through
   `VirtualMachineService`.
5. Nothing runs as root and there is no privileged helper.

## Consequences

Quitting or crashing the UI or one worker leaves every other VM running. All clients go through
the supervisor, which is the natural place for policy and audit. Every message between processes crosses XPC
and is defined in `OSMatesContracts` (ADR-0007). The supervisor keeps its state in memory for now; recovery after its
own restart is still to be implemented.

## Amendments

- [ADR-0008](0008-vmnet-network-ownership.md) narrows shared networks to those managed by the daemon.
- Point 3 is amended by [ADR-0048](0048-the-machine-window.md): a worker may keep its window after its machine
  stops.
- Point 2 is amended by [ADR-0063](0063-creation-workers-end-with-creation.md): the supervisor ends a
  creation's worker with its creation.
- On 2026-10-22, [ADR-0005](0005-process-model.md) adds to point 2 that the supervisor forgets the record of a
  machine started from a spec file an hour after it ends.
- Point 3 is amended by [ADR-0064](0064-hypervisor-memory-and-suspend.md): a worker asked to quit suspends its
  machine, and the supervisor stops a machine through the worker's session.
- Point 2 is amended by [ADR-0093](0093-daemon-updates-restore-running-machines.md): an
  `osmatesd` whose bundle was replaced launches no worker, and exits once nothing it runs delays the update.
- Point 2 is amended by [ADR-0123](0123-machine-start-at-login.md): the app registers a
  second LaunchAgent, the login job, which runs `osmatesd --login` once per login session and serves nothing.
- Point 2 is amended on 2026-11-03 with point 4 of
  [ADR-0093](0093-daemon-updates-restore-running-machines.md): the app registers a
  third LaunchAgent, Remote's helper `osmates-remoted`, which exits 0 at each start until Remote serves
  something.

Tests: `VirtualMachineSupervisorTests`, `keepsAMachineFromASpecFileForTheRetentionAfterItEnds`, `forgetsAMachineFromASpecFileOnceItsRetentionIsOver`, `forgetsAMachineThatRejoinedEnded`, `keepsAFailedLibraryMachineListedWithItsDetail`, `neverForgetsAMachineThatRuns`, `refusesALateReportForAForgottenMachine`, `namesTheMachineThatRunsThenTheOneThatEndedLast`, `describesALibraryMachineByItsOwnRecordOnly`, `IntegrationTests.HypervisorEngine.carriesItsOwnDeviceIDs`.
