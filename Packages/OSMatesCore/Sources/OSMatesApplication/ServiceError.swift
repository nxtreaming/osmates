import Foundation
import OSMatesDomain

// Codable because it crosses process boundaries. Each case is worded once, in `explanation` (ADR-0104).
public enum ServiceError: Error, Codable, Hashable, Sendable {
    case invalidSpecification(String)
    case alreadyRunning(VirtualMachineID)
    case unknownMachine(VirtualMachineID)
    case workerNotReady(VirtualMachineID)
    case machineStopping(VirtualMachineID)
    // The guest is held, for the reason given, and answers nothing until it resumes.
    case machinePaused(VirtualMachineID, String, reason: PauseReason? = nil)
    // Resume lifts only the person's pause; the host holds the guest for the reason given (ADR-0048).
    case notPausedByPerson(VirtualMachineID, String)
    case notPaused(VirtualMachineID)
    // Its memory is saved in its bundle: a start resumes it, a stop that discards the memory turns it off (ADR-0064).
    case machineSuspended(String)
    // A start in macOS Recovery that the machine doesn't take now, and why (ADR-0237).
    case recoveryRefused(machine: String, RecoveryRefusal)
    // Why the machine cannot save its memory and turn off now (ADR-0064).
    case cannotSuspend(String, reason: String)
    // Its suspension's record cannot be read, so it does not resume; a stop that discards the memory ends it.
    case suspensionUnreadable(String, reason: String)
    // The machine's name once osmatesd knows it, which its action needs (ADR-0104).
    case networkUnavailable(machine: String?, HostNetworkProblem)
    // The worker of a machine's last run said it ends, and has not yet (ADR-0078).
    case previousWorkerRunning(String, worker: Int32)
    case launchFailed(String)
    // What a set-up in the guest said is a guest piece (ADR-0136).
    case installationFailed(HostText)
    case displayUnavailable(VirtualMachineID)
    case invalidInput(String)
    case controlFailed(String)
    case unknownImage(String)
    case noSuchMachine(String)
    // Another machine has the name or host name, in either form (ADR-0235 point 4).
    case machineExists(String)
    // A name or a host name with a problem of its shape, for the field it is in (ADR-0235).
    case invalidMachineName(MachineRequestProblem)
    // A reference that names more than one run from a spec file, each listed with its identifier (ADR-0235 point 7).
    case ambiguousMachine(reference: String, matches: [MachineMatch])
    case machineRunning(String)
    // The machine exists and is stopped, where the request needs it running.
    case machineNotRunning(String)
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
    // what the agent said; `loginScreen` is a Linux greeter, as against the moments before the autologin. The agent's
    // channel knows no machine, which osmatesd names with its system (ADR-0104, ADR-0146).
    case guestNotSignedIn(
        machine: String?, atScreen: String?, reason: String? = nil, system: GuestOperatingSystem? = nil,
        loginScreen: Bool = false)
    // The lock screen keeps the user's windows from the agent, and on Windows the clipboard too.
    case guestScreenLocked(machine: String?, user: String, system: GuestOperatingSystem? = nil)
    // A User Account Control prompt shows on the secure desktop, which no program of the user's can read (ADR-0058).
    case guestPromptShows(machine: String?, user: String)
    // Text for Windows' login or lock screen waited `seconds` for a text box, which `focus` says did not get the
    // keyboard; nothing was typed (ADR-0145).
    case loginScreenKeptKeys(machine: String, focus: LoginFocus, seconds: Int)
    // macOS has not allowed OSMates Agent to use accessibility features, which only a person in the guest does, in the
    // pane its version shows; nil while the version is not known (ADR-0081).
    case guestAccessibilityNotAllowed(MacAccessibilityPane?)
    // The ref names no element the guest holds now, and why (ADR-0058).
    case staleElement(ref: String, reason: String)
    // A read id the worker no longer keeps, or that the asking session did not get (ADR-0142).
    case noSuchElementRead(String)
    case noSuchJob(String)
    // A followed job someone cancelled, or the command's own Control-C (ADR-0031).
    case jobCancelled(JobID)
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
    // Linux machines on Virtualization.framework and a spec file's macOS machine (ADR-0144).
    case soundNotOnThisMachine(String)
    // The worker cannot record the display: no display, or no hardware HEVC encoder (ADR-0101 point 13).
    case videoRefused(String)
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
    case installationFileNeeded(file: String, creation: String, kind: InstallationFileKind?)
    case mediaUnreadable(String)
    // A disk image by URL without a checksum, with the checksum file found beside it; one refused with what it is and
    // the fix; a handed file that changed while it was read (ADR-0090).
    case imageChecksumRequired(offered: URL?)
    case unsupportedImage(DiskImageProblem)
    case imageChanged(String)
    // A Linux machine, or one whose agent comes from its OSMATES disc (`imported`), whose agent never answered, with
    // how to install it (ADR-0090, ADR-0117, ADR-0147, ADR-0204).
    case guestAgentNeverAnswered(machine: String, system: GuestOperatingSystem, imported: Bool)
    // A machine whose disk a job compacts, that is being reverted, or whose delete waits for its worker, takes no
    // start, clone, snapshot, revert, compaction or delete until that ends (ADR-0053).
    case diskBeingCompacted(String, job: JobID)
    // A running Windows machine whose disk, in `extents` pieces, may stall it through the step (ADR-0053).
    case fragmentedDiskWhileRunning(machine: String, extents: Int, step: FragmentedDiskStep)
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
    // The keys pinned for the machine cannot be read; new ones replace them (ADR-0104).
    case sshHostKeysUnreadable(machine: String, reason: String)
    // A machine's processors or memory outside what it may have on this Mac, with the range.
    case settingOutOfRange(String)
    // Hardware and the network change only while the machine is stopped.
    case settingNeedsStoppedMachine(String)
    // Several snapshots have the name; their identifiers tell them apart.
    case ambiguousSnapshot(String, [UUID])
    case snapshotNameInUse(String)
    // The session snapshot the person confirmed is no longer the latest, which is named (ADR-0077 point 10).
    case sessionSnapshotChanged(machine: String, latest: String)
    // Nothing was sent into an agent that does not answer, or its answer did not come; a follower asks again
    // (ADR-0071).
    case guestAgentSilent(GuestSilence)
    // A follower gave up on an agent that did not answer; the program may still run, unfollowed.
    case guestAgentStalled(machine: String, program: String, pid: UInt32?, silence: GuestSilence, capped: Bool)
    // The guest agent no longer holds the program, and why.
    case guestProcessLost(String)
    // macOS draws nothing of the machine's window, and why.
    case displayNotDrawn(String)
    // Pointer input named a frame of an epoch the display has left, or the display is between two sizes; with the size
    // it shows now. The worker leaves the machine to osmatesd (ADR-0108).
    case frameOutdated(machine: String?, frame: FrameID, width: Int, height: Int, isResizing: Bool)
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
    // The machine's run, or its saved one, records the Mac's microphone on Virtualization.framework (ADR-0144).
    case controlRefusedForMicrophone(machine: String)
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
    // The client could not reach osmatesd at all, and why (ADR-0130).
    case serviceUnreachable(String)
    // A process other than the machine's worker of this osmatesd holds its bundle (ADR-0093 point 14).
    case machineInUse(String, holder: WorkerLock)
    // An agent's request that the audit trail cannot record, and why (ADR-0098 point 7).
    case auditUnavailable(String)
    // Remote's helper cannot serve, and why (ADR-0150).
    case remoteUnavailable(String)
    // An unknown, revoked or expired token; the helper answers 401 (ADR-0150 point 7).
    case remoteTokenRefused
    // A Mac that is not paired, or asks what a paired Mac may not, and why (ADR-0151).
    case deviceNotAllowed(String)
    // The other Mac speaks another version of the device protocol: the Mac to update, by name (ADR-0151 point 9).
    case deviceProtocolMismatch(update: String)
    // A view of a machine from a paired Mac can't open, or shows no live picture, and why (ADR-0174).
    case remoteViewUnavailable(machine: String, reason: RemoteViewReason)
    // Virtualization.framework runs at most two macOS machines; `running` are osmatesd's own (ADR-0104).
    case macOSMachineLimit(machine: String, running: [String], othersHoldSlots: Bool, canWait: Bool)
    // A Pro feature the Mac's edition leaves out, with what it runs and why (ADR-0164).
    case editionRequired(EditionFeature, Entitlement)
    // A handed file that cannot install its system, found after its copy, which the creation discards (ADR-0104), or
    // before anything was recorded, without a creation (ADR-0115).
    case installationMediaRefused(creation: String?, file: String, WindowsMediaProblem)
    // Nothing of the text was typed; with the machine whose password it was (ADR-0115, ADR-0125).
    case notTypeable(TypingRefusal, signingInTo: String? = nil)
    case restoreImageRefused(creation: String, file: String, RestoreImageProblem)
    // A write filled the volume, as a copy or a download does (ADR-0104).
    case volumeFilled(volume: String, purpose: SpacePurpose, creation: String?, file: InstallationFileKind?)
    // Saved memory that did not load, with the builds it was saved on and runs on now (ADR-0104).
    case suspensionNotRestored(
        machine: String, engine: VirtualMachineEngineKind, savedOn: String?, runningOn: String?, reason: String)
    // This Mac does not run the macOS machine's hardware model, with the Mac's macOS at its installation and now
    // (ADR-0132).
    case hardwareModelUnsupported(machine: String, installedOn: String?, runningOn: String?)
    // Rosetta for Linux only on a Linux machine of Virtualization.framework, and saved memory that holds its share on a
    // Mac that does not have it now (ADR-0134).
    case rosettaNotOnThisMachine(String)
    case rosettaNeededBySavedMemory(machine: String, availability: RosettaAvailability)
    // A Linux machine asked with Secure Boot on, whose image's loader is not signed with a key of the framework's
    // defaults, at the loader's location; its creation is discarded and the image stays in the cache (ADR-0167).
    case secureBootNeedsSignedLoader(loader: String?)
    // Another app's machine that cannot come in (ADR-0117).
    case importRefused(ImportProblem)
    // A disk that is not exported (ADR-0147 point 8).
    case exportRefused(DiskExportProblem)
    // An egress rule that does not parse, a log by an identifier with none, and an allowlist for a spec-file machine
    // that runs on the direct path, which only its spec file can give it (ADR-0086).
    case invalidEgressRule(rule: String, reason: String)
    case noEgressLog(machine: String)
    case egressAllowlistNeedsSpec(machine: String)
    // A request's own problem that osmatesd found, with its field (ADR-0130 point 6).
    case machineRequestRefused(MachineRequestProblem)
    // The name is another network's: other library machines' with another kind, or one that runs with another spec
    // (ADR-0148).
    case networkNameTaken(NetworkSpec, machines: [String])
    // A machine's fixed address on its network, refused with why (ADR-0148 point 8, amended).
    case fixedAddressRefused(FixedAddressRefusal)
    // The guest kept the disc past its 10 seconds, whose action is the same change forced; a disc's image refused, by
    // its name; a disc that cannot change now; a drive the machine lacks, or one of OSMates' own (ADR-0152).
    case discHeldByGuest(machine: String, disc: String, system: GuestOperatingSystem?, change: DiscChange)
    case discUnavailable(disc: String, reason: DiscRefusal)
    case discNotNow(machine: String, DiscNotNow)
    case noDiscDrive(machine: String, drive: Int, required: Bool)
    // Its disk has no boot loader, so the firmware boots only its disc: its drive is empty, with `disc` the ISO a
    // machine installed by hand was made from, or the disc there did not open for `reason` (ADR-0204).
    case nothingToStartFrom(machine: String, disc: String?, reason: DiscRefusal?)
    // A USB device the machine does not take, and why; one the engine refused as it went in; one that is not given to
    // OSMates, with those that are; one whose ID several given devices share; a machine that takes none now
    // (ADR-0191).
    case usbDeviceRefused(machine: String, device: String, reason: USBRefusal, remembered: Bool)
    case usbDeviceNotAttached(machine: String, device: String, reason: USBAttachFailure)
    case noSuchUSBDevice(device: String, given: [String])
    case usbDeviceNotRemembered(machine: String, device: String, remembered: [String])
    case ambiguousUSBDevice(device: String, serials: [String])
    case usbNotNow(machine: String, USBAvailability)
    // An agent sandbox takes no clipboard, drag and drop, share or open network, from anyone (ADR-0082 point 12).
    case agentSandbox(machine: String, refused: SandboxRefusal)
    // What the organization turned off or narrowed through its MDM, by its managed key (ADR-0195).
    case managedByOrganization(ManagedRefusal)
    // A library machine whose volume is not attached; a machine that cannot go to a volume; one a move holds
    // (ADR-0159).
    case machineOffline(machine: String, volume: String)
    case volumeRefused(VolumeProblem)
    case machineBeingMoved(String, job: JobID)
    // A folder the image cache can't go to, or a move of it that can't run now (ADR-0068).
    case imageCacheRefused(ImageCacheProblem)
    // A credential by its name, a name taken, one refused with why, one not granted to the machine named, and the
    // Keychain's refusal (ADR-0160).
    case noSuchCredential(String)
    case credentialExists(String)
    case invalidCredential(String)
    case credentialNotGranted(credential: String, machine: String)
    case credentialKeychainFailed(String)
    // A grant takes a filtered run: Allowed Destinations Only on Virtualization.framework, and a policy that allows each
    // of the credential's hosts; a Virtualization.framework machine with grants, active or ended, doesn't go Open until
    // they are revoked (ADR-0086, ADR-0160).
    case credentialNeedsAllowlist(machine: String)
    case credentialHostNotAllowed(host: String, machine: String)
    case openAccessWithCredentials(machine: String, credentials: [String])
    // The authority stays in a guest's trust while the machine has grants, and a guest may have no way to trust it, in
    // its words (ADR-0160 point 7).
    case credentialsStillGranted(machine: String)
    case credentialTrustUnavailable(machine: String, reason: String)
    // A template never starts or changes; a machine that cannot become one now, and one that is not one (ADR-0161).
    case machineIsTemplate(String)
    case templateRefused(String, reason: TemplateRefusal)
    case notATemplate(String)
    // A request that names no machine where none of the templates for agents has been made (ADR-0162).
    case noAgentTemplate
    // Why Update macOS… installed nothing, or why softwareupdate failed after the snapshot (ADR-0133).
    case macOSUpdate(machine: String, MacOSUpdateProblem)
    // Why a firmware update changed nothing, or what it left after a step in Windows (ADR-0172).
    case firmwareUpdate(machine: String, FirmwareUpdateProblem)
    // A clone that can't keep its source's machine identifier, and a macOS machine that can't start while `running`,
    // which has the same identifier, runs (ADR-0176).
    case identifierNotKept(String, reason: IdentifierRefusal)
    case machineIdentifierInUse(machine: String, running: String)
    // A push of a template to an OCI registry, or a pull of one, that the registry or the image refused (ADR-0186).
    case imageTransfer(ImageTransferProblem)
    // A build without the official app's private package, which has no account (ADR-0164).
    case accountUnavailable
    case accountSignInFailed(AccountSignInProblem)
    // What this Mac had from the account holds until it runs out.
    case accountUnreachable
    // The login keychain is locked or would have to ask, as over SSH with nobody logged in at the Mac.
    case accountKeychainUnavailable
    // The Macs, by name, that hold all the account's places.
    case accountMacLimit([String])
    // A Mac whose activation file holds keeps its place until the file runs out.
    case accountMacHeldOffline(name: String, until: Date)
    case accountSignInRequired
    case accountFileRefused(AccountFileProblem)
}

public struct PermissionDenial: Codable, Hashable, Sendable {
    public enum Reason: Codable, Hashable, Sendable {
        // The session's profile leaves it out, whatever the person grants: the narrower of the one `osmates mcp` was
        // registered with and the one the person set for the client.
        case profile(AgentProfile)
        // Starting a spec file, passwords, settings, shares, answering questions and the like.
        case personOnly
        // The lease needs a grant that changes the machine first.
        case nothingToControl
        // No process above `osmates agent` names the client, so no session holds its grants and lease (ADR-0143).
        case unidentifiedClient
        // The session's process exited; a command still running acts on nothing.
        case sessionEnded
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
    // A disk written into a file of the person's, on that file's volume (ADR-0147 point 9).
    case export
    // A copy of a machine's bundle on another volume, where its clones take their own room (ADR-0159).
    case move

    // Of the space free now, which leaves out what macOS may purge.
    var isFree: Bool {
        switch self {
        case .start, .clone, .snapshot: true
        case .creation, .compaction, .memory, .diskGrowth, .export, .move: false
        }
    }
}

extension ServiceError {
    static let whereTheAgentComesFrom =
        "Linux and Windows machines from the library run the agent once they have booted; a macOS guest needs "
        + "OSMates Agent.pkg from \(MacGuestTools.mountPoint) installed once where its IPSW or the Mac was older than "
        + "macOS 27."

    public static let displayChangedSize = ServiceError.controlFailed(
        "The display changed size while its elements were read; read them again.")

    // A tree without screen positions takes the size the display shows, which a machine without one cannot give.
    public static let elementsWithoutAScreen = ServiceError.controlFailed(
        "The guest's desktop gives its elements no screen positions, and the machine has no display to place them on.")

    public static let egressChangedMeanwhile = ServiceError.controlFailed(
        "The machine's network access changed while the change was on its way; make the change again.")
}

// What the guest said stays a guest piece of the explanation, so each surface marks it its way (ADR-0102).
extension ServiceError: HostTextConvertible {
    public var text: HostText {
        explanation.text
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
    public var description: String {
        words.description
    }

    // The audit trail records it, and the explanation gives it as its code (ADR-0130).
    public var caseName: String {
        encodedCase.rawValue
    }

    // The machine osmatesd answers for, and its system from osmatesd's record, where the agent's channel could name
    // neither (ADR-0104, ADR-0146).
    public func naming(_ machine: String, system: GuestOperatingSystem? = nil) -> ServiceError {
        switch self {
        case .guestNotSignedIn(nil, let user, let reason, let known, let loginScreen):
            .guestNotSignedIn(
                machine: machine, atScreen: user, reason: reason, system: known ?? system, loginScreen: loginScreen)
        case .guestScreenLocked(nil, let user, let known):
            .guestScreenLocked(machine: machine, user: user, system: known ?? system)
        case .guestPromptShows(nil, let user): .guestPromptShows(machine: machine, user: user)
        case .networkUnavailable(nil, let problem): .networkUnavailable(machine: machine, problem)
        case .frameOutdated(nil, let frame, let width, let height, let isResizing):
            .frameOutdated(machine: machine, frame: frame, width: width, height: height, isResizing: isResizing)
        default: self
        }
    }

    public var explanation: Explanation {
        var explanation = words
        explanation.code = caseName
        return explanation
    }

    private static func openAccess(_ machine: String, credentials: [String]) -> Explanation {
        let one = credentials.count == 1
        return Explanation(
            problem: "\(machine) has \(one ? "a credential" : "credentials") granted (\(names(credentials))). "
                + "With Open network access on Apple Virtualization, its connections wouldn't pass through OSMates "
                + "and \(one ? "the credential" : "the credentials") would stop working.",
            suggestion: "Revoke \(one ? "it" : "them") in the machine's Settings > Agents first, then set Open.",
            kind: .wrongInput)
    }

    private static func loginScreenKeptKeys(_ machine: String, focus: LoginFocus, seconds: Int) -> Explanation {
        let bound = seconds == 1 ? "1 second" : "\(seconds) seconds"
        guard focus == .otherControl else {
            return Explanation(
                problem: "Nothing was typed: Windows' login screen on \(machine) did not give a text box the keyboard "
                    + "within \(bound).",
                suggestion: "Try again.", kind: .temporary)
        }
        return Explanation(
            problem: "Nothing was typed: another control of Windows' login screen on \(machine) kept the keyboard for "
                + "\(bound), as the message that a password is incorrect does.",
            suggestion: "Dismiss it at the machine's window or with keys, then type again.", kind: .temporary)
    }

    private static func fragmentedDiskWhileRunning(_ machine: String, extents: Int, step: FragmentedDiskStep)
        -> Explanation
    {
        let doing =
            switch step {
            case .snapshot: "A snapshot of \(machine)"
            case .clone: "A clone of \(machine)"
            case .deleteSnapshot: "Deleting a snapshot of \(machine)"
            }
        let pieces = extents.formatted(.number.locale(Locale(identifier: "en_US")))
        return Explanation(
            problem: "\(doing) while Windows runs can stall it: its disk image is in \(pieces) pieces on the Mac. "
                + "After about 40 seconds Windows reports read errors, and it can stop with a blue screen.",
            suggestion: "Shut it down and compact its disk first, or go ahead anyway.",
            actions: [.compactDisk(machine: machine), .goAheadWhileRunning(machine: machine, step)], kind: .temporary)
    }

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
        case .export: "exporting its disk needs \(gigabytes(bytes))"
        case .move: "moving the machine there needs about \(gigabytes(bytes))"
        }
    }

    private static func filling(_ purpose: SpacePurpose, file: InstallationFileKind?) -> String {
        switch purpose {
        case .creation where file == .machine: "OSMates converted the machine's disk"
        case .creation: file == nil ? "OSMates downloaded the image" : "OSMates copied the installation file"
        case .compaction: "the disk was compacted"
        case .memory: "the machine's memory was saved"
        case .start: "the machine started"
        case .clone: "the machine was cloned"
        case .snapshot: "the snapshot was taken"
        case .diskGrowth: "the machine's disk grew"
        case .export: "its disk was exported"
        case .move: "OSMates copied the machine there"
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

    static func names(_ names: [String]) -> String {
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    private static func screen(of machine: String?) -> String {
        machine.map { "\($0)'s screen" } ?? "the guest's screen"
    }

    private static func display(of machine: String?) -> String {
        machine.map { "\($0)'s display" } ?? "The machine's display"
    }

    private static func nobodySignedIn(at machine: String?, agentSaid reason: String?) -> HostText {
        guard let reason else { return "Nobody is signed in at \(host: screen(of: machine))." }
        return "Nobody is signed in at \(host: screen(of: machine)) (the guest agent said \(guest: ending(reason)))."
    }

    private static func ending(_ text: String) -> String {
        text.hasSuffix(".") ? String(text.dropLast()) : text
    }

    // A network library machines name is theirs, with its record's settings when it has fixed addresses.
    private static func nameTaken(_ network: NetworkSpec, machines: [String]) -> Explanation {
        guard network.isPlain || !machines.isEmpty else {
            return Explanation(
                problem: "“\(network.name)” runs with settings of its own, from a machine started from a spec file.",
                suggestion: "Give this network another name, or stop the machine that runs it.", kind: .wrongInput)
        }
        let kind = network.mode.label
        let problem =
            machines.isEmpty
            ? "“\(network.name)” is a \(kind) network that runs now."
            : "“\(network.name)” is a \(kind) network, which \(names(machines)) \(machines.count == 1 ? "uses" : "use")."
        return Explanation(
            problem: problem, suggestion: "Choose it as a \(kind) network, or give this network another name.",
            kind: .wrongInput)
    }

    private static func usbNotNow(_ machine: String, _ availability: USBAvailability) -> Explanation {
        let problem = "\(machine) takes no USB device now. \(availability.sentence)"
        switch availability {
        case .notRunning:
            return Explanation(
                problem: problem, actions: [.start(machine: machine, withoutNetwork: false, queue: false)],
                kind: .wrongInput)
        case .notNow, .ready:
            return Explanation(problem: problem, kind: .temporary)
        case .refused(let refusal):
            return Explanation(
                problem: problem, actions: refusal.waitsForRestart ? [.shutDown(machine: machine)] : [],
                kind: .wrongInput)
        case .unavailable, .needsMacOS:
            return Explanation(problem: problem)
        }
    }

    private static func nothingToStartFrom(_ machine: String, disc: String?, reason: DiscRefusal?) -> Explanation {
        let insert: [RecoveryAction] = [.insertDisc(machine: machine)]
        guard let disc, let reason else {
            let madeFrom = disc.map { "Insert \($0), which it was made from, or another ISO to install from" }
            return Explanation(
                problem: "\(machine) has nothing to start from: its disk has no boot loader and its disc drive is "
                    + "empty.",
                suggestion: (madeFrom ?? "Insert the ISO to install from") + ", then start it.", actions: insert,
                kind: .wrongInput)
        }
        return Explanation(
            problem: "\(machine) has nothing to start from: its disk has no boot loader, and the disc in its drive did "
                + "not open. \(reason.sentence(name: disc))",
            suggestion: reason == .missing
                ? "Put it back, or insert another ISO to install from, then start it."
                : "Or insert another ISO to install from, then start it.",
            actions: insert, kind: reason.isTemporary ? .temporary : .wrongInput)
    }

    private static func discNotNow(_ machine: String, _ reason: DiscNotNow) -> Explanation {
        switch reason {
        case .suspended:
            Explanation(
                problem: "\(machine) is suspended, and its saved memory holds its disc drive as it was.",
                suggestion: "Start it, or start it from its disk, which discards its saved memory, to change its disc.",
                actions: [
                    .start(machine: machine, withoutNetwork: false, queue: false), .startFromDisk(machine: machine),
                ],
                kind: .temporary)
        case .paused: waits("\(machine) is paused.", "Resume it, then change its disc.")
        case .starting: waits("\(machine) is starting.", "Wait until it runs, then change its disc.")
        case .stopping: waits("\(machine) is stopping.", "Wait until it is shut down, then change its disc.")
        case .creating: waits("\(machine) is being created, with its installation's discs.", "Wait for it.")
        case .fromSpecFile:
            Explanation(
                problem: "\(machine) runs from a spec file, which keeps no disc for its next start: its disc changes "
                    + "only while it runs.",
                suggestion: "Put the disc in its spec file's discDrives, or start it and insert the disc.",
                kind: .wrongInput)
        case .atStart:
            Explanation(
                problem: "\(machine) takes a disc at its start: a Linux machine without a display that started "
                    + "without one has no USB controller for it.",
                suggestion: "Shut it down, insert the disc, then start it.", actions: [.shutDown(machine: machine)],
                kind: .temporary)
        case .changing: waits("Another change of \(machine)'s disc is under way.", "Wait for it, then try again.")
        }
    }

    private static func templateRefused(_ machine: String, _ reason: TemplateRefusal) -> Explanation {
        switch reason {
        case .running:
            Explanation(
                problem: "\(machine) runs, and only a shut-down machine becomes a template.",
                suggestion: "Shut it down first.", actions: [.shutDown(machine: machine)])
        case .suspended:
            Explanation(
                problem: "\(machine) is suspended, and a template keeps no saved memory.",
                suggestion: "Resume it and shut it down, or discard its saved memory, first.")
        case .temporary:
            Explanation(
                problem: "\(machine) is temporary: it is deleted once it stops.",
                suggestion: "Make a template from a machine that stays.", kind: .wrongInput)
        case .owned:
            Explanation(
                problem: "\(machine) belongs to a program on this Mac, and stops when that program exits.",
                suggestion: "Make a template from a machine no program owns.", kind: .wrongInput)
        }
    }

    private static func recoveryRefused(_ machine: String, _ reason: RecoveryRefusal) -> Explanation {
        switch reason {
        case .notMacOS(let system):
            Explanation(
                problem: "\(machine) runs \(system.spoken), and only a macOS machine starts in macOS Recovery.",
                kind: .wrongInput)
        case .running:
            Explanation(
                problem: "\(machine) runs, and only a shut-down machine starts in macOS Recovery.",
                suggestion: "Shut it down first.", actions: [.shutDown(machine: machine)])
        case .suspended:
            Explanation(
                problem: "\(machine) is suspended, with its memory saved, and only a shut-down machine starts in macOS "
                    + "Recovery.",
                suggestion: "Start it in macOS Recovery from its disk, which discards the saved memory.",
                actions: [.startFromDisk(machine: machine, inRecovery: true)])
        case .waitsForAgent:
            Explanation(
                problem: "\(machine)'s guest agent doesn't run in macOS Recovery, so a start there waits only until "
                    + "the machine runs.",
                kind: .wrongInput)
        }
    }

    // The guest's words in it stay guest pieces (ADR-0133).
    private static func explain(_ problem: MacOSUpdateProblem, of machine: String) -> Explanation {
        switch problem {
        case .notMacOS, .temporary, .noSuchUpdate, .upgrade, .notASystemUpdate, .noAccount:
            Explanation(problem: problem.text(machine: machine), kind: .wrongInput)
        case .noAgent:
            Explanation(
                problem: problem.text(machine: machine), suggestion: "Wait for the machine to finish starting.",
                kind: .temporary)
        case .updating:
            Explanation(
                problem: problem.text(machine: machine), suggestion: "Wait for that update to end.", kind: .temporary)
        case .versionUnknown, .listingFailed:
            Explanation(
                problem: problem.text(machine: machine), suggestion: "Try again in a few minutes.", kind: .temporary)
        case .notSaved:
            Explanation(
                problem: problem.text(machine: machine), suggestion: "Try again once the machine can be saved.")
        case .installFailed:
            Explanation(problem: problem.text(machine: machine))
        }
    }

    // The guest's words in it stay guest pieces; each says what changed and the person's way on (ADR-0172).
    private static func explain(_ problem: FirmwareUpdateProblem, of machine: String) -> Explanation {
        let text = problem.text(machine: machine)
        switch problem {
        case .notWindowsOnTheEngine, .temporary, .codeSize, .storeLayout:
            return Explanation(problem: text, kind: .wrongInput)
        case .running:
            return Explanation(problem: text, actions: [.shutDown(machine: machine)], kind: .wrongInput)
        case .updating:
            return Explanation(problem: text, suggestion: "Wait for that update to end.", kind: .temporary)
        case .notSaved:
            return Explanation(problem: text, suggestion: "Try again once the machine can be saved.")
        case .agentSilent:
            return Explanation(
                problem: text,
                suggestion: "If BitLocker protects C:, start the machine, suspend BitLocker in Windows (Control Panel, "
                    + "BitLocker Drive Encryption, Suspend protection) and shut Windows down before an update without "
                    + "asking Windows, or Windows asks for its 48-digit recovery key at the next start.",
                actions: [
                    .updateFirmwareWithoutAgent(machine: machine),
                    .start(machine: machine, withoutNetwork: false, queue: false),
                ])
        case .stopCode:
            return Explanation(
                problem: text,
                suggestion: "Start the machine and let Windows recover from its stop code, then update again.",
                actions: [
                    .start(machine: machine, withoutNetwork: false, queue: false),
                    .updateFirmwareWithoutAgent(machine: machine),
                ])
        case .preBootScreen:
            return Explanation(
                problem: text,
                suggestion: "Start the machine and unlock the drive, suspend BitLocker in Windows (Control Panel, "
                    + "BitLocker Drive Encryption, Suspend protection), shut Windows down, then update without asking "
                    + "Windows.",
                actions: [
                    .start(machine: machine, withoutNetwork: false, queue: false),
                    .updateFirmwareWithoutAgent(machine: machine),
                ])
        case .notSuspended:
            return Explanation(
                problem: text,
                suggestion: "Suspend BitLocker in Windows and shut it down, then update without asking Windows.",
                actions: [
                    .start(machine: machine, withoutNetwork: false, queue: false),
                    .updateFirmwareWithoutAgent(machine: machine),
                ])
        case .didNotBoot(let snapshot, _):
            return Explanation(
                problem: text,
                suggestion: "Revert to that snapshot, which has the old firmware. A recovery key saved to a Microsoft "
                    + "account is at aka.ms/myrecoverykey.",
                actions: [
                    .revert(machine: machine, snapshot: snapshot),
                    .start(machine: machine, withoutNetwork: false, queue: false),
                ])
        case .notResumed:
            return Explanation(
                problem: text,
                suggestion: "Start the machine and resume BitLocker in Windows (Control Panel, BitLocker Drive "
                    + "Encryption, Resume protection).",
                actions: [.start(machine: machine, withoutNetwork: false, queue: false)])
        case .notFinished(let snapshot, let updated, let suspended, _):
            let start = RecoveryAction.start(machine: machine, withoutNetwork: false, queue: false)
            return Explanation(
                problem: text,
                suggestion: suspended
                    ? "Start the machine: Windows resumes BitLocker at that start by itself. If it still says "
                        + "protection is suspended, resume it in Windows (Control Panel, BitLocker Drive Encryption, "
                        + "Resume protection)." : nil,
                actions: (suspended || updated ? [start] : [])
                    + (updated ? [.revert(machine: machine, snapshot: snapshot)] : []))
        }
    }

    private static func waits(_ problem: String, _ suggestion: String? = nil) -> Explanation {
        Explanation(problem: problem, suggestion: suggestion, kind: .temporary)
    }

    private static func waits(_ problem: HostText) -> Explanation {
        Explanation(problem: problem, kind: .temporary)
    }

    private static func said(_ problem: String) -> Explanation {
        Explanation(problem: problem)
    }

    private static func said(_ problem: HostText) -> Explanation {
        Explanation(problem: problem)
    }

    // Problem and suggestion apart; neither names an OSMates command, flag, tool or argument (ADR-0104 point 2). A
    // reason that may be the guest agent's, or wraps an error of unknown origin, is a guest piece whoever wrote it
    // (ADR-0102).
    private var words: Explanation {
        switch self {
        case .invalidSpecification(let reason):
            Self.said("The virtual machine specification is invalid: \(reason)")
        case .alreadyRunning(let id):
            Self.said("Virtual machine \(id) is already running.")
        case .unknownMachine(let id):
            Self.said("There is no virtual machine \(id).")
        case .workerNotReady(let id):
            Self.waits("Virtual machine \(id) is still starting.", "Try again in a moment.")
        case .machineStopping(let id):
            Self.said("Virtual machine \(id) is stopping.")
        case .machinePaused(let id, let detail, let reason):
            Self.waits("Virtual machine \(id) is paused: \(Self.ending(detail)).", Self.whilePaused(reason))
        case .notPausedByPerson(let id, let reason):
            Self.said("Virtual machine \(id) cannot resume while \(reason).")
        case .notPaused(let id):
            Self.said("Virtual machine \(id) is not paused.")
        case .networkUnavailable(let machine, let problem):
            problem.explanation(machine: machine)
        case .previousWorkerRunning(let name, let worker):
            Self.waits(
                "The worker of \(name)'s last run (process \(worker)) has not ended yet.", "Try again in a moment.")
        case .launchFailed(let reason):
            Self.said("The worker could not be launched: \(reason)")
        case .installationFailed(let reason):
            Self.said("The installation failed: " + reason)
        case .displayUnavailable(let id):
            Self.said("Virtual machine \(id) has no display.")
        case .invalidInput(let reason):
            Self.said("The input is invalid: \(reason)")
        case .controlFailed(let reason):
            Self.said("The worker could not carry out the request: \(guest: reason)")
        case .unknownImage(let image):
            Explanation(
                problem: "There is no image named \"\(image)\".",
                suggestion: "Give one of OSMates' images, the path of an arm64 disk image, or its https URL.",
                actions: [.listImages])
        case .noSuchMachine(let name):
            Self.said("There is no machine with the name, host name or identifier \"\(name)\".")
        case .machineExists(let name):
            Explanation(
                problem: "Another machine is named \"\(name)\".", suggestion: "Choose a different name.",
                kind: .wrongInput)
        case .invalidMachineName(let problem):
            Explanation(problem: problem.description, kind: .wrongInput)
        case .ambiguousMachine(let reference, let matches):
            Explanation(
                problem: "\"\(reference)\" names \(matches.count) machines: "
                    + matches.map { "\($0.name) (\($0.id)\($0.fromSpecFile ? ", from a spec file" : ""))" }
                    .joined(separator: " and ") + ".",
                suggestion: "Name one by its identifier.", kind: .wrongInput)
        case .machineRunning(let name):
            Explanation(problem: "\(name) is running.", suggestion: "Stop it first.")
        case .machineNotRunning(let name):
            Explanation(
                problem: "\(name) is not running.", suggestion: "Start it first.",
                actions: [.start(machine: name, withoutNetwork: false, queue: false)])
        case .imageUnavailable(let reason):
            Self.said("The image is unavailable: \(reason)")
        case .storageFailed(let reason):
            Self.said("The machine's files could not be changed: \(reason)")
        case .noSuchSnapshot(let name):
            Self.said("There is no snapshot named \"\(name)\".")
        case .snapshotFailed(let reason):
            Self.said("The snapshot could not be taken: \(reason)")
        case .memoryNotSaved(let name, let reason):
            Explanation(
                problem: "\(name)'s memory cannot be saved: \(Self.ending(reason)).",
                suggestion: "A snapshot without memory can be taken.", actions: [.snapshotWithoutMemory(machine: name)])
        case .invalidGuestRequest(let reason):
            Self.said("The request to the guest is invalid: \(reason)")
        case .guestAgentUnavailable(let reason):
            Self.said("The guest agent is unavailable: \(guest: reason)")
        case .guestRequestFailed(let reason):
            Self.said("The guest agent could not carry out the request: \(guest: reason)")
        case .guestAgentBusy(let reason):
            Self.waits("The guest agent is busy: \(guest: reason)")
        case .noSuchGuestProcess(let process):
            Self.said(
                "The guest has no process \(guest: process); it ended and was released, or the guest restarted.")
        case .guestInputClosed:
            Self.said("The program no longer reads its input.")
        case .guestOutputDiscarded(let available):
            Self.said("That output was already read and discarded; it is available from offset \(available).")
        case .guestFeatureUnavailable(let reason):
            Self.said("The guest cannot do that: \(guest: reason)")
        // `vm sign-in` refuses a Linux guest, whose desktop signs in by itself at its start (ADR-0136): a login screen
        // stays until a restart, and nobody yet is most often the seconds before the autologin.
        case .guestNotSignedIn(let machine, nil, let reason, .linux, true):
            Explanation(
                problem: Self.nobodySignedIn(at: machine, agentSaid: reason),
                suggestion: "Restart the machine: its desktop signs in by itself when it starts.")
        case .guestNotSignedIn(let machine, nil, let reason, .linux, false):
            Explanation(
                problem: Self.nobodySignedIn(at: machine, agentSaid: reason),
                suggestion: "Try again in a few seconds: its desktop signs in by itself once the machine has started. "
                    + "Restart the machine if nobody signs in.",
                kind: .temporary)
        case .guestNotSignedIn(let machine, nil, let reason, _, _):
            Explanation(
                problem: Self.nobodySignedIn(at: machine, agentSaid: reason), suggestion: "Sign in first.",
                actions: machine.map { [.signIn(machine: $0, locked: false)] } ?? [])
        case .guestNotSignedIn(let machine, let user?, _, _, _):
            Explanation(
                problem: "Another account than the one the program names is signed in at "
                    + "\(host: Self.screen(of: machine)): \(guest: user).",
                suggestion: "Name the account signed in, or sign in as the program's at the machine's window.")
        case .guestScreenLocked(let machine, let user, let system):
            Explanation(
                problem: "\(host: machine.map { "\($0)'s screen" } ?? "The guest's screen") is locked with "
                    + "\(guest: user) signed in, and the guest refuses the request until it is unlocked.",
                suggestion: system == .linux ? "Unlock it at the machine's window." : "Sign in to unlock it.",
                actions: system == .linux ? [] : machine.map { [.signIn(machine: $0, locked: true)] } ?? [])
        case .guestPromptShows(let machine, let user):
            Explanation(
                problem: "A User Account Control prompt shows at \(host: Self.screen(of: machine)), which no program "
                    + "of the signed-in account, \(guest: user), can read.",
                suggestion: "Answer it at the machine's window, or with keys.")
        case .loginScreenKeptKeys(let machine, let focus, let seconds):
            Self.loginScreenKeptKeys(machine, focus: focus, seconds: seconds)
        case .guestAccessibilityNotAllowed(let pane):
            Explanation(
                problem: "macOS in this machine has not allowed OSMates Agent to use accessibility features.",
                suggestion: "A person at the machine's window allows it once: in macOS's request if it shows, "
                    + "otherwise in \(MacAccessibilityPane.path(of: pane)), by turning on OSMates Agent. Clones of the "
                    + "machine keep it.")
        case .staleElement(let ref, let reason):
            Explanation(
                problem: "Element \(host: ref) is no longer in the guest's accessibility tree: "
                    + "\(guest: Self.ending(reason)).",
                suggestion: "Read the elements again.")
        case .noSuchElementRead(let read):
            Explanation(
                problem: "Element read \(host: read) cannot be compared with: a machine keeps its last "
                    + "\(AccessibilityReadLimits.kept) element reads, each for the session that made it, until 10 "
                    + "minutes pass without an element request, its display changes size or its guest agent connects "
                    + "again.",
                suggestion: "Read the elements again without naming an earlier read.")
        case .noSuchJob(let job):
            Self.said("There is no job \(job); jobs are kept for an hour after they end, and until osmatesd restarts.")
        case .jobCancelled(let job):
            Self.said("Job \(job) was cancelled.")
        case .noSuchRecording(let recording):
            Self.said("There is no recording \(recording); each is kept 14 days.")
        case .noPassword(let machine):
            Explanation(
                problem: "OSMates has no password for \(machine).",
                suggestion: "Give OSMates the password of the machine's account.",
                actions: [.setPassword(machine: machine)])
        case .clipboardChanged:
            Explanation(problem: "The guest's clipboard changed while it was read.", suggestion: "Read it again.")
        case .clipboardLeftOut(let reason):
            Self.said(reason)
        case .clipboardWithheld(let reason):
            Self.said("The guest's clipboard holds \(reason), which OSMates does not read to agents or the CLI.")
        case .clipboardNotOnThisGuest(let reason):
            Self.said(reason)
        case .shortcutsNotOnThisGuest(let reason):
            Self.said(reason)
        case .soundNotOnThisMachine(let reason):
            Self.said(reason)
        case .videoRefused(let reason):
            Self.said("The machine's display cannot be recorded as a video: \(reason)")
        case .invalidShare(let reason):
            Self.said(reason)
        case .shareUnavailable(let reason):
            Self.said("The share is unavailable: \(reason)")
        case .insufficientSpace(let needed, let available, let volume, let purpose):
            Explanation(
                problem: "\(volume) has \(Self.gigabytes(available)) free"
                    + "\(purpose.isFree ? ", not counting purgeable space," : ",") "
                    + "and \(Self.use(of: needed, for: purpose)).",
                suggestion: "Free \(Self.gigabytes(needed - min(needed, available))) on \(volume), then try again.")
        case .creationExists(let name, interrupted: true):
            Explanation(
                problem: "\(name) was being created when it stopped.", suggestion: "Resume it, or delete it.",
                actions: [.resumeCreation(name: name, file: nil), .delete(name: name)])
        case .creationExists(let name, interrupted: false):
            Explanation(problem: "\(name) is being created.", suggestion: "Wait for it, or stop creating it.")
        case .installationFileNeeded(let file, let creation, let kind):
            Explanation(
                problem:
                    "osmatesd needs \(file) again: it stopped while it read the file, or the image cache lost what "
                    + "it unpacked.",
                suggestion: "Hand the file over again to resume.",
                actions: [.resumeCreation(name: creation, file: kind ?? .iso)])
        case .imageChecksumRequired(let offered):
            Explanation(
                problem: MachineRequestProblem(.image, .checksumRequired(offered: offered)).description,
                kind: .wrongInput)
        case .unsupportedImage(let problem):
            Explanation(problem: "The disk image cannot make a machine. \(problem)", kind: .wrongInput)
        case .imageChanged(let name):
            Explanation(
                problem: "\(name) changed while OSMates read it.",
                suggestion: "Hand it over again once nothing writes to it.", kind: .wrongInput)
        case .guestAgentNeverAnswered(let machine, let system, let imported):
            Self.said(
                "\(machine): \(imported ? AgentDisc.neverAnsweredHint(for: system) : CloudInitSeed.neverAnsweredHint)")
        case .importRefused(let problem):
            problem.explanation
        case .exportRefused(let problem):
            problem.explanation
        case .invalidEgressRule(let rule, let reason):
            Explanation(
                problem: "\(rule) is not an egress rule: \(reason).",
                suggestion: "Write it as [tcp |udp ]destination[:ports], as example.com or tcp host:8080.",
                kind: .wrongInput)
        case .noEgressLog(let machine):
            Explanation(
                problem: "\(machine) has no egress log: OSMates keeps one only while a machine's network access is "
                    + "limited.",
                kind: .wrongInput)
        case .egressAllowlistNeedsSpec(let machine):
            Explanation(
                problem: "\(machine) runs from a spec file outside OSMates' filter, and an allowlist takes a restart "
                    + "that only its spec file can give it.",
                suggestion:
                    "Put egress in its spec file and start \(machine) again to limit it to allowed destinations.",
                kind: .wrongInput)
        case .machineRequestRefused(let problem):
            Explanation(problem: problem.description, kind: .wrongInput)
        case .networkNameTaken(let network, let machines):
            Self.nameTaken(network, machines: machines)
        case .fixedAddressRefused(let refusal):
            refusal.explanation
        case .fragmentedDiskWhileRunning(let machine, let extents, let step):
            Self.fragmentedDiskWhileRunning(machine, extents: extents, step: step)
        case .discHeldByGuest(let machine, let disc, let system, let change):
            Explanation(
                problem: "\(machine)'s guest holds \(disc) in drive \(change.drive) and did not let it go within "
                    + "\(Int(DiscDrive.guestWait / .seconds(1))) seconds.",
                suggestion: (system == .windows
                    ? "Eject it in Windows, or close what reads it"
                    : "Unmount it in the guest") + ", then try again; or take it out anyway, as a program reading it "
                    + "then loses it.",
                actions: [.changeDiscAnyway(machine: machine, change.forced)], kind: .temporary)
        case .discUnavailable(let disc, let reason):
            Explanation(problem: reason.sentence(name: disc), kind: reason.isTemporary ? .temporary : .wrongInput)
        case .discNotNow(let machine, let reason):
            Self.discNotNow(machine, reason)
        case .noDiscDrive(let machine, let drive, let required):
            Explanation(
                problem: required
                    ? "Drive \(drive) of \(machine) holds OSMates' own disc, which stays in."
                    : "\(machine) has no disc drive \(drive).",
                kind: .wrongInput)
        case .nothingToStartFrom(let machine, let disc, let reason):
            Self.nothingToStartFrom(machine, disc: disc, reason: reason)
        case .usbDeviceRefused(let machine, let device, let reason, let remembered):
            Explanation(
                problem: "\(machine) does not take \(device): \(reason.reason).",
                suggestion: remembered
                    ? "It remembers \(device) now: shut it down and start it again, and the device goes in once it "
                        + "runs." : nil,
                actions: remembered ? [.shutDown(machine: machine)] : [], kind: .wrongInput)
        case .usbDeviceNotAttached(let machine, let device, let reason):
            Explanation(
                problem: "\(device) did not go into \(machine): \(reason.reason).",
                kind: reason == .inUse || reason == .notReady ? .temporary : .failed)
        case .noSuchUSBDevice(let device, let given):
            Explanation(
                problem: given.isEmpty
                    ? "No USB device is given to OSMates, so \(device) is not there."
                    : "\(device) is not among the USB devices given to OSMates: \(given.joined(separator: ", ")).",
                suggestion: USBDeviceListing.accessoriesMenu, kind: .wrongInput)
        case .usbDeviceNotRemembered(let machine, let device, let remembered):
            Explanation(
                problem: remembered.isEmpty
                    ? "\(machine) has no USB device \(device), and remembers none."
                    : "\(machine) has no USB device \(device) attached or remembered; it remembers "
                        + remembered.joined(separator: ", ") + ".",
                kind: .wrongInput)
        case .ambiguousUSBDevice(let device, let serials):
            Explanation(
                problem: "\(serials.count) devices given to OSMates are \(device).",
                suggestion: "Name one by its serial: "
                    + serials.map { $0.isEmpty ? "none" : $0 }.joined(separator: ", ") + ".",
                kind: .wrongInput)
        case .usbNotNow(let machine, let availability):
            Self.usbNotNow(machine, availability)
        case .machineOffline(let machine, let volume):
            Explanation(
                problem: "\(machine) is on \(volume), which isn't attached.",
                suggestion: "Attach \(volume) to use \(machine).", kind: .temporary)
        case .volumeRefused(let problem):
            problem.explanation
        case .machineBeingMoved(let name, let job):
            Self.waits("\(name) is moving to another volume (job \(job)).", "Wait for it, or cancel it.")
        case .imageCacheRefused(let problem):
            problem.explanation
        case .machineIsTemplate(let name):
            Explanation(
                problem: "\(name) is a template, which never starts or changes: the machines made from it share its "
                    + "disk.",
                suggestion: "Make a machine from it and use that, or turn \(name) back into a machine first.",
                kind: .wrongInput)
        case .templateRefused(let name, let reason):
            Self.templateRefused(name, reason)
        case .notATemplate(let name):
            Explanation(problem: "\(name) is not a template.", kind: .wrongInput)
        case .imageTransfer(let problem):
            problem.explanation
        case .macOSUpdate(let machine, let problem):
            Self.explain(problem, of: machine)
        case .firmwareUpdate(let machine, let problem):
            Self.explain(problem, of: machine)
        case .identifierNotKept(let name, .notMacOS):
            Explanation(
                problem: "\(name) isn't a macOS machine: only a macOS clone keeps its source's machine identifier.",
                suggestion: "Clone it with a new identifier.", kind: .wrongInput)
        case .identifierNotKept(let name, .notMadeYet):
            Explanation(
                problem: "\(name) has no machine identifier yet: its first start makes one.",
                suggestion: "Start \(name) once and shut it down, then clone it.",
                actions: [.start(machine: name, withoutNetwork: false, queue: false)], kind: .wrongInput)
        case .machineIdentifierInUse(let name, let running):
            Explanation(
                problem: "\(name) can't start while \(running) runs: they have the same machine identifier, and a "
                    + "second copy running at once would get a new identity.",
                suggestion: "Shut down \(running), then start \(name).", actions: [.shutDown(machine: running)],
                kind: .temporary)
        case .noAgentTemplate:
            Explanation(
                problem: "There is no template for agents yet, which a machine is cloned from when no source is named.",
                suggestion: "Name a machine to clone, or ask the person to make it: their first run that names no "
                    + "machine makes it, in about a minute.",
                kind: .wrongInput)
        case .agentSandbox(let machine, let refused):
            Explanation(
                problem: "\(machine) is an agent sandbox, which never \(refused).",
                suggestion: "Clone the machine it came from without the agent-sandbox preset for a machine that can.",
                kind: .wrongInput)
        case .managedByOrganization(let refusal):
            Explanation(
                problem: refusal.description,
                suggestion: "Ask your organization's administrator, who sets it in a configuration profile.")
        case .noSuchCredential(let name):
            Explanation(problem: "There is no credential named \"\(name)\".", kind: .wrongInput)
        case .credentialExists(let name):
            Explanation(
                problem: "A credential named \"\(name)\" already exists.",
                suggestion: "Choose another name, or change that credential.", kind: .wrongInput)
        case .invalidCredential(let reason):
            Explanation(problem: reason, kind: .wrongInput)
        case .credentialNotGranted(let credential, let machine):
            Explanation(problem: "Credential \"\(credential)\" is not granted to \(machine).", kind: .wrongInput)
        case .credentialKeychainFailed(let reason):
            Self.said("The Keychain refused the credential: \(reason)")
        case .credentialNeedsAllowlist(let machine):
            Explanation(
                problem: "\(machine) has Open network access on Apple Virtualization, where its connections don't "
                    + "pass through OSMates, so no credential works there.",
                suggestion:
                    "Set its network access to Allowed Destinations Only, allowing the credential's hosts, then "
                    + "grant the credential again.",
                kind: .wrongInput)
        case .credentialHostNotAllowed(let host, let machine):
            Explanation(
                problem: "\(machine)'s network access doesn't allow \(host), where the credential goes.",
                suggestion: "Allow \(host) in its network access, then try again.", kind: .wrongInput)
        case .openAccessWithCredentials(let machine, let credentials):
            Self.openAccess(machine, credentials: credentials)
        case .credentialsStillGranted(let machine):
            Explanation(
                problem: "\(machine) still has credentials granted, which need the authority in its trust.",
                suggestion: "Revoke them first, then remove the authority.", kind: .wrongInput)
        case .credentialTrustUnavailable(let machine, let reason):
            Self.said("\(host: machine) can't trust OSMates' credential authority: \(guest: reason)")
        case .mediaUnreadable(let reason):
            Self.said("The installation file cannot be read: \(reason)")
        case .diskBeingCompacted(let name, let job):
            Self.waits("\(name)'s disk is being compacted (job \(job)).", "Wait for it, or cancel it.")
        case .machineBeingReverted(let name):
            Self.waits("\(name) is being reverted to a snapshot.", "Wait for it.")
        case .machineBeingDeleted(let name):
            Self.said("\(name) is being deleted.")
        case .compactingRunningMachine(let name):
            Explanation(
                problem: "\(name) runs, and a disk is compacted only while its machine is stopped.",
                suggestion: "Shut it down first.", actions: [.shutDown(machine: name)])
        case .diskNotGrowable(let name, let error):
            Self.said(error.description(of: name))
        case .diskGrowsWhileStopped(let name):
            Explanation(
                problem: "\(name) runs, and a disk grows only while its machine is stopped.",
                suggestion: "Shut it down first.", actions: [.shutDown(machine: name)])
        case .diskBeingGrown(let name, let job):
            Self.waits("\(name)'s disk is growing (job \(job)).", "Wait for it, or cancel it.")
        case .diskLayoutNotGrowable(let name, let reason):
            Self.said("\(name)'s disk cannot grow: \(reason).")
        case .diskGrowthNeedsClones(let name, let volume):
            Self.said("\(name)'s disk grows only on a volume that can clone files, and \(volume) cannot.")
        case .installationEnded(let reason):
            Self.said("osmatesd does not take the installation back: \(reason).")
        case .sshUnavailable(let reason):
            Self.said(reason)
        case .guestAgentSilent(let silence):
            Self.waits(silence.text)
        case .guestAgentStalled(let machine, let program, let pid, let silence, let capped):
            Self.said(Self.stalled(machine: machine, program: program, pid: pid, silence: silence, capped: capped))
        // OSMates words it from what it saw of the guest, and the program's name is the caller's, but the case does not
        // say whose words its reason holds.
        case .guestProcessLost(let reason):
            Self.said(HostText(guest: reason))
        case .displayNotDrawn(let reason):
            Self.said(reason)
        case .frameOutdated(let machine, let frame, let width, let height, let isResizing):
            Explanation(
                problem: isResizing
                    ? "\(Self.display(of: machine)) is changing size, so points read from frame \(frame) may land "
                        + "elsewhere."
                    : "\(Self.display(of: machine)) is not as it was at frame \(frame): "
                        + "it has shown another size since, or the machine started again. It shows \(width) x \(height) now.",
                suggestion: "Take a new screenshot and read the coordinates from it.",
                actions: machine.map { [.captureScreen(machine: $0)] } ?? [], kind: .wrongInput)
        case .workerNotAnswering(let machine, let call, let after, let worker, let isInput):
            Self.said(
                "The worker of \(machine) did not answer \(call) within \(after.spoken)"
                    + (isInput ? ", and may still deliver it" : "") + Self.workerLog(worker) + ".")
        case .inputNotSent(let machine, let unanswered, let worker):
            Self.said(
                "The worker of \(machine) has not answered an earlier input for \(unanswered.spoken), so this input "
                    + "was not sent" + Self.workerLog(worker) + ".")
        case .invalidForward(let reason):
            Self.said(reason)
        case .forwardUnavailable(let reason):
            Self.said(HostText(guest: reason))
        case .guestConnectFailed(let failure, let reason):
            Self.said("The guest agent could not connect (\(host: failure.rawValue)): \(guest: reason)")
        case .noSuchGuestTunnel(let reason):
            Self.said(
                "The guest agent no longer holds the tunnel and says \(guest: Self.ending(reason)): it or the guest "
                    + "restarted, or its memory was restored.")
        case .sshHostKeyChanged(let name):
            Explanation(
                problem: "The host key of \(name) is not the one pinned at its first connection, so ssh refuses it.",
                suggestion: "If the guest's keys were made again, as by a revert to a snapshot from before they were, "
                    + "accept its new key.",
                actions: [.renewHostKey(machine: name)])
        case .sshHostKeysUnreadable(let name, let reason):
            Explanation(
                problem: "The host keys pinned for \(name) cannot be read, so ssh is refused: \(Self.ending(reason)).",
                suggestion: "Accept the keys its guest reports now as its new host key.",
                actions: [.renewHostKey(machine: name)])
        case .settingOutOfRange(let reason):
            Self.said(reason)
        case .settingNeedsStoppedMachine(let name):
            Explanation(
                problem:
                    "\(name)'s processors, memory, processor name, network, Rosetta, 3D acceleration and Secure Boot "
                    + "change only while it is shut down.",
                suggestion: "Shut it down first.", actions: [.shutDown(machine: name)])
        case .ambiguousSnapshot(let name, let ids):
            Self.said(
                "\(ids.count) snapshots are named \"\(name)\"; name one by its identifier: "
                    + ids.map(\.uuidString).joined(separator: ", ") + ".")
        case .snapshotNameInUse(let name):
            Self.said("A snapshot of this machine is named \"\(name)\" already.")
        case .sessionSnapshotChanged(let machine, let latest):
            Explanation(
                problem: "Nothing was undone: \(machine)'s latest agent session snapshot is now “\(latest)”, not the "
                    + "one you confirmed.",
                suggestion: "Undo the session again to go back to “\(latest)”.", kind: .wrongInput)
        case .workspaceRefused(let reason):
            Self.said(HostText(guest: reason))
        case .noWorkspace(let name):
            Explanation(
                problem: "\(name) has no workspace.", suggestion: "Copy one in first.",
                actions: [.pushWorkspace(machine: name)])
        case .gitUnavailable:
            Explanation(
                problem: "The folder is a git work tree, and this Mac has no git.",
                suggestion: "Install the Command Line Tools with xcode-select --install, or Xcode.")
        case .machineSuspended(let name):
            Explanation(
                problem: "\(name) is suspended, with its memory saved.",
                suggestion: "A start resumes it; a start from its disk discards the saved memory.",
                actions: [.start(machine: name, withoutNetwork: false, queue: false), .startFromDisk(machine: name)])
        case .recoveryRefused(let name, let reason):
            Self.recoveryRefused(name, reason)
        case .cannotSuspend(let name, let reason):
            Self.said("\(name) cannot be suspended: \(reason).")
        case .suspensionUnreadable(let name, let reason):
            Explanation(
                problem: "\(name) is suspended, but its saved memory cannot be resumed: \(Self.ending(reason)).",
                suggestion: "Start it from its disk, which discards the saved memory.",
                actions: [.startFromDisk(machine: name)])
        case .suspensionNotRestored(let name, let engine, let savedOn?, let runningOn?, let reason)
        where savedOn != runningOn:
            Explanation(
                problem:
                    "\(name) stays suspended: its saved memory did not load (\(Self.ending(reason))). It was saved "
                    + "on macOS \(savedOn), and this Mac now runs \(runningOn); "
                    + (engine == .virtualization
                        ? "Apple Virtualization does not load memory saved before some updates."
                        : "memory saved before some macOS updates may not load."),
                suggestion: "Start it from its disk, which discards the saved memory.",
                actions: [.startFromDisk(machine: name)])
        case .suspensionNotRestored(let name, _, _, _, let reason):
            Explanation(
                problem: "\(name) stays suspended: its saved memory did not load (\(Self.ending(reason))).",
                suggestion: "Start it again, or start it from its disk, which discards the saved memory.",
                actions: [.start(machine: name, withoutNetwork: false, queue: false), .startFromDisk(machine: name)])
        case .hardwareModelUnsupported(let name, let installedOn, let runningOn):
            Self.unsupportedModel(name, installedOn: installedOn, runningOn: runningOn)
        case .rosettaNotOnThisMachine(let reason):
            Self.said(reason)
        case .secureBootNeedsSignedLoader(let loader):
            Explanation(
                problem: SecureBootError.unsignedLoader(loader).description,
                suggestion: "Make the machine with Secure Boot off. The image stays in the cache, so the next try "
                    + "starts at once.",
                kind: .wrongInput)
        case .rosettaNeededBySavedMemory(let name, let availability):
            Explanation(
                problem: "\(name)'s saved memory has Rosetta, which this Mac doesn't have now: "
                    + "\(availability.reason ?? "it isn't available").",
                suggestion: "Start it from its disk.",
                actions: [.startFromDisk(machine: name)])
        case .updatePending(let holders):
            Self.waits(
                "OSMates was updated, and the earlier osmatesd still runs \(holders).",
                "Open OSMates to finish the update.")
        case .otherBuild(let identity):
            Self.waits("\(identity) is another build of OSMates than this program's.")
        case .serviceUnreachable(let reason):
            Explanation(
                problem: "osmatesd cannot be reached: \(guest: Self.ending(reason)).",
                suggestion: "Open OSMates if it is not open, then try again.")
        case .machineInUse(let name, let holder):
            Explanation(
                problem: "\(name) runs in a worker of OSMates \(holder.build ?? "of another build") (process "
                    + "\(holder.pid)).",
                suggestion: "Suspend it or quit its window, then start it.")
        case .auditUnavailable(let reason):
            Self.said(
                "osmatesd cannot record this in its audit trail (\(reason)), so agents' requests are refused until it "
                    + "can.")
        case .remoteUnavailable(let reason):
            Self.said("Remote is unavailable: \(reason).")
        case .remoteTokenRefused:
            Explanation(
                problem: "The client's token isn't one made on this Mac, or it was revoked or has expired.",
                suggestion: "Make a token in Settings > Remote and give it to the client.")
        case .deviceNotAllowed(let reason):
            Explanation(
                problem: "The other Mac isn't allowed: \(guest: Self.ending(reason)).",
                suggestion: "Pair the two Macs again from Settings > Remote on the Mac that has the machines.")
        case .deviceProtocolMismatch(let update):
            Explanation(
                problem: "The two Macs run versions of OSMates that can't connect to each other.",
                suggestion: "Update OSMates on \(update), then try again.")
        case .remoteViewUnavailable(let machine, let reason):
            Self.remoteView(machine, reason)
        case .macOSMachineLimit(let machine, let running, let othersHoldSlots, let canWait):
            Self.macOSLimit(machine, running: running, othersHoldSlots: othersHoldSlots, canWait: canWait)
        case .editionRequired(let feature, let entitlement):
            Explanation(
                problem: "\(feature.activity) needs OSMates \(feature.edition.title). \(entitlement.standing)",
                suggestion: Self.toGetPro(entitlement, for: feature.edition), actions: Self.editionActions(entitlement))
        case .accountUnavailable:
            Explanation(
                problem: "This copy of OSMates has no account sign-in.",
                suggestion: "The official app from osmates.com signs in.", actions: [.openPage(.plans)])
        case .accountSignInFailed(let problem):
            Self.signInFailed(problem)
        case .accountUnreachable:
            Self.waits(
                "OSMates couldn't reach the account service. This Mac keeps what the account last said until it runs "
                    + "out.",
                "Check the Mac's internet connection, then try again.")
        case .accountKeychainUnavailable:
            Self.waits(
                "The login keychain is locked, or won't give OSMates this Mac's sign-in without asking.",
                "Log in at the Mac once, or use an activation file, which needs no keychain.")
        case .accountMacLimit(let holders):
            Explanation(
                problem: Self.macsInUse(holders), suggestion: "Remove one of them from the account, then try again.",
                actions: [.accountSettings])
        case .accountMacHeldOffline(let name, let until):
            Explanation(
                problem: "\(guest: name) can't be removed from the account until "
                    + "\(host: until.formatted(.iso8601.year().month().day())), when its activation file runs out.",
                suggestion: "Remove it after that day.")
        case .accountSignInRequired:
            Explanation(
                problem: "This Mac isn't signed in to an account.", suggestion: "Sign in, then try again.",
                actions: [.accountSettings])
        case .accountFileRefused(let problem):
            Self.fileRefused(problem)
        case .installationMediaRefused(let creation, let file, let problem):
            problem.explanation(file: file, creation: creation)
        case .notTypeable(let refusal, nil):
            Self.notTyped(refusal)
        // OSMates cannot type the password there, and macOS gives no way to change the login window's layout from
        // outside (ADR-0125).
        case .notTypeable(let refusal, _?) where refusal.isMacOS:
            Explanation(
                problem: Self.notTyped(refusal).problem, suggestion: "Sign in at the machine's window.",
                kind: .wrongInput)
        case .notTypeable(.unknownLayout(let installed), _?):
            Explanation(
                problem: Self.notTyped(.unknownLayout(installed: installed)).problem,
                suggestion:
                    "Sign in to Windows yourself, or switch its keyboard back to the one it was installed with.",
                kind: .wrongInput)
        // US key positions, on either system.
        case .notTypeable(.password(layout: nil), let machine?):
            Explanation(
                problem: Self.notTyped(.password(layout: nil)).problem,
                suggestion: "Change the machine's password to one a US keyboard types, then give OSMates the new one.",
                actions: [.setPassword(machine: machine)], kind: .wrongInput)
        case .notTypeable(let refusal, let machine?):
            Explanation(
                problem: Self.notTyped(refusal).problem,
                suggestion: "Change the password in Windows to one its keyboard types, then give OSMates the new one.",
                actions: [.setPassword(machine: machine)], kind: .wrongInput)
        case .restoreImageRefused(let creation, let file, let problem):
            problem.explanation(file: file, creation: creation)
        case .volumeFilled(let volume, let purpose, let creation, let file):
            Explanation(
                problem: "\(volume) filled up while \(Self.filling(purpose, file: file)).",
                suggestion: "Free space on \(volume), then try again.",
                actions: creation.map { [.resumeCreation(name: $0, file: file)] } ?? [])
        case .notPermitted(let denial):
            AgentSessionWords.notPermitted(denial)
        case .approvalPending(let ticket):
            AgentSessionWords.approvalPending(ticket)
        case .approvalRefused(let summary, let until):
            AgentSessionWords.approvalRefused(summary, until: until)
        case .approvalExpired(let summary):
            AgentSessionWords.approvalExpired(summary)
        case .controlHeld(let holder, let until):
            AgentSessionWords.controlHeld(by: holder, until: until)
        case .controlPausedByPerson(let machine, let since, let interrupted):
            AgentSessionWords.controlPausedByPerson(machine, since: since, interruptedInput: interrupted)
        case .controlEnded(let machine, let interrupted):
            AgentSessionWords.controlEnded(machine, interruptedInput: interrupted)
        case .controlRefusedForMicrophone(let machine):
            AgentSessionWords.controlRefusedForMicrophone(machine)
        case .notThisSessionsProcess(let process):
            AgentSessionWords.notThisSessionsProcess(process)
        case .notThisSessionsJob(let job):
            AgentSessionWords.notThisSessionsJob(job)
        }
    }

    private static func whilePaused(_ reason: PauseReason?) -> String {
        switch reason {
        case .volumeFull?, .volumeLow?:
            "It continues by itself once the volume has room; try again then."
        case .tpmStateUnsaved?:
            "It continues by itself once its TPM can save its state; try again then."
        case .person?:
            "Resume it, then try again."
        case .hostAsleep?:
            "It continues by itself once the Mac is awake; try again then."
        case nil:
            "Try again once it continues."
        }
    }

    private static func notTyped(_ refusal: TypingRefusal) -> Explanation {
        switch refusal {
        case .character(let character, let layout):
            let on = layout.map { "the guest's keyboard layout (\($0.id))" } ?? "a US keyboard layout"
            return Explanation(
                problem: "Nothing was typed: \(Self.shown(character)) cannot be typed on \(on) with one key.",
                suggestion: refusal.isMacOS
                    ? "Paste the text, or switch the machine's Input menu to a Latin layout such as ABC."
                    : "Paste the text instead.",
                kind: .wrongInput)
        case .password(let layout):
            let on = layout.map { "the guest's keyboard layout (\($0.id))" } ?? "a US keyboard layout"
            return Explanation(
                problem: "Nothing was typed: the password has a character that cannot be typed on \(on) with one key.",
                suggestion: "Change the password to one the keyboard types.", kind: .wrongInput)
        case .unknownLayout(.macOS(let installed)):
            return Explanation(
                problem: "Nothing was typed: the guest agent did not say which keyboard layout macOS uses, and its "
                    + "set-up chose \(installed).",
                suggestion: "Paste the text, or try again once the agent answers.", kind: .wrongInput)
        case .unknownLayout(.windows(let installed)):
            let name = WindowsKeyboards.keyboard(installed)?.name ?? installed
            return Explanation(
                problem: "Nothing was typed: the guest cannot tell its keyboard layout, and Windows was installed with "
                    + "the \(name) keyboard (\(installed)).",
                suggestion: "Paste the text instead.", kind: .wrongInput)
        case .unknownLayout(.linux(let installed)):
            return Explanation(
                problem: "Nothing was typed: the guest agent did not say which keyboard layout Linux uses, and its "
                    + "cloud-init was given \(installed); OSMates types only on the US layout there.",
                suggestion: "Paste the text, or try again once the agent answers.", kind: .wrongInput)
        case .linuxLayout(let layout):
            return Explanation(
                problem: "Nothing was typed: Linux in the guest uses the keyboard layout \(guest: layout), and OSMates "
                    + "types only on the US layout there.",
                suggestion: "Paste the text, or set the guest's layout to us with localectl.", kind: .wrongInput)
        case .tooLong(let duration, let layout):
            let on = layout.map { " on the guest's keyboard layout (\($0.id))" } ?? ""
            return Explanation(
                problem: "Nothing was typed: typing this takes \(duration.spoken)\(on), more than the "
                    + "\(InputAction.maximumTypingDuration.spoken) a request may type.",
                suggestion: "Type it in parts, or paste it.", kind: .wrongInput)
        case .inputMethod(let source):
            return Explanation(
                problem: "Nothing was typed: macOS in the guest types through the input method \(guest: source), which "
                    + "turns keys into other text.",
                suggestion: "Paste the text, or choose a keyboard layout in the machine's Input menu.",
                kind: .wrongInput)
        case .layoutNotOnThisMac(let layout):
            return Explanation(
                problem: "Nothing was typed: this Mac lacks \(guest: layout), the keyboard layout macOS in the guest "
                    + "uses, so OSMates cannot tell its keys.",
                suggestion: "Paste the text, or switch the machine's Input menu to a layout from Apple.",
                kind: .wrongInput)
        case .loginWindow(let installed):
            return Explanation(
                problem: "Nothing was typed: the machine shows its login window, whose keyboard OSMates cannot read, "
                    + "and its set-up chose \(installed).",
                suggestion: "Sign in at the machine's window.", kind: .wrongInput)
        }
    }

    // A character as a person reads it, and its code point when it does not show.
    private static func shown(_ character: String) -> String {
        guard let scalar = character.unicodeScalars.first else { return "\"\"" }
        let code = String(format: "U+%04X", scalar.value)
        return scalar.properties.isWhitespace || scalar.properties.generalCategory == .format
            ? code : "\"\(character)\" (\(code))"
    }

    // OSMates waits only behind its own machines: nothing tells when another app's stop.
    private static func macOSLimit(_ machine: String, running: [String], othersHoldSlots: Bool, canWait: Bool)
        -> Explanation
    {
        let limit = "Apple Virtualization runs at most two macOS machines at once"
        guard othersHoldSlots else {
            let during = running.isEmpty ? "" : " while \(names(running)) run"
            return Explanation(
                problem: "\(machine) cannot start\(during): \(limit).",
                suggestion: "Shut one of them down, or wait for one to stop.",
                actions: canWait && !running.isEmpty
                    ? [.start(machine: machine, withoutNetwork: false, queue: true)] : [],
                kind: .temporary)
        }
        let besides = running.isEmpty ? "" : ", besides \(names(running))"
        return Explanation(
            problem: "\(machine) cannot start: \(limit), and another app, or OSMates in another user's session, runs "
                + "macOS machines\(besides).",
            suggestion: "Stop that app's macOS machines, then start \(machine) again.", kind: .temporary)
    }

    // A refusal for the edition offers the plans and the Mac's account, nothing else; the account first when the Mac
    // had Pro or Team (ADR-0164).
    public static func editionActions(_ entitlement: Entitlement) -> [RecoveryAction] {
        entitlement.lapse == nil ? [.openPage(.plans), .accountSettings] : [.accountSettings, .openPage(.plans)]
    }

    // What turns the feature on, without a word about price; the settings stay meanwhile (ADR-0164 point 9).
    static func toGetPro(_ entitlement: Entitlement, for edition: Edition = .pro) -> String {
        switch (entitlement.lapse, entitlement.basis) {
        case (.ended?, _): "Its settings stay, and renewing \(edition.title) turns it on again."
        case (.unconfirmed?, _), (.unreadable?, _):
            "Its settings stay, and it works again once OSMates confirms the Mac's account."
        case (.releaseAfterUpdates?, _):
            "Its settings stay. A release from before that date turns it on, and a renewal gives Pro to releases "
                + "dated from the day you pay."
        case (.releaseBetweenUpdates?, _), (.releaseBeforeListedUpdates?, _):
            "Its settings stay. Renewing doesn't change this release, and a later one dated within the current year of "
                + "updates turns it on."
        // The account has Pro or Team and gives this Mac none of it, so the step is the account's, never a plan.
        case (.macLimit(let holders)?, _): "Its settings stay, and it works again \(Self.onceAMacIsRemoved(holders))."
        case (.removedFromAccount?, _): "Its settings stay, and it works again once this Mac signs in again."
        case (.accountLocked?, _): "Its settings stay, and it works again once the account is unlocked."
        case (nil, .builtFromSource): "OSMates \(edition.title) comes with the app from osmates.com."
        case (nil, _): edition == .team ? "OSMates Team adds it." : "OSMates Pro and Team add it."
        }
    }

    private static func onceAMacIsRemoved(_ holders: [String]) -> String {
        holders.isEmpty
            ? "once one of the account's Macs is removed"
            : "once one of the account's Macs is removed: \(alternatives(holders))"
    }

    // Each Mac reports its own name to the account service.
    private static func macsInUse(_ holders: [String]) -> HostText {
        let named = holders.map { HostText(guest: $0) }
        guard let last = named.last else { return "The account's Macs are all in use." }
        guard named.count > 1 else { return "The account's Mac is in use: \(last)." }
        return "The account's \(named.count) Macs are in use: \(named.dropLast().joined(separator: ", ")) and \(last)."
    }

    private static func alternatives(_ names: [String]) -> String {
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " or " + last
    }

    private static func signInFailed(_ problem: AccountSignInProblem) -> Explanation {
        let again = "Sign in again."
        return switch problem {
        case .denied:
            Explanation(
                problem: "The sign-in was refused on the account's page.",
                suggestion: "Sign in again if you started it.")
        case .expired: Explanation(problem: "The sign-in wasn't finished within 10 minutes.", suggestion: again)
        case .cancelled: Explanation(problem: "The sign-in was cancelled.")
        case .notOpen:
            Explanation(
                problem: "That sign-in isn't open any more: it ended, or osmatesd started again since.",
                suggestion: again)
        case .callbackRefused:
            Explanation(
                problem: "The browser's answer isn't the one to the sign-in this Mac started, so OSMates ignored it.",
                suggestion: "Sign in again from this Mac.")
        case .refused(let code):
            Explanation(problem: "The account service refused the sign-in (\(code)).", suggestion: again)
        case .unreachable:
            Self.waits(
                "The sign-in couldn't reach the account service.",
                "Check the Mac's internet connection, then sign in again.")
        }
    }

    private static func fileRefused(_ problem: AccountFileProblem) -> Explanation {
        let make = "Make one for this Mac's machine ID on your TablePro Account, in Devices > Create offline file."
        return switch problem {
        case .otherMac:
            Explanation(
                problem: "The activation file was made for another Mac.", suggestion: make,
                actions: [.accountSettings], kind: .wrongInput)
        case .expired(let date):
            Explanation(
                problem: "The activation file expired on \(date.formatted(.iso8601.year().month().day())).",
                suggestion: make, actions: [.accountSettings], kind: .wrongInput)
        case .damaged:
            Explanation(
                problem: "The activation file is damaged: its signature or its form doesn't check out.",
                suggestion: "Download it again from your TablePro Account.", kind: .wrongInput)
        case .notOSMates:
            Explanation(
                problem: "The file isn't an OSMates activation file.",
                suggestion: "Import the file your TablePro Account makes in Devices > Create offline file.",
                kind: .wrongInput)
        }
    }

    // No step of OSMates' fixes it, and System Settings' panes are no action (ADR-0104). A Mac older than the one the
    // machine was installed on may lack its model; a newer or the same may run on other hardware (ADR-0132).
    private static func unsupportedModel(_ machine: String, installedOn: String?, runningOn: String?)
        -> Explanation
    {
        var problem = "\(machine) can't start: this Mac doesn't run the Mac hardware model it was installed with."
        let update = "Update this Mac in System Settings > General > Software Update."
        let elsewhere = "\(machine) on the Mac it was installed on, or make a new macOS machine here."
        guard let installedOn, let runningOn else {
            return Explanation(problem: problem, suggestion: "\(update) If it's up to date, start \(elsewhere)")
        }
        if installedOn != runningOn {
            problem += " It was installed on macOS \(installedOn), and this Mac runs macOS \(runningOn)."
        }
        let isOlder =
            version(of: runningOn).compare(version(of: installedOn), options: .numeric) == .orderedAscending
        return Explanation(problem: problem, suggestion: isOlder ? update : "Start \(elsewhere)")
    }

    // "27.0.1" of "27.0.1 (26A434)".
    private static func version(of system: String) -> String {
        String(system.prefix { $0 != " " })
    }
}

extension VirtualMachineStatus {
    // Why a request that needs the machine running is refused while it is suspended, naming how it resumes or its
    // memory is discarded (ADR-0064). One whose suspension cannot be read is listed without it, with that refusal.
    public var suspendedRefusal: Explanation? {
        guard state == .suspended else { return nil }
        if suspension == nil, let failure { return failure }
        return ServiceError.machineSuspended(name).explanation
    }
}
