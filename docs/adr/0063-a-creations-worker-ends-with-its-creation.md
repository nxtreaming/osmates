# ADR-0063: A creation's worker ends with its creation

- Status: accepted. Roadmap FX-27. Amends point 2 of [ADR-0005](0005-process-model.md): the supervisor ends a
  creation's worker. Amends points 1 and 2 of [ADR-0010](0010-workers-rejoin-a-restarted-daemon.md) for installations.
  Amends point 2 of [ADR-0017](0017-macos-machines.md) and point 4 of [ADR-0024](0024-windows-machines.md): the bundle
  joins the library once the install worker has exited. Amends points 14 and 15 of
  [ADR-0047](0047-library-window-and-machine-creator.md) and point 16 of [ADR-0048](0048-the-machine-window.md).
  Extends point 5 of [ADR-0053](0053-disk-image-copies-take-the-clone-work.md) to creations, and
  [ADR-0014](0014-machine-bundles.md) with `worker.lock` in a staging bundle. Amends points 3 and 4 of
  [ADR-0060](0060-stops-wait-for-windows-servicing.md): a creation's end turns its machine off at once through the
  forced stop's power-off and force-quit, and the deletion of an installing creation no longer stops as `vm stop` does.
  Amends its point 7: an installation's worker does not wait for a late read of a restart loop's stop code. Its
  consequence that a stop of a creation's machine, Shut Down or Force Stop in its window, or a Force Quit of its worker
  still counts as Setup done is amended by [ADR-0072](0072-guest-side-faults.md): such a stop fails the creation.
  Amended by [ADR-0080](0080-a-new-macos-machine-installs-its-guest-agent-in-its-creation.md): the worker of a macOS
  creation's set-up boot is the creation's, holds its lock and is taken back like an install worker.
  Point 2 is amended by [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md): the worker
  of a running library machine holds `worker.lock` too, and an installation's worker that meets a daemon of another
  build ends as when no daemon takes it back.
  Points 1 and 7 are amended by [ADR-0136](0136-a-desktop-machine-is-debian-with-xfce-set-up-in-its-creation.md): a
  desktop creation has an install worker without a window, and a restarted daemon takes it back with its own step,
  console check, limit and outcome.
- Date: 2026-10-19
- Evidence: `VirtualMachineSupervisorTests` (the install worker's tests, in
  `VirtualMachineSupervisorInstallWorkerTests.swift`, `cancellingAnInstallKillsAWorkerThatOutlastsItsForceQuit` among
  them, and the creation tests it changed), `VirtualMachineRunnerTests`
  (an installation's, in `VirtualMachineRunnerInstallationTests.swift`), `JobQueueCreationTests`,
  `FileBundleLockTests`, `FileMachineStoreTests.commitRemovesTheStagedIPSWAndTheRecord`,
  `WorkspaceWorkerLauncherTests`, `StopPolicyTests`, `MachineWindowModelTests`, `CreationProgressTests`,
  `LibraryModelTests`, `MessageEnvelopeTests`, ADR-0060's `powerOffStopsTheMachineWithoutAskingTheGuest`,
  `powerOffEndsAWait`, `aWorkerThatDoesNotAnswerIsForceQuit`, `aForceQuitWorkerThatOutlastsItsBoundIsKilled` and
  `deletingAnInstallingCreationPowersItOffAtOnce`, which the forced stop and a creation's end share;
  `IntegrationTests.Library` (`anInstallWorkerRejoinsARestartedDaemonAndEndsBeforeTheDeleteReturns`,
  `cancellingAnInstallEndsItsWorker`, `anInstallWorkerEndsWhenNoDaemonTakesItBack`,
  `aRestartedDaemonForceQuitsAnInstallWorkerThatDoesNotRejoin`), the `install` step of `IntegrationTests.Windows` and
  `IntegrationTests.MacOS`, which find no worker of the machine once `vm create` returns.

## Context

What QA-08's verification found on 2026-10-14:

- After `make windows-base`, the base's install worker still ran 3 hours and 20 minutes later, idle, with no file
  open. Setup shuts the machine down at the end, which is a stop from the guest, and the window stayed with Start:
  osmatesd described a creation's machine as one from a spec file, since the library has no configuration for it yet,
  and the window keeps its first answer. Such a window ends when another worker runs the machine or the machine is
  deleted. Nothing starts a base, so nothing ended it, and its Start would have run the install spec, whose files had
  moved into the library.
- After an ISO run whose `vm create` the test cut at 3600 seconds, the creation's worker ran its guest at 126 percent
  CPU with the deleted staging bundle's disk, ISO and answer disc open. The teardown deleted the creation; the delete
  cancelled its task, which asked the worker to quit, forgot it and moved the staging bundle into the trash at once.
  The worker was still in its shutdown's 30 seconds for a guest that ignored the power button when it was ended with
  SIGTERM.
- WE-04's verification had seen a creation's delete return before its worker exited, and the disk's space come back
  about 20 seconds later.

What the code did:

- Nothing waited for a creation's worker to exit, whether the creation was done, failed, cancelled or deleted.
  `NSRunningApplication.terminate()` returns before the app exits, and a worker can take its shutdown's grace or not
  end at all.
- A restarted daemon adopted any worker that rejoined: a deleted creation's became a machine from a spec file, and a
  failed creation's was adopted as an installation again. One that did not rejoin it could not see: no documented API
  gives another process's arguments.
- A worker rejoined only while it had a running machine, so a macOS installation never rejoined a restarted daemon,
  which called it interrupted while it went on installing. Any other worker retried for as long as its machine ran,
  also when no daemon could come back: unregistering the LaunchAgent kills the daemon, and launchd no longer starts it.
- A worker that died before it checked in was never reaped, so its creation waited out its timeout.

## Decision

1. **The worker knows it installs.** `MachineAssignment.installation` is set for the worker a creation starts, kept in
   osmatesd's record and in every assignment osmatesd returns, which one helper builds from the record, and the
   worker keeps the one of its first assignment and sends it back when it rejoins. An installation's window offers no
   Start and never stays after its machine stops: the worker quits.
2. **The worker holds its bundle.** Before it builds the machine or starts the macOS installer, an installation's
   worker opens `<staging bundle>/worker.lock` with `O_EXLOCK` and writes its process identifier into it. The kernel
   drops the lock when the process exits, also in a crash or a force-quit, so a held lock names a live worker that
   still has the creation's files. A lock another process holds fails the run. On a volume without advisory locks
   the worker logs it and runs without one.
3. **osmatesd ends it.** Every end of a creation, done, failed, cancelled or deleted, ends its worker first, and so do
   a resume before it restages and a restarted daemon at the end of its rejoin grace. If the machine runs, osmatesd
   asks the worker to turn it off with the request of a forced stop (`MachineControl.powerOff`,
   [ADR-0060](0060-stops-wait-for-windows-servicing.md)) and gives it 5 seconds. It then waits until 10 seconds after
   the machine's stop for the process to exit, and force-quits it then as a forced stop does:
   `NSRunningApplication.forceTerminate()` once the bundle identifier is the worker's, whose SIGTERM the worker answers
   by turning its machine off within 10 seconds, and SIGKILL when it still runs 15 seconds later. A
   worker launched and not checked in, and one that did not answer the power-off or could not carry it out, are
   force-quit at once. Any other process that holds the bundle's lock is force-quit too. A force-quit that acted is in
   the machine's events. Meanwhile a cancelled, deleted or failed creation shows Stopping the installation with its
   Cancel disabled, a done one stays at Finishing, and a check-in or rejoin for either is refused.
4. **Then the outcome.** Only after the exit does the machine join the library, the failure get recorded, or the
   staging bundle go to the trash, so `vm create`, its job, a cancel and `vm delete` return with no worker left, and
   the trash frees the files. Meanwhile Resume is refused, and a cancel or a delete that comes still discards the
   creation, also one that had finished or failed.
5. **No grace.** A creation that is cancelled, deleted or fails is turned off at once, without the guest: its disk is
   discarded, or a resume installs again on new disks. ADR-0060's wait for a Windows that services its shutdown is a
   `vm stop`'s, so it does not hold a creation's end, and the power-off ends such a wait. A machine not started yet
   never starts, and one that is starting, which Virtualization does not stop, is stopped once it has started. An
   installation's worker whose machine a restart loop turned off does not wait up to 3 minutes for a late read of the
   stop code, which would outlast the 10 seconds its creation's end gives it, and the loop's detail then says only
   "Its screen was not read in time."
6. **Launches are known.** `WorkerLauncher.launch` returns the worker's process identifier, from the
   `NSRunningApplication` that `NSWorkspace` returns. A worker that exits before it checks in fails its creation at
   once, with that reason. A check-in or rejoin with a process identifier below 1 is refused.
7. **A restarted daemon takes back only live installations.** It adopts an installation that rejoins when its
   creation is recorded, has not failed, is in its install phase, is not being deleted or ended, no resume or other
   worker installs it and its bundle's lock holder, if known, is that worker; it checks again after it reads the
   creation. Otherwise it refuses with `installationEnded`, and the worker turns its machine off and quits. The
   record's own worker reconnecting to the same daemon goes on. A macOS installation rejoins too, while its installer
   runs. At the end of its 60-second grace the daemon force-quits any worker that still holds the bundle of an
   installing creation it did not take back, failed ones included; a delete and a resume do the same first. A machine
   that rejoins is adopted as before.
8. **No daemon, no installation.** From its check-in on, an installation's worker that no daemon takes back within 60
   seconds, counted on the suspending clock from its first failed attempt, turns its machine off, or never starts it,
   and quits. The next daemon calls the creation interrupted after its own 60 seconds, for Resume or Delete, as after
   a Mac restart. A machine's worker still retries for as long as its machine runs. An installation that ends this
   way, or on a refused rejoin, sends osmatesd nothing more and rejoins no more: a report carries only the machine's
   identifier, which another worker may install by then, so the window and the log keep the reason.
9. **A macOS installation ends with its process.** The runner stops waiting for `VZMacOSInstaller` and the worker
   quits, which ends the framework's VM with it. The installer's progress is not cancelled: Virtualization raises an
   exception when it is cancelled before the installation starts. osmatesd still refuses `vm stop --force` of a macOS
   installation ([ADR-0060](0060-stops-wait-for-windows-servicing.md)), so only its creation's end sends it the
   power-off.

Not chosen:

- A sweep of running worker instances by their arguments when the daemon starts: `NSRunningApplication` has none, and
  `KERN_PROCARGS2` is not in sysctl(3). The bundle's lock names its holder instead.
- `fcntl` record locks, whose holder the kernel reports: a process loses them when it closes any descriptor of the
  file.
- Watching each worker's XPC session in the listener: a session also ends with the daemon, and the exit is what frees
  the files.
- Ending an installation whenever its session ends, or when a report meets no record: a daemon that crashes and comes
  back would cost every installation in progress, and a report can reach a restarted daemon before the rejoin does.
- Keeping the window after Setup with a Start for the new library machine, or an alert when no daemon takes the
  worker back: the worker would outlive its creation, as the base's did with no one at its window.
- SIGKILL in place of the force-quit: the worker answers the force-quit's SIGTERM by turning its machine off as a
  forced stop does, which writes the disks ([ADR-0060](0060-stops-wait-for-windows-servicing.md)). SIGKILL comes only
  past that handler's bound, and like the force-quit only to a process whose bundle identifier is the worker's, since
  the identifier may name another process by then.
- A request of its own for a creation's end: it would turn the machine off as a forced stop does, so the two share one.

## Consequences

- A creation's worker is gone when `vm create`, its job, a Control-C or `vm delete` of the creation returns: about a
  second when the worker answers, about 20 at most when it does not, also for a stopped process, and 25 when it turned
  its machine off but neither exits nor ends on its SIGTERM. Its files go through the trash after that. For a macOS
  creation, Virtualization's VM service can keep the staged disk open for about 2 seconds after the worker exits, and
  those blocks then come back when that service ends rather than at the trash's pace.
- After `make windows-base`, and after a person's creation in the app, the install window closes when Setup shuts the
  machine down; the library shows the new machine, and its Start opens a new window.
- A daemon restart still lets an installation go on. A deleted, failed or restaged creation's worker ends instead of
  being adopted, and one that hangs is force-quit at the end of the restarted daemon's grace and killed 15 seconds
  later when its SIGTERM handler cannot end it.
- An installation ends with a daemon that stays away 60 seconds, as when the LaunchAgent is unregistered during it;
  Resume installs it again.
- The lock's identifier is the worker's own word: a worker could name another worker instance, which the bundle check
  lets through. It gains nothing it lacks, since a worker can already stop any machine over its session.
- On a volume without advisory locks the worker runs without the lock, and a hung worker there is not found.
- A worker that dies before it checks in now fails a library machine's start too, with the same reason.
- A `vm stop` or `vm stop --force` of a creation's machine, Shut Down or Force Stop in its window, or a Force Quit of
  its worker still counts as Setup done (roadmap FX-11).
- `vm stop --force` reports `stopped` with "osmatesd turned the machine off.", the text of a creation's end.
- An install worker that osmatesd ends, refuses or force-quits adds no restart to ADR-0060's count, which lives in the
  worker and counts the engine's restarts; a resume's worker counts from none.
