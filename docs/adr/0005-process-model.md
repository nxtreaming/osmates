# ADR-0005: UI app, supervising LaunchAgent and one worker app per VM

- Status: accepted. Verified by spikes S2 and S3 (`docs/spikes`). Shared networks are narrowed by ADR-0008. Point 3
  is amended by [ADR-0048](0048-the-machine-window.md): a worker may keep its window after its machine stops. Point 2 is
  amended by [ADR-0063](0063-a-creations-worker-ends-with-its-creation.md): the supervisor ends a creation's worker with
  its creation. Roadmap FX-02 adds to point 2, in place, that the supervisor forgets the record of a machine started
  from a spec file an hour after it ends; evidence: `VirtualMachineSupervisorTests`
  (`keepsAMachineFromASpecFileForTheRetentionAfterItEnds`, `forgetsAMachineFromASpecFileOnceItsRetentionIsOver`,
  `forgetsAMachineThatRejoinedEnded`, `keepsAFailedLibraryMachineListedWithItsDetail`, `neverForgetsAMachineThatRuns`,
  `refusesALateReportForAForgottenMachine`, `namesTheMachineThatRunsThenTheOneThatEndedLast`,
  `describesALibraryMachineByItsOwnRecordOnly`), and on 2026-10-22 `vm list`, `vm info` and `vm events` naming two
  stopped `uefi-ids` machines after `IntegrationTests.HypervisorEngine.carriesItsOwnDeviceIDs`. Point 3 is amended by
  part 3 of [ADR-0064](0064-hypervisor-memory-and-suspend.md): a worker asked to quit suspends its machine, and the
  supervisor stops a machine through the worker's session.
  Point 2 is amended by [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md): an
  `osmatesd` whose bundle was replaced launches no worker, and exits once nothing it runs holds the update.
  Point 2 is amended by [ADR-0123](0123-a-machine-can-start-when-the-person-logs-in.md): the app registers a second
  LaunchAgent, the login job, which runs `osmatesd --login` once per login session and serves nothing.
  Point 2 is amended on 2026-11-03 with point 4 of
  [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md) (roadmap RL-18, its part 0):
  the app registers a third LaunchAgent, Remote's helper `osmates-remoted`, which exits 0 at each start until Remote
  serves something.
- Date: 2026-10-06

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
     jobs are kept ([ADR-0031](0031-jobs.md) point 9), and lists and describes it until then, the one that runs
     first and else the one that ended last when names repeat; a library machine is listed from its bundle and
     described from its own record, never from another machine's of its name, and its record lasts until its next
     start or its deletion (roadmap FX-02).
3. `OSMatesWorker.app` sits in `OSMates.app/Contents/Helpers` and is launched once per machine with
   `NSWorkspace.OpenConfiguration.createsNewApplicationInstance` and `--machine <identifier>`. It runs
   `VirtualMachineRunner`: check in, build and start the machine, report its states, shut it down when asked.
4. `osmates`, the command-line tool, and the app are clients of the supervisor through
   `VirtualMachineService`.
5. Nothing runs as root and there is no privileged helper.

## Consequences

Quitting or crashing the UI or one worker leaves every other VM running (spike S2). All clients go through
the supervisor, which is the natural place for policy and audit. Every message between processes crosses XPC
and is defined in `OSMatesContracts` (ADR-0007). The supervisor keeps its state in memory for now; surviving its
own restart is spike S3b.
