import Foundation
import OSMatesDomain

// Codable because it crosses process boundaries.
public enum ServiceError: Error, Codable, Hashable, Sendable {
    case invalidSpecification(String)
    case alreadyRunning(VirtualMachineID)
    case unknownMachine(VirtualMachineID)
    case workerNotReady(VirtualMachineID)
    // The guest is held, for the reason given, and answers nothing until it resumes.
    case machinePaused(VirtualMachineID, String)
    // Resume lifts only the person's pause; the host holds the guest for the reason given (ADR-0048).
    case notPausedByPerson(VirtualMachineID, String)
    case notPaused(VirtualMachineID)
    // Its memory is saved in its bundle: a start resumes it, a stop that discards the memory turns it off (ADR-0064).
    case machineSuspended(String)
    // Why the machine cannot save its memory and turn off now (ADR-0064).
    case cannotSuspend(String, reason: String)
    // Its suspension's record cannot be read, so it does not resume; a stop that discards the memory ends it.
    case suspensionUnreadable(String, reason: String)
    case networkUnavailable(HostNetworkProblem)
    // The worker of a machine's last run said it ends, and has not yet (ADR-0078).
    case previousWorkerRunning(String, worker: Int32)
    case launchFailed(String)
    case installationFailed(String)
    case displayUnavailable(VirtualMachineID)
    case invalidInput(String)
    case controlFailed(String)
    case unknownImage(String)
    case noSuchMachine(String)
    case machineExists(String)
    case machineRunning(String)
    case imageUnavailable(String)
    case storageFailed(String)
    case noSuchSnapshot(String)
    case snapshotFailed(String)
    // The machine's memory is not saved, for the reason given, before anything is (ADR-0079).
    case memoryNotSaved(String, reason: String)
    case invalidGuestRequest(String)
    case guestAgentUnavailable(String)
    case guestRequestFailed(String)
    // The agent works on all it can at once, or another connection is writing an update.
    case guestAgentBusy(String)
    case noSuchGuestProcess(String)
    // The program no longer reads its input, or never had any.
    case guestInputClosed
    // Output before `available` was read and given up already.
    case guestOutputDiscarded(available: UInt64)
    // The guest has no graphical session, or its system lacks the feature.
    case guestFeatureUnavailable(String)
    // Nobody is signed in at the guest's screen, or `atScreen` is and not the account the request named. `reason` is
    // what the agent said, for logs.
    case guestNotSignedIn(atScreen: String?, reason: String? = nil)
    // Windows keeps the user's clipboard from the agent while the screen is locked.
    case guestScreenLocked(user: String)
    // A User Account Control prompt shows on the secure desktop, which no program of the user's can read (ADR-0058).
    case guestPromptShows(user: String)
    // macOS has not allowed OSMates Agent to use accessibility features, which only a person in the guest does, in the
    // pane its version shows; nil while the version is not known (ADR-0081).
    case guestAccessibilityNotAllowed(MacAccessibilityPane?)
    // The ref names no element the guest holds now, and why (ADR-0058).
    case staleElement(ref: String, reason: String)
    case noSuchJob(String)
    case noSuchRecording(String)
    // The Keychain has no password for the machine's account.
    case noPassword(machine: String)
    // The guest's clipboard is no longer the one a read began on.
    case clipboardChanged
    // A part the clipboard does not carry, such as one over its limits, and why.
    case clipboardLeftOut(String)
    // What came from the Mac, or what a password manager marked, is not read to agents and the CLI.
    case clipboardWithheld(String)
    case clipboardNotOnThisGuest(String)
    // macOS machines have no keyboard shortcut style (ADR-0054).
    case shortcutsNotOnThisGuest(String)
    // Machines on Virtualization.framework have no sound yet (ADR-0099).
    case soundNotOnThisMachine(String)
    // A share the machine cannot have, and why (ADR-0043).
    case invalidShare(String)
    // The worker could not open a share's folder.
    case shareUnavailable(String)
    // Before a creation downloads or copies anything (ADR-0047), a compaction copies a disk's data (ADR-0053), or a
    // library machine starts, is cloned or has a snapshot taken (ADR-0073).
    case insufficientSpace(needed: UInt64, available: UInt64, volume: String, purpose: SpacePurpose)
    // A creation holds the name: in progress, or interrupted and waiting for Resume or Delete.
    case creationExists(String, interrupted: Bool)
    // A creation whose handed file was cut off, or whose unpacked disk image left the cache, needs the file again.
    case installationFileNeeded(String)
    case mediaUnreadable(String)
    // A disk image by URL without a checksum, with the checksum file found beside it; one refused with what it is and
    // the fix; a handed file that changed while it was read (ADR-0090).
    case imageChecksumRequired(offered: URL?)
    case unsupportedImage(DiskImageProblem)
    case imageChanged(String)
    // A Linux machine whose agent never answered, with how to install it (ADR-0090).
    case guestAgentNeverAnswered(machine: String)
    // A machine whose disk a job compacts, that is being reverted, or whose delete waits for its worker, takes no
    // start, clone, snapshot, revert, compaction or delete until that ends (ADR-0053).
    case diskBeingCompacted(String, job: JobID)
    case machineBeingReverted(String)
    case machineBeingDeleted(String)
    case compactingRunningMachine(String)
    // A disk grows only, only while its machine is stopped, only as a disk the guest can fill, and nothing else of the
    // machine runs meanwhile (ADR-0088).
    case diskNotGrowable(String, DiskGrowthError)
    case diskGrowsWhileStopped(String)
    case diskBeingGrown(String, job: JobID)
    case diskLayoutNotGrowable(String, reason: String)
    case diskGrowthNeedsClones(String, volume: String)
    // The worker of an installation whose creation is no longer live ends on this refusal (ADR-0063).
    case installationEnded(String)
    // ssh cannot reach the machine yet, and what to do about it (ADR-0056).
    case sshUnavailable(String)
    // The guest reports host keys other than those pinned at the machine's first connection.
    case sshHostKeyChanged(String)
    // A machine's processors or memory outside what it may have on this Mac, with the range.
    case settingOutOfRange(String)
    // Hardware and the network change only while the machine is stopped.
    case settingNeedsStoppedMachine(String)
    // Several snapshots have the name; their identifiers tell them apart.
    case ambiguousSnapshot(String, [UUID])
    case snapshotNameInUse(String)
    // Nothing was sent into an agent that does not answer, or its answer did not come; a follower asks again
    // (ADR-0071).
    case guestAgentSilent(GuestSilence)
    // A follower gave up on an agent that did not answer; the program may still run, unfollowed.
    case guestAgentStalled(machine: String, program: String, pid: UInt32?, silence: GuestSilence, capped: Bool)
    // The guest agent no longer holds the program, and why.
    case guestProcessLost(String)
    // macOS draws nothing of the machine's window, and why.
    case displayNotDrawn(String)
    // osmatesd stopped waiting for a worker, whose log the process identifier finds.
    case workerNotAnswering(machine: String, call: String, after: Duration, worker: Int32?, isInput: Bool)
    // osmatesd did not send input to a worker that has owed an earlier input an answer this long.
    case inputNotSent(machine: String, earlierUnansweredFor: Duration, worker: Int32?)
    // An agent's session may not do it, and why; each text says what to do next (ADR-0077).
    case notPermitted(PermissionDenial)
    // The person is asked on the Mac; the same call again finds the same question.
    case approvalPending(ApprovalTicket)
    case approvalRefused(String, until: Date)
    case approvalExpired(String)
    case controlHeld(by: String, until: Date)
    // The person took the machine from the agent; `interruptedInput` for the call whose input it stopped (ADR-0085).
    case controlPausedByPerson(machine: String, since: Date, interruptedInput: Bool)
    // The lease ended: `interruptedInput` while the call's input ran, else as the call's lease started.
    case controlEnded(machine: String, interruptedInput: Bool)
    case notThisSessionsProcess(String)
    case notThisSessionsJob(String)
    // A forward the machine cannot have, and why; a Mac port that cannot be bound, and by what (ADR-0084).
    case invalidForward(String)
    case forwardUnavailable(String)
    // The agent could not open a tunnel, and why; the agent no longer holds a tunnel, in its words.
    case guestConnectFailed(GuestConnectFailure, String)
    case noSuchGuestTunnel(String)
    // A workspace that cannot go in or come out, and why (ADR-0082).
    case workspaceRefused(String)
    case noWorkspace(String)
    // Neither Xcode nor the Command Line Tools give the Mac a git.
    case gitUnavailable
    // osmatesd's bundle was replaced: it launches nothing until the update is finished, for what holds it
    // (ADR-0093 point 5).
    case updatePending(String)
    // The other process is of another build and read nothing but the bootstrap (ADR-0093 point 3).
    case otherBuild(ServiceIdentity)
    // A process other than the machine's worker of this osmatesd holds its bundle (ADR-0093 point 14).
    case machineInUse(String, holder: WorkerLock)
    // An agent's request that the audit trail cannot record, and why (ADR-0098 point 7).
    case auditUnavailable(String)
}

public struct PermissionDenial: Codable, Hashable, Sendable {
    public enum Reason: Codable, Hashable, Sendable {
        // The profile `osmates mcp` was registered with leaves it out, whatever the person grants.
        case profile(AgentProfile)
        // Starting a spec file, passwords, settings, shares, answering questions and the like.
        case personOnly
        // The lease needs a grant that changes the machine first.
        case nothingToControl
    }

    public var operation: String
    public var reason: Reason

    public init(operation: String, reason: Reason) {
        self.operation = operation
        self.reason = reason
    }
}

public enum SpacePurpose: String, Codable, Hashable, Sendable {
    case creation
    // The disk's data is written again before the old image goes.
    case compaction
    // A save of the machine's memory, which writes up to all of it (ADR-0064).
    case memory
    // The room a Virtualization.framework machine keeps, without purgeable space, so that it does not pause at once,
    // and which every write of a machine takes anew after a clone or a snapshot (ADR-0073).
    case start
    case clone
    case snapshot
    // A disk's growth, as a new disk needs its whole size, and what the host writes for it (ADR-0088).
    case diskGrowth

    // Of the space free now, which leaves out what macOS may purge.
    var isFree: Bool {
        switch self {
        case .start, .clone, .snapshot: true
        case .creation, .compaction, .memory, .diskGrowth: false
        }
    }
}

extension ServiceError {
    static let whereTheAgentComesFrom =
        "Linux and Windows machines from the library run the agent once they have booted; a macOS guest older than "
        + "macOS 27 needs OSMates Agent.pkg from \(MacGuestTools.mountPoint) installed once."
}

// The sentences whose reason may be the guest agent's words, or wrap an error of unknown origin, keep it as a guest
// piece and their remedy outside it (ADR-0102). Each is written once, here.
extension ServiceError: HostTextConvertible {
    public var text: HostText {
        switch self {
        case .controlFailed(let reason):
            "The worker could not carry out the request: \(guest: reason)"
        case .guestAgentUnavailable(let reason):
            "The guest agent is unavailable: \(guest: reason)"
        case .guestRequestFailed(let reason):
            "The guest agent could not carry out the request: \(guest: reason)"
        case .guestAgentBusy(let reason):
            "The guest agent is busy: \(guest: reason)"
        case .noSuchGuestProcess(let process):
            "The guest has no process \(guest: process); it ended and was released, or the guest restarted."
        case .guestFeatureUnavailable(let reason):
            "The guest cannot do that: \(guest: reason)"
        case .guestNotSignedIn(nil, _):
            "Nobody is signed in at the guest's screen. Sign in with `osmates vm sign-in <vm>` or vm_sign_in."
        case .guestNotSignedIn(let user?, _):
            "\(guest: user) is signed in at the guest's screen, not the account the program names."
        case .guestScreenLocked(let user):
            "\(guest: user)'s screen in the guest is locked. Unlock it with `osmates vm sign-in <vm>` or vm_sign_in."
        case .guestPromptShows(let user):
            "A User Account Control prompt shows in the guest, which no program of \(guest: user)'s can read. Answer "
                + "it at the machine's window or with `osmates vm key <vm>`."
        case .staleElement(let ref, let reason):
            "Element \(host: ref) is no longer in the guest's accessibility tree: \(guest: reason). Read the elements "
                + "again."
        case .guestProcessLost(let reason):
            HostText(guest: reason)
        case .guestConnectFailed(_, let reason):
            HostText(guest: reason)
        case .noSuchGuestTunnel(let reason):
            "The guest agent says \(guest: reason): it or the guest restarted, or its memory was restored."
        case .workspaceRefused(let reason):
            HostText(guest: reason)
        case .forwardUnavailable(let reason):
            HostText(guest: reason)
        case .guestAgentSilent(let silence):
            silence.text
        default:
            HostText(host: description)
        }
    }

    // An error OSMates made says so in its text; any other's words are of unknown origin and marked whole.
    public static func text(of error: any Error) -> HostText {
        switch error {
        case let convertible as any HostTextConvertible: convertible.text
        case is CancellationError: HostText(host: "The request was cancelled.")
        default: HostText(guest: String(describing: error))
        }
    }
}

extension ServiceError: CustomStringConvertible {
    private static func gigabytes(_ bytes: UInt64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }

    private static func use(of bytes: UInt64, for purpose: SpacePurpose) -> String {
        switch purpose {
        case .creation: "creating the machine takes about \(gigabytes(bytes))"
        case .compaction: "compacting the disk needs about \(gigabytes(bytes)) while it works"
        case .memory: "saving the machine's memory needs up to \(gigabytes(bytes))"
        case .start: "starting the machine needs \(gigabytes(bytes)) so that it does not pause for room"
        case .clone: "cloning the machine needs \(gigabytes(bytes)), since both machines' writes take new room after it"
        case .snapshot: "a snapshot needs \(gigabytes(bytes)), since the machine's writes take new room after it"
        case .diskGrowth: "growing the machine's disk needs \(gigabytes(bytes))"
        }
    }

    private static func stalled(
        machine: String, program: String, pid: UInt32?, silence: GuestSilence, capped: Bool
    ) -> String {
        let quiet =
            capped
            ? "The guest agent of \(machine) has not answered for an hour, while the guest kept writing to its disks."
            : "The guest agent of \(machine) has not answered for \(silence.agentSilentFor.spoken), "
                + "and the guest has written nothing to its disks for \(silence.quietFor.spoken)."
        let program =
            pid.map { "\(program) may still run in the guest as PID \($0)" }
            ?? "\(program) may have started in the guest"
        return "\(quiet) \(program); OSMates no longer follows it."
    }

    // The Mac's local time, as the person sees it on the menu bar.
    static func clock(_ date: Date) -> String {
        date.formatted(
            Date.VerbatimFormatStyle(
                format:
                    "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                timeZone: .current, calendar: Calendar(identifier: .gregorian)))
    }

    private static func workerLog(_ worker: Int32?) -> String {
        worker.map { "; its log: log show --last 10m --predicate 'processIdentifier == \($0)'" } ?? ""
    }

    public var description: String {
        switch self {
        case .invalidSpecification(let reason):
            "The virtual machine specification is invalid: \(reason)"
        case .alreadyRunning(let id):
            "Virtual machine \(id) is already running."
        case .unknownMachine(let id):
            "There is no virtual machine \(id)."
        case .workerNotReady(let id):
            "Virtual machine \(id) is still starting; try again in a moment."
        case .machinePaused(let id, let reason):
            "Virtual machine \(id) is paused: \(reason)."
        case .notPausedByPerson(let id, let reason):
            "Virtual machine \(id) cannot resume while \(reason)."
        case .notPaused(let id):
            "Virtual machine \(id) is not paused."
        case .networkUnavailable(let problem):
            problem.description
        case .previousWorkerRunning(let name, let worker):
            "The worker of \(name)'s last run (process \(worker)) has not ended yet; try again in a moment."
        case .launchFailed(let reason):
            "The worker could not be launched: \(reason)"
        case .installationFailed(let reason):
            "The installation failed: \(reason)"
        case .displayUnavailable(let id):
            "Virtual machine \(id) has no display."
        case .invalidInput(let reason):
            "The input is invalid: \(reason)"
        case .controlFailed, .guestAgentUnavailable, .guestRequestFailed, .guestAgentBusy, .noSuchGuestProcess,
            .guestFeatureUnavailable, .guestNotSignedIn, .guestScreenLocked, .guestPromptShows, .staleElement,
            .guestProcessLost, .guestConnectFailed, .noSuchGuestTunnel, .workspaceRefused, .forwardUnavailable,
            .guestAgentSilent:
            text.description
        case .unknownImage(let image):
            "There is no image named \"\(image)\": give an image of `osmates vm images`, the path of an arm64 disk "
                + "image, or its https URL."
        case .noSuchMachine(let name):
            "There is no machine named \"\(name)\"."
        case .machineExists(let name):
            "A machine named \"\(name)\" already exists."
        case .machineRunning(let name):
            "\(name) is running. Stop it first."
        case .imageUnavailable(let reason):
            "The image is unavailable: \(reason)"
        case .storageFailed(let reason):
            "The machine's files could not be changed: \(reason)"
        case .noSuchSnapshot(let name):
            "There is no snapshot named \"\(name)\"."
        case .snapshotFailed(let reason):
            "The snapshot could not be taken: \(reason)"
        case .memoryNotSaved(let name, let reason):
            "\(name)'s memory cannot be saved: \(reason). A snapshot without memory can be taken."
        case .invalidGuestRequest(let reason):
            "The request to the guest is invalid: \(reason)"
        case .guestInputClosed:
            "The program no longer reads its input."
        case .guestOutputDiscarded(let available):
            "That output was already read and discarded; it is available from offset \(available)."
        case .guestAccessibilityNotAllowed(let pane):
            "macOS in this machine has not allowed OSMates Agent to use accessibility features. A person at the "
                + "machine's window allows it once: in macOS's request if it shows, otherwise in "
                + "\(MacAccessibilityPane.path(of: pane)), by turning on OSMates Agent. Clones of the machine keep it."
        case .noSuchJob(let job):
            "There is no job \(job); jobs are kept for an hour after they end, and until osmatesd restarts."
        case .noSuchRecording(let recording):
            "There is no recording \(recording); `osmates recordings list` lists them, and each is kept 14 days."
        case .noPassword(let machine):
            "OSMates has no password for \(machine); set it with `osmates vm password \(machine)`."
        case .clipboardChanged:
            "The guest's clipboard changed while it was read; read it again."
        case .clipboardLeftOut(let reason):
            reason
        case .clipboardWithheld(let reason):
            "The guest's clipboard holds \(reason), which OSMates does not read to agents or the CLI."
        case .clipboardNotOnThisGuest(let reason):
            reason
        case .shortcutsNotOnThisGuest(let reason):
            reason
        case .soundNotOnThisMachine(let reason):
            reason
        case .invalidShare(let reason):
            reason
        case .shareUnavailable(let reason):
            "The share is unavailable: \(reason)"
        case .insufficientSpace(let needed, let available, let volume, let purpose):
            "\(volume) has \(Self.gigabytes(available)) free\(purpose.isFree ? ", not counting purgeable space," : ",") "
                + "and \(Self.use(of: needed, for: purpose)). "
                + "Free \(Self.gigabytes(needed - min(needed, available))) and try again."
        case .creationExists(let name, interrupted: true):
            "\(name) was being created when it stopped. Resume it with `osmates vm create \(name) --resume`, or "
                + "delete it with `osmates vm delete \(name)`."
        case .creationExists(let name, interrupted: false):
            "\(name) is being created. Wait for it, or delete it with `osmates vm delete \(name)`."
        case .installationFileNeeded(let name):
            "osmatesd needs \(name) again: it stopped while it read the file, or the image cache lost what it unpacked. "
                + "Hand the file over again to resume, with --iso, --ipsw or --image."
        case .imageChecksumRequired(let offered):
            MachineRequestProblem(.image, .checksumRequired(offered: offered)).description
        case .unsupportedImage(let problem):
            "The disk image cannot make a machine. \(problem)"
        case .imageChanged(let name):
            "\(name) changed while OSMates read it; hand it over again once nothing writes to it."
        case .guestAgentNeverAnswered(let machine):
            "\(machine): \(CloudInitSeed.neverAnsweredHint)"
        case .mediaUnreadable(let reason):
            "The installation file cannot be read: \(reason)"
        case .diskBeingCompacted(let name, let job):
            "\(name)'s disk is being compacted (job \(job)); wait for it or cancel it."
        case .machineBeingReverted(let name):
            "\(name) is being reverted to a snapshot; wait for it."
        case .machineBeingDeleted(let name):
            "\(name) is being deleted."
        case .compactingRunningMachine(let name):
            "Stop \(name) first: a disk is compacted only while its machine is stopped."
        case .diskNotGrowable(let name, let error):
            error.description(of: name)
        case .diskGrowsWhileStopped(let name):
            "Shut down \(name) first: a disk grows only while its machine is stopped."
        case .diskBeingGrown(let name, let job):
            "\(name)'s disk is growing (job \(job)); wait for it or cancel it."
        case .diskLayoutNotGrowable(let name, let reason):
            "\(name)'s disk cannot grow: \(reason)."
        case .diskGrowthNeedsClones(let name, let volume):
            "\(name)'s disk grows only on a volume that can clone files, and \(volume) cannot."
        case .installationEnded(let reason):
            "osmatesd does not take the installation back: \(reason)."
        case .sshUnavailable(let reason):
            reason
        case .guestAgentStalled(let machine, let program, let pid, let silence, let capped):
            Self.stalled(machine: machine, program: program, pid: pid, silence: silence, capped: capped)
        case .displayNotDrawn(let reason):
            reason
        case .workerNotAnswering(let machine, let call, let after, let worker, let isInput):
            "The worker of \(machine) did not answer \(call) within \(after.spoken)"
                + (isInput ? ", and may still deliver it" : "") + Self.workerLog(worker) + "."
        case .inputNotSent(let machine, let unanswered, let worker):
            "The worker of \(machine) has not answered an earlier input for \(unanswered.spoken), so this input was not "
                + "sent" + Self.workerLog(worker) + "."
        case .notPermitted(let denial):
            switch denial.reason {
            case .profile(let profile):
                "The \(profile.rawValue) profile this server runs with does not allow \(denial.operation). The person "
                    + "chooses the profile when they register OSMates with the client."
            case .personOnly:
                "\(denial.operation) is for the person only; ask them to do it in OSMates or with the osmates command."
            case .nothingToControl:
                "Taking \(denial.operation)'s lease needs permission to change it first; ask for what you need by "
                    + "calling the tool that does it."
            }
        case .approvalPending(let ticket):
            "OSMates is asking the person on the Mac whether to \(ticket.summary) (question \(ticket.id), open until "
                + "\(ticket.expiresAt.formatted(.iso8601))). Call again with the same arguments once they answered."
        case .approvalRefused(let summary, let until):
            "The person did not allow you to \(summary). OSMates does not ask again before "
                + "\(until.formatted(.iso8601)); ask the person in your conversation instead."
        case .approvalExpired(let summary):
            "Nobody answered whether to \(summary) within 10 minutes. Call again to ask once more."
        case .controlHeld(let holder, let until):
            "\(holder) drives this machine until \(until.formatted(.iso8601)). Wait with control_acquire and "
                + "wait_seconds, or ask the person."
        case .controlPausedByPerson(let machine, let since, true):
            "The person took control of “\(machine)” at \(Self.clock(since)); this action stopped part way, and the "
                + "keys and buttons it held were let go."
        case .controlPausedByPerson(let machine, let since, false):
            "The person took control of “\(machine)” at \(Self.clock(since)) and paused this session. Keys and buttons "
                + "this session held were let go. Input and changes are refused until they choose Resume Agent; reading "
                + "the screen, files and events still works. Wait for controlResumed with vm_events, then take a "
                + "screenshot before acting again."
        case .controlEnded(let machine, true):
            "This session's lease of “\(machine)” ended while this action ran: it stopped part way, and the keys and "
                + "buttons it held were let go. vm_events says why the lease ended."
        case .controlEnded(let machine, false):
            "This session's lease of “\(machine)” ended as it started, before this action reached the guest. vm_events "
                + "says why the lease ended."
        case .notThisSessionsProcess(let process):
            "Process \(process) was not started by this session."
        case .notThisSessionsJob(let job):
            "Job \(job) was not started by this session."
        case .invalidForward(let reason):
            reason
        case .sshHostKeyChanged(let name):
            "The host key of \(name) is not the one pinned at its first connection, so ssh refuses it. If the guest's "
                + "keys were made again, as by a revert to a snapshot from before they were, renew the pin with "
                + "`osmates ssh \(name) --renew-host-key`."
        case .settingOutOfRange(let reason):
            reason
        case .settingNeedsStoppedMachine(let name):
            "Shut down \(name) to change its processors, memory, processor name or network."
        case .ambiguousSnapshot(let name, let ids):
            "\(ids.count) snapshots are named \"\(name)\"; name one by its identifier: "
                + ids.map(\.uuidString).joined(separator: ", ") + "."
        case .snapshotNameInUse(let name):
            "A snapshot of this machine is named \"\(name)\" already."
        case .noWorkspace(let name):
            "\(name) has no workspace; copy one in with `osmates workspace push \(name) <folder>`."
        case .gitUnavailable:
            "The folder is a git work tree, and this Mac has no git: install the Command Line Tools with "
                + "`xcode-select --install`, or Xcode."
        case .machineSuspended(let name):
            "\(name) is suspended: `osmates vm start \(name)` (vm_start) resumes it, and `osmates vm stop \(name) "
                + "--discard` (vm_stop with discard_memory) discards its saved memory."
        case .cannotSuspend(let name, let reason):
            "\(name) cannot be suspended: \(reason)."
        case .suspensionUnreadable(let name, let reason):
            "\(name) is suspended, but its saved memory cannot be resumed: \(reason). Discard it with "
                + "`osmates vm stop \(name) --discard` (vm_stop with discard_memory)."
        case .updatePending(let holders):
            "OSMates was updated, and the earlier osmatesd still runs \(holders). Open OSMates to finish the update."
        case .otherBuild(let identity):
            "\(identity) is another build of OSMates than this program's."
        case .machineInUse(let name, let holder):
            "\(name) runs in a worker of OSMates \(holder.build ?? "of another build") (process \(holder.pid)). Suspend "
                + "it with `osmates vm suspend \(name)` or quit its window, then start it."
        case .auditUnavailable(let reason):
            "osmatesd cannot record this in its audit trail (\(reason)), so agents' requests are refused until it can."
        }
    }
}

extension VirtualMachineStatus {
    // Why a request that needs the machine running is refused while it is suspended, naming how it resumes or its
    // memory is discarded (ADR-0064). One whose suspension cannot be read is listed without it, with that refusal.
    public var suspendedRefusal: String? {
        guard state == .suspended else { return nil }
        if suspension == nil, let detail { return detail }
        return ServiceError.machineSuspended(name).description
    }
}
