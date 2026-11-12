---
status: proposed
date: 2026-10-28
---

# ADR-0104: A failure says what to do once, and the app, the command line and MCP render it

## Context

What a failure said before this decision:

- `ServiceError.description` was one string with what failed, what to do and, in about 15 cases, the command line's
  commands or MCP's tools by name. Other texts osmatesd and the worker wrote named commands too. The app rewrote nine
  cases to drop the command line's words and showed the rest as they were; a machine's window showed osmatesd's words
  as the command line printed them.
- A network that did not start said what to do four times: in `HostNetworkProblem`'s advice, in a line the command
  line printed after it, in a sentence MCP added and in the Start Without Network buttons of the library and the
  window.
- A job's failure was a string with `networkProblem` beside it. Anything else a client could act on was lost on the
  way. A start that did not run read "The worker could not be launched: <machine> is failed: ...", whatever failed.
- Errors about the guest's screen and the network named no machine, so a fix could not name one either.
- The command line exited 1 for every failure but an unfinished update's (75); `vm exec` and `osmates run` exit 125
  for their own ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md)). MCP answered every failure with text in
  an `isError` result.

The four failure cases:

- **Two macOS machines.** Virtualization.framework refuses a start past "the system's limit on the number of
  simultaneously running virtual machines" with `VZErrorVirtualMachineLimitExceeded` (6), and documents no number.
  macOS's license allows two more copies of macOS in virtual machines on a Mac. By public reports the framework counts
  the macOS guests of every app on the Mac and no Linux guest, and an app that keeps a stopped machine's
  `VZVirtualMachine` keeps its place. OSMates counted nothing: a third start launched a worker, failed in the
  framework and read as a launch failure. A refused start can be tried again on the same object, which starts from the
  Stopped or the Error state. A worker that keeps a stopped machine's window already lets go of its framework objects
  ([ADR-0048](0048-the-machine-window.md)); a machine still starting when its run fails ends with its worker
  ([ADR-0078](0078-network-start-and-readiness.md)).
- **Room.** The checks before a creation, a start, a clone, a snapshot, a memory save and a growth name the volume,
  what it has free and what they need ([ADR-0073](0073-guest-disk-space-and-kernel-faults.md)). A write
  that failed for room while OSMates copied an installation file or downloaded an image read as a file that could not
  be written, and the framework's `VZErrorOutOfDiskSpace` (8) was not read.
- **A wrong installation file.** osmatesd reads a handed file's size only and copies it. A Windows copy that macOS
  mounts no volume from, or that lacks one of the files Setup boots from, failed as a failure of the machine's files.
  An ISO for x64 PCs has those files, and the firmware then cannot start Setup, which failed the creation within a
  minute ([ADR-0051](0051-firmware-trust-setup-and-tpm-state.md)). An IPSW this Mac cannot run failed after its copy.
  Each creation kept the wrong copy, and its Resume used it again. The Windows media reader reads the ISO before the copy.
- **vmnet after a macOS update.** OSMates' processes are not sandboxed and need no `com.apple.vm.networking` for a
  shared network. What fails after an update is macOS's network sharing service: on macOS 27.0.x it stops answering
  while the firewall's stealth mode is off, the default, until the Mac restarts with it on (ADR-0078). vmnet's
  documented statuses add a sharing service in use (1009) and a missing authorization (1010). The worker explains a
  failure from its own process; osmatesd sees every machine's network. Virtualization.framework's NAT does not fail a
  start: its delegate hears that the attachment was disconnected. Memory saved before a macOS update may not load
  after it: the framework documents an invalid argument error "if a software update has changed the host", and says
  to start the machine instead.

What the platforms give:

- `NSAlert` shows a message, informative text and buttons, can mark a destructive action, and makes its first button
  the default. `NSAlert(error:)` and `presentError` build one from an error's recovery suggestion and options, the
  first option being the default. SwiftUI's `alert(isPresented:error:actions:message:)` takes a `LocalizedError` and
  the buttons the view gives.
- The HIG on alerts: a title that describes the situation; informative text only when it adds value; short buttons
  named by their result; Cancel to cancel; OK as the default only for an alert that informs; up to three buttons; the
  destructive style for a destructive action the person did not choose.
- MCP: unknown tools and malformed requests are protocol errors; failed calls, refused input and business errors are
  results with `isError`, which carry what a model needs to correct itself.
- sysexits(3): 65 for input data that was incorrect, 75 for a failure the caller may retry later.

## Decision

1. **One explanation.** Every failure a client shows is an `Explanation` (Domain, Codable):
   - `code`: the `ServiceError` case's name, as the audit trail already records it, or nil for an error of no case;
   - `problem`: what failed and why, as `HostText`
     ([ADR-0102](0102-guest-content-is-marked-and-bounded.md)): what the guest said stays a
     guest piece of it, which `osmates mcp` marks and the app and the command line escape and cut;
   - `suggestion`: what to do, when there is something;
   - `actions`: up to two steps OSMates can take for the reader, the likeliest first;
   - `kind`: `failed`, `temporary` (the same request can work later with nothing changed) or `wrongInput` (what
     was given is wrong: a file or image handed over, or a value of the request; the same request fails until it
     changes. Amended by ADR-0130).

   Its `text` is the problem and the suggestion, and `ServiceError.text`, which ADR-0102's surfaces mark, is its
   service error's. Its `description` is that text as logs, events, a machine's `detail` and `String(describing:)`
   show it.
   `ServiceError.explanation` is the one place that words a service error; the errors only an agent's session gets are
   worded in a file of their own, which the switch calls. A cause in the Domain words its own part:
   `HostNetworkProblem`, `MacOSWait`, `WindowsMediaProblem`, `RestoreImageProblem`. An adapter throws a Domain cause
   (`WindowsMediaProblem`, `RestoreImageProblem`, `StartFailure`) or a port's error (`VolumeFilled`,
   `DiskImageFileNeeded`), never a `ServiceError` or an error of its own type, so that the library and the supervisor
   word it with the creation or the machine it was for.
2. **Words, then actions.** A problem or a suggestion names no command, flag, tool or argument of OSMates; running one
   is an action. Commands of the Mac or the guest are content and stay. Errors that only an agent's session gets
   (approvals, leases, the person's control, permissions) keep their tool names: they have one surface. Reasons OSMates
   composes from what it saw, as a program the guest no longer holds, are not reworded; ADR-0102's cases whose reason
   may be the agent's keep it a guest piece whoever wrote it, and the rule reads only OSMates' pieces.
3. **Actions.** `RecoveryAction` lists what OSMates can do for the reader: start a machine, optionally without its
   network or once a macOS machine stops; start it from its disk with its saved memory discarded; shut it down; resume
   a creation, with another file when it needs one; delete it; sign in, saying that the screen is locked when the
   guest said so, which a macOS guest cannot tell by itself; set a password; use a new host key; take a snapshot
   without memory; copy a workspace in; list images; open a page OSMates links to (Microsoft's Arm64 download page).
   Each has a `purpose`, a phrase the command line and MCP share. Starting from the disk and deleting are destructive.
   An action that needs a machine is offered only when the error names it: errors about the guest's screen and the
   network carry the machine's name, which osmatesd fills in for every answer of a machine's worker.
4. **The app.** `RecoverableFailure` (Presentation) is a `LocalizedError` whose title says what failed, as the
   library's titles do ("mac3 could not start"), and whose recovery suggestion is the explanation. Its alert has OK
   first, as the default, and then a button per action the window performs; an action is never the default, so Return
   only dismisses, as the window's network alert already had it. A destructive action has the destructive style and
   asks again in an alert with no default button. The library uses SwiftUI's alert; a machine's window builds its
   `NSAlert` from the same value. The library performs starts, a start from the disk, resume, delete, a new host key and
   the download page; a machine's window performs starts and a start from the disk; other windows show the words. A
   failed machine's detail shows its explanation with its actions as buttons, and an interrupted creation shows the
   download page beside its Resume and Delete.
5. **The command line.** It prints `osmates: <problem>`, with the guest's words escaped and cut, then the suggestion,
   then a line per action, `To <purpose>: <command>`, with `<placeholders>` for what the reader supplies. It exits 75
   for `temporary`, 65 for `wrongInput` and 1 otherwise; `vm exec` and `osmates run` print the same lines and keep 125.
   `vm info` prints a failed machine's action lines too. The line it added after a network failure goes.
6. **MCP.** A failure is an `isError` result: the problem, the suggestion and a sentence per action,
   "To <purpose>, call <tool> with <arguments>.", which says what a destructive one discards, or "Ask the person to
   <purpose>." for an action no tool takes. Its structured content adds `error` with `message`, the problem and the
   suggestion, `code`, `kind` and `actions`, each with its `calls`, the arguments the agent must supply as `needs`, and
   `destructive`: a client that shows its model only the structured content still reads the words. The guest's words
   are inline marks in both forms, and each form stays within an error's 4,000 characters (ADR-0102). `vm_info` of a
   failed or suspended machine adds the action sentences and carries its failure as `failure` in the same form. The
   sentence it added after a network failure goes. JSON-RPC errors stay for unknown tools and malformed calls.
7. **macOS places.** osmatesd counts its macOS machines that hold one of Virtualization.framework's two places: from
   the launch of their worker until it reports the machine stopped, failed or suspended, and until the worker of one
   that could not be stopped has exited; paused ones, installations and set-ups, throwaway runs and machines in
   workers of another build. A waiting start, a stopped machine's window and a suspended machine hold none. Linux
   machines and the engine's machines do not count.
8. **Refuse or wait.** A start that would be the third is refused once its own refusals and its room check pass and
   before anything is saved or launched, with the names of the two that run, unless it asks to wait:
   - the person is refused, with Wait to Start in the app and `osmates vm start <machine> --queue`;
   - an agent waits: `vm_start` and `vm_run` take `queue`, true unless set to false;
   - a creation always waits, with the step "Waiting for a macOS machine to stop";
   - `osmates run --queue` waits; a machine from a spec file is refused and cannot wait, and so is a revert of a
     stopped machine to a snapshot with memory.
9. **The queue.** First in, first out, in osmatesd. A waiting machine reads `starting`, with `macOSWait` (the
   machines it waits for and its place), and has no worker; its job reports the wait as its progress, and its time to
   start counts from its launch. The library shows Waiting to Start with Cancel Start, and so does a machine's window.
   When a counted machine's place frees, the first waiting start runs its whole start again, with its refusals, room
   check and first-start snapshot
   ([ADR-0094](0094-snapshots-before-machine-version-changes.md)); one refused then fails with its own
   explanation and the next is tried. A stop, a delete, a cancel of its job or Cancel Start takes it out of the queue.
   A start of a machine already waiting joins its wait. A revert and a start from the disk after memory that did not
   load start their machine again in its own place. When an update's drain begins, the queue hands nothing on and its
   starts end, their jobs failing as for an update; a waiting creation is interrupted. The queue is not kept across a
   restart of osmatesd. A window that opens after a wait opens as one the person did not ask for now
   ([ADR-0074](0074-input-lifetime-and-background-windows.md)).
10. **The framework's refusal.** A start, a restore, an installation or a set-up boot that the framework refuses with
    `VZErrorVirtualMachineLimitExceeded` is tried again every 2 seconds, 5 times, which covers a machine whose
    framework process has not ended yet. A start and a set-up boot are tried again on the same machine object, which
    starts from the Stopped or the Error state; a restore on the same object too, whose state a failed restore leaves
    unchanged; an installation with a new machine and a new installer. Then the worker reports the refusal. A waiting
    start goes back to the head of the queue while one of osmatesd's machines holds a place, and is handed on once one
    of those lets go. So does a waiting creation's installation or set-up boot: its worker ends while it keeps its
    place, then it goes back to the head, and the creation shows "Waiting for a macOS machine to stop" again. With
    none of osmatesd's machines holding a place, and for a start or a creation that did not wait, osmatesd says which
    of its machines run and that another app, or OSMates in another user's session, runs macOS machines. It does not
    wait behind those.
11. **Room.** `insufficientSpace` keeps its numbers, worded as the shortfall and "Free <bytes> on <volume>, then try
    again.". A copy, a download or an unpack that fails with `ENOSPC`, `EDQUOT` or `NSFileWriteOutOfSpaceError`, and the
    framework's `VZErrorOutOfDiskSpace`, become `volumeFilled` with the volume and what was being written, and the
    action to resume a creation. A request refused while its machine is paused is `temporary`; paused for room, it
    says the machine continues by itself once the volume has room. A Debug osmatesd reads the room a start, a clone
    and a snapshot keep from its defaults key `TestRoomToRun` for integration checks; a release build has no such key.
    A handed file's copy stops at the first write that fails: its copyfile(3) callback answers `COPYFILE_ERR` with
    `COPYFILE_QUIT` and keeps the write's errno, since `COPYFILE_CONTINUE` writes the same bytes again, forever on a
    full volume. A copy that does not finish, failed or cancelled, removes what it wrote, so a resume's room check
    counts none of it.
12. **Installation files.** OSMates words what fails today and adds no check: a copy macOS mounts no volume from, a
    copy without a file Setup boots from, a Setup the firmware cannot start (as with an ISO for x64 PCs), and an IPSW
    the framework refuses (10004, 10005, 10006) or this Mac cannot run. Each is `wrongInput`, names the file and what
    to get, and for Windows has the action that opens Microsoft's Arm64 download page. A firmware that says nothing
    within its minute stays an installation failure, and the creation keeps its copy. The Windows media reader reads the ISO before the
    copy and adds its reasons to the same type.
13. **The network.** `HostNetworkProblem` words its explanation: the step and the cause, the firewall's lines, the
    Mac's route and, new, a change of macOS since a machine last had its network ("macOS changed from 27.0 (26A428)
    to 27.0.1 (26A434) since a machine last had its network."). osmatesd keeps the version and build of the last run
    whose guest network connected, in its defaults as `LastNetworkedSystem`, and adds the change itself to what it
    and the workers explain. Suggestions by cause: stealth mode and a restart for a service that does not answer, as
    ADR-0078 decision 5 says; for 1009, turn off Internet Sharing in System Settings > General > Sharing; for 1010
    and 1005, what vmnet said and a restart of the Mac; for 1002, free memory. A library machine's action is a start
    without its network. An attachment that Virtualization.framework disconnects within 15 seconds of a start is a
    `lost` network with the host's explanation and the cause `disconnected`.
14. **Saved memory after a macOS update.** Memory that does not load names the build it was saved on and this Mac's
    when they differ, and its action is a start from the disk; when they match, a start again comes first. Only a
    Virtualization.framework machine's names the framework as the cause. The machine stays suspended until then.
    Suspensions and snapshots with memory record the Mac's macOS as its version and build, "27.0.1 (26A434)", as the
    explanation shows them.
15. **A refused file waits for another.** Its copy and the staged machine go; the creation keeps its name, its
    settings and its password, and needs a file, which Resume takes. The job fails with the explanation. A resume
    without another file fails with the same refusal, which the creation keeps with its download page: the same file
    would be refused again.
16. **Carried as values.** A machine's status carries `failure`, an explanation, and `macOSWait`; a worker's report
    carries `startFailure`: a network problem, the framework's limit, no room or a refused restore image; a job's and
    a creation's failure is an explanation. `networkProblem` goes from the status, the report and the job.
17. **Audit.** A job's end keeps its failure's code for every kind, and its text only for kinds whose requests carry
    no secret.

## Consequences

- A failure's words exist once; each surface adds only how it runs the actions.
- A script reads from the exit status whether to try again (75) or to hand over another file (65).
- A third macOS machine says which two run; agents and creations wait their turn; the person chooses.
- A wrong installation file leaves its creation waiting for the right one, with the page to get it.
- A network that fails after a macOS update says that macOS changed.
- Agents see which actions discard something and are told to run those only when the person asked.
- `vm_start`'s and `vm_run`'s schemas gain `queue`, and error results gain structured content.
- A start refused because another app runs macOS machines takes up to 10 seconds longer to fail.
- Whether two places are available, and how long a stopped machine's place takes to free, needs measurement with
  two macOS guests at once. Until then the queue is proven by unit tests and the framework's count stays as public
  reports have it.

## Alternatives

- A closed list of error codes: the case's name already is one, and the trail records it.
- Waiting by default for the person: a machine that starts minutes later surprises; the person chooses to wait.
- Counting other apps' macOS machines: no API tells. Waiting behind them: nothing tells when they stop.
- `presentError` and `NSAlert(error:)`: their first option is the default and they have no destructive style.
- Buttons that open a System Settings pane or restart the Mac: URLs of panes are not documented, and a restart needs
  Apple events to loginwindow and the person's consent to them. The suggestion names the path instead.
- Reading the ISO's UDF and WIM in this change: the Windows media reader does it before the copy.
- Ending a creation whose file is refused: the person would lose its name, settings and password.
- Keeping the queue across a restart of osmatesd: jobs are not kept either ([ADR-0031](0031-long-operations-run-as-jobs.md)).
- A serialized JSON copy of `error` in the result's text: the text already says every step.
- A field of the guest's words beside the problem: `HostText` keeps them apart already, where the sentence puts them,
  and ADR-0102's surfaces mark it.
- Localizing osmatesd's words now: later localization can use the code and the typed causes.

## Amendments

- the consequence of [ADR-0017](0017-macos-machines.md) on two macOS machines: a third is refused with why, or
  waits (points 7 to 10).

- [ADR-0031](0031-long-operations-run-as-jobs.md): a job's failure is an explanation, and a start job may wait for a macOS machine to
  stop.

- decision 2 of [ADR-0036](0036-mcp-surface.md): an error result's structured content carries `error`, and
  `vm_start` and `vm_run` take `queue`.

- [ADR-0047](0047-library-window-and-machine-creator.md): the library's alerts render explanations with their
  actions, a creation's failure is an explanation, and a creation whose installation file is refused discards
  its copy and waits for another file (point 15).

- [ADR-0048](0048-the-machine-window.md): the window's alerts offer the explanation's actions, OK staying the
  default, and a start that waits shows Cancel Start.

- point 3 of [ADR-0051](0051-firmware-trust-setup-and-tpm-state.md): a Setup the firmware cannot start is a
  wrong installation file.

- [ADR-0064](0064-hypervisor-memory-and-suspend.md): saved memory that does not load says so, with the builds,
  and offers a start from the disk; a suspension and a snapshot with memory record the Mac's macOS as "27.0.1
  (26A434)".

- [ADR-0073](0073-guest-disk-space-and-kernel-faults.md): room is worded as what to free, a write
  that fills the volume says so, and a refusal while a machine is paused for room can work later.

- decisions 5, 7, 8 and 10 of [ADR-0078](0078-network-start-and-readiness.md): a `HostNetworkProblem`'s text
  no longer says to start without a network, which is its action; the status, the worker's report and the job
  carry an explanation where they carried `networkProblem`; osmatesd adds a change of macOS since a machine
  last had its network; an attachment Virtualization.framework disconnects at a start names the host's cause.

- point 15 of [ADR-0093](0093-daemon-updates-restore-running-machines.md): exit status
  75 means the same command can work later, an unfinished update being one case.

- point 3 of [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): a job's end
  keeps its failure's case for every kind.

- points 4 and 5 of [ADR-0102](0102-guest-content-is-marked-and-bounded.md):
  `ServiceError.text` is its explanation's text, so each case is worded once, in `ServiceError.explanation`,
  and the cases that quote the guest keep its words as guest pieces of the problem; an error result's
  structured content carries the same sentence, marked inline, as `error.message`.

- [ADR-0106](0106-first-launch-setup-and-machine-creation.md) adds the action
  `openLoginItems`, which only the app performs, and the background service's problems as explanations.

- Amended by [ADR-0108](0108-input-coordinates-reference-display-frames.md): `RecoveryAction` gains
  `captureScreen`, `wrongInput` covers a frame the display has left, and an `input_actions` step that fails
  mid-call renders its explanation with the actions not executed after it.

- Point 4 is amended by
  [ADR-0110](0110-daemon-decides-app-delivers-notifications.md): a notification
  renders an explanation with the nondestructive actions the library performs only.

- Point 12 is amended by
  [ADR-0115](0115-windows-installation-media-and-regional-settings.md):
  The Windows media reader's reasons join `WindowsMediaProblem`, and a refusal before the copy names no
  creation.

- Amended by [ADR-0117](0117-imported-windows-machines-keep-system-uuid.md): `ImportProblem` has
  one explanation per reason, and `InstallationFileKind.machine` names another app's machine for a resume.

- Points 1 and 16 are amended by
  [ADR-0125](0125-macos-creation-applies-regional-settings.md):
  `notTypeable` gains macOS's refusals, and a request's language, region, keyboard and time zone problems are
  explanations.

- Points 1, 5 and 6 are amended by
  [ADR-0130](0130-api-versioning-and-published-json-schemas.md): with `--json` a
  failure's last line on standard error is its error object, a refusal found while a command runs is
  `wrongInput`, a machine request's value among it, and every `isError` result carries `error`.

- Points 1 and 16 are amended by
  [ADR-0132](0132-macos-hardware-compatibility-and-icloud-identity.md):
  `hardwareModelUnsupported` joins the service errors and the worker's start failures, worded with the Mac's
  macOS at the installation and now.

- [ADR-0104](0104-shared-errors-and-recovery-actions.md): Point 11 is amended
  (2026-11-01): a handed file's copy stops at its first failed write and removes what it wrote.

- Point 2 is amended by [ADR-0143](0143-agent-commands-share-mcp-sessions.md):
  the tool names an agent's errors keep run as `osmates agent call <tool>` on the command line.

- Amended by
  [ADR-0147](0147-importing-machines-and-exporting-disks.md)
  on 2026-11-03: `ImportProblem` gains `nothingStarts`, `x86System`, `severalSystemDisks`,
  `linuxBootEntryOnly`, `macOSFilesMissing` and `hardwareModelUnsupported`, and an unsupported disk's
  suggestion follows its detail; `ServiceError.exportRefused` and `SpacePurpose.export` are new, and
  `guestAgentNeverAnswered` says whether the machine was imported.

- Points 3 and 7 to 10 and 16 are amended by [ADR-0164](0164-free-pro-and-team-editions.md): the line holds every start, with the edition's places beside the
  framework's two: a machine of any system holds one of the edition's places as point 7 counts a macOS machine's,
  and while the edition has a limit a start past it is refused with `editionMachineLimit`, `temporary`, or waits as
  point 8 has it. A macOS start past the framework hears of the framework first. The line hands on the first entry
  every limit it needs has room for, and a refusal of the framework holds back macOS entries only. `macOSWait`
  becomes `startWait` with its `limit`, and a creation waits with `waitingForMachine` for the edition's place.
  `RecoveryAction` gains `accountSettings` and `OSMatesLink` gains `plans`; a start once a machine stops is
  purposed so.
- Amended by [ADR-0165](0165-linux-creation-sets-locale-time-zone-and-keyboard.md) on 2026-11-10: `notTypeable`
  gains a Linux guest's layout, marked as the guest's, and a Linux machine's layouts when its agent does not answer;
  the request's Linux locale problems are explanations.

- Point 16 is amended by [ADR-0169](0169-api-shapes-before-version-one.md) on 2026-11-10: in the API's JSON, a status's
  `failure` and every other explanation an output holds is the surface's error object, and `vm_info` carries none beside
  its status.
- [ADR-0172](0172-firmware-updates-between-bitlocker-suspend-and-resume.md) (2026-11-10) adds the actions `updateFirmwareWithoutAgent` and `revert`, which names its
  snapshot by its id.
- [ADR-0180](0180-app-intents-for-library-machines.md) (2026-11-11): Shortcuts is a fourth surface. An explanation is
  the action's error with each guest piece left out, and the actions an intent performs that discard nothing are its
  choices.

Tests: `ExplanationTextTests`, `ServiceWordsScanTests`, `ExplanationTests`, `ServiceErrorTextTests`, `MacOSSlotsTests`, `HostNetworkProblemTests`, `WindowsMediaTests`, `RestoreImageProblemTests`, `StartLineTests`, `VirtualMachineSupervisorMacOSQueueTests`, `SupervisorNetworkExplanationTests`, `SuspensionNotRestoredTests`, `JobQueueExplanationTests`, `DisposableRunQueueTests`, `VirtualizationRefusalTests`, `DiscImageErrorTests`, `CommandLineRecoveryTests`, `RecoveryReferenceTests`, `MCPRecoveryTests`, `MCPRecoveryTests.aFailureThatQuotesTheGuestIsMarkedInBothForms`, `MachineInfoRecoveryTests`, `SurfaceParityTests`, `MachineWindowModelQueueTests`, `DefaultsHostSystemHistoryTests`, `AuditDetailTests.keepsAJobsFailureCodeForEveryKind`, `VirtualMachineSupervisorTests`, `DiskImageFileTests`, `FileMachineStoreTests.AttachedVolumes.aHandedCopyOntoAFullVolumeStopsAndLeavesNothing`, `VirtualMachineRunnerNetworkTests`, `ImageUnpackerTests`, `LibraryModelTests`, `MachineWindowModelTests`, `CreatorUITests.testAWrongWindowsISOSaysWhatToDo`, `LibraryUITests.testAThirdMacOSMachineWaitsForOneToStop`, `IntegrationTests.Library.refusesWrongWindowsMedia`, `IntegrationTests.Library.refusesX64WindowsMedia`, `IntegrationTests.HostStorage.aCopyThatRunsOutOfRoomSaysSo`, `IntegrationTests.MacOSQueue.queuesAThirdMacOSMachine`, `IntegrationTests.NetworkStart.failsWithTheHostsReasonWhenVmnetRefuses`, `aLockedScreenReachesTheCallerWithTheMachinesName`, `aWindowsFileThatCannotBootSetupWaitsForAnother`, `aResumeOfARefusedFileNeedsAnotherAndCopiesIt`, `aResumeWithoutAnotherFileSaysTheRefusalAgainAndKeepsIt`, `aCopyThatFillsTheVolumeSaysSoAndResumesWithTheFile`, `aDownloadThatFillsTheVolumeSaysSoAndResumes`, `anIPSWThisMacCannotRunWaitsForAnother`, `failsAWindowsCreationWhoseFirmwareCannotLoadSetup`, `aRefusalWhilePausedForRoomSaysTheMachineContinuesByItself`, `aSetUpBootTheFrameworkRefusesFailsWithItsCause`, `aRevertOfARunningMacOSMachineRelaunchesItAlthoughAStartWaits`, `aHandedCopyThatFillsItsVolumeNamesIt`, `aHandedCopyStopsAtTheFirstFailedWrite`, `aCancelledHandedCopyLeavesNothing`, `aCancelAsTheCopyEndsLeavesNothing`, `aStartTheEngineRefusedReportsWhy`, `anAttachmentDisconnectedAtTheStartNamesTheHostsCause`, `theParentTellsAFullVolumeFromTheChildsLine`, `tellsAFullVolumeFromOtherWriteFailures`, `aRefusedThirdMacOSMachineOffersWaitToStartAndWaitsThen`, `aStartFromTheDiskDiscardsTheMemoryThenStarts`, `resumingACreationThatNeedsAFileAsksItsDetailForOneAndDeleteRemovesIt`, `eachFailureOffersWhatTheLibraryDoes`, `aStartFromTheWindowRefusedForTheLimitOffersWaitToStart`, `MacOSQueueTests`.
