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
    case networkUnavailable(String)
    case launchFailed(String)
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
    case noSuchJob(String)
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
    // A share the machine cannot have, and why (ADR-0043).
    case invalidShare(String)
    // The worker could not open a share's folder.
    case shareUnavailable(String)
    // Before a creation downloads or copies anything (ADR-0047).
    case insufficientSpace(needed: UInt64, available: UInt64, volume: String)
    // A creation holds the name: in progress, or interrupted and waiting for Resume or Delete.
    case creationExists(String, interrupted: Bool)
    // A creation whose copy of its installation file was cut needs the file again.
    case installationFileNeeded(String)
    case mediaUnreadable(String)
}

extension ServiceError: CustomStringConvertible {
    private static func gigabytes(_ bytes: UInt64) -> String {
        bytes.formatted(.byteCount(style: .file))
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
        case .networkUnavailable(let reason):
            "The network is unavailable: \(reason)"
        case .launchFailed(let reason):
            "The worker could not be launched: \(reason)"
        case .displayUnavailable(let id):
            "Virtual machine \(id) has no display."
        case .invalidInput(let reason):
            "The input is invalid: \(reason)"
        case .controlFailed(let reason):
            "The worker could not carry out the request: \(reason)"
        case .unknownImage(let image):
            "There is no image \"\(image)\". See `osmates vm images`."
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
        case .invalidGuestRequest(let reason):
            "The request to the guest is invalid: \(reason)"
        case .guestAgentUnavailable(let reason):
            "The guest agent is unavailable: \(reason)"
        case .guestRequestFailed(let reason):
            "The guest agent could not carry out the request: \(reason)"
        case .guestAgentBusy(let reason):
            "The guest agent is busy: \(reason)"
        case .noSuchGuestProcess(let process):
            "The guest has no process \(process); it ended and was released, or the guest restarted."
        case .guestInputClosed:
            "The program no longer reads its input."
        case .guestOutputDiscarded(let available):
            "That output was already read and discarded; it is available from offset \(available)."
        case .guestFeatureUnavailable(let reason):
            "The guest cannot do that: \(reason)"
        case .guestNotSignedIn(nil, _):
            "Nobody is signed in at the guest's screen. Sign in with `osmates vm sign-in <vm>` or vm_sign_in."
        case .guestNotSignedIn(let user?, _):
            "\(user) is signed in at the guest's screen, not the account the program names."
        case .guestScreenLocked(let user):
            "\(user)'s screen in the guest is locked. Unlock it with `osmates vm sign-in <vm>` or vm_sign_in."
        case .noSuchJob(let job):
            "There is no job \(job); jobs are kept for an hour after they end, and until osmatesd restarts."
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
        case .invalidShare(let reason):
            reason
        case .shareUnavailable(let reason):
            "The share is unavailable: \(reason)"
        case .insufficientSpace(let needed, let available, let volume):
            "\(volume) has \(Self.gigabytes(available)) free, and creating the machine takes about "
                + "\(Self.gigabytes(needed)). Free \(Self.gigabytes(needed - min(needed, available))) and try again."
        case .creationExists(let name, interrupted: true):
            "\(name) was being created when it stopped. Resume it with `osmates vm create \(name) --resume`, or "
                + "delete it with `osmates vm delete \(name)`."
        case .creationExists(let name, interrupted: false):
            "\(name) is being created. Wait for it, or delete it with `osmates vm delete \(name)`."
        case .installationFileNeeded(let name):
            "The copy of \(name) was cut off; hand the file over again to resume, with --iso or --ipsw."
        case .mediaUnreadable(let reason):
            "The installation file cannot be read: \(reason)"
        }
    }
}
