import Foundation
import OSMatesApplication
import OSMatesDomain

// One sample of each ServiceError case, for the tests that hold every explanation to the text rule (ADR-0104). A new
// case breaks `kind(of:)` until it has a kind, and the kind breaks `sample(of:)` until it has a sample.
public enum ServiceErrorSamples {
    public enum Kind: CaseIterable, Sendable {
        case invalidSpecification, alreadyRunning, unknownMachine, workerNotReady, machineStopping, machinePaused
        case notPausedByPerson, notPaused, machineSuspended, cannotSuspend, suspensionUnreadable, networkUnavailable
        case previousWorkerRunning, launchFailed, installationFailed, displayUnavailable, invalidInput, controlFailed
        case unknownImage, noSuchMachine, machineExists, machineRunning, imageUnavailable, storageFailed
        case noSuchSnapshot, snapshotFailed, memoryNotSaved, invalidGuestRequest, guestAgentUnavailable
        case guestRequestFailed, guestAgentBusy, noSuchGuestProcess, guestInputClosed, guestOutputDiscarded
        case guestFeatureUnavailable, guestNotSignedIn, guestNotSignedInAsAnother, guestScreenLocked
        case guestPromptShows, guestAccessibilityNotAllowed, staleElement, noSuchJob, noSuchRecording, noPassword
        case clipboardChanged, clipboardLeftOut, clipboardWithheld, clipboardNotOnThisGuest, shortcutsNotOnThisGuest
        case invalidShare, shareUnavailable, insufficientSpace, creationExists, creationInProgress
        case installationFileNeeded, mediaUnreadable, imageChecksumRequired, unsupportedImage, imageChanged
        case guestAgentNeverAnswered, diskBeingCompacted, machineBeingReverted, machineBeingDeleted
        case compactingRunningMachine, diskNotGrowable, diskGrowsWhileStopped, diskBeingGrown, diskLayoutNotGrowable
        case diskGrowthNeedsClones, installationEnded, sshUnavailable, sshHostKeyChanged, sshHostKeysUnreadable
        case settingOutOfRange, soundNotOnThisMachine, videoRefused
        case settingNeedsStoppedMachine, ambiguousSnapshot, snapshotNameInUse, guestAgentSilent, guestAgentStalled
        case guestProcessLost, displayNotDrawn, frameOutdated, frameOutdatedWhileResizing, workerNotAnswering
        case inputNotSent, notPermitted, approvalPending
        case approvalRefused, approvalExpired, controlHeld, controlPausedByPerson, controlEnded, controlEndedAsItStarted
        case notThisSessionsProcess, notThisSessionsJob, invalidForward, forwardUnavailable, guestConnectFailed
        case noSuchGuestTunnel, workspaceRefused, noWorkspace, gitUnavailable, updatePending, otherBuild
        case machineInUse, auditUnavailable, macOSMachineLimit, macOSMachineLimitElsewhere
        case installationMediaRefused, restoreImageRefused, volumeFilled, suspensionNotRestored, notTypeable
        case notTypeableOnMacOS, notTypeableInputMethod, notTypeableLayoutNotOnThisMac, notTypeableUnknownMacLayout
        case notTypeableLoginWindow, notTypeableSigningInToMacOS
        case suspensionNotRestoredAfterUpdate, suspensionNotRestoredOnTheEngine
        case hardwareModelUnsupported, hardwareModelUnsupportedOnAnOlderMac, hardwareModelUnsupportedOnANewerMac
        case rosettaNotOnThisMachine, rosettaNeededBySavedMemory
    }

    public static var all: [ServiceError] { Kind.allCases.map(sample(of:)) }

    // The cases only an agent's session gets, which keep their tool names (ADR-0104 point 2).
    public static func isAgentSessionOnly(_ error: ServiceError) -> Bool {
        switch error {
        case .notPermitted, .approvalPending, .approvalRefused, .approvalExpired, .controlHeld,
            .controlPausedByPerson, .controlEnded, .notThisSessionsProcess, .notThisSessionsJob:
            true
        default:
            false
        }
    }

    // The user names the agent reported, which only the guest's words carry.
    public static let user = "alice"
    static let machine = "mac3"
    static let id = VirtualMachineID()
    static let job = JobID()
    static let frame = FrameID(epoch: DisplayEpoch(rawValue: 0x5e0c_9b21), number: 1287)
    static let silence = GuestSilence(agentSilentFor: .seconds(40), quietFor: .seconds(30), answeredSinceStart: true)
    static let problem = HostNetworkProblem(
        step: .startMachine, cause: .noAnswer(afterMilliseconds: 15000),
        firewall: ["Firewall is disabled. (State = 0)"],
        internet: .through(HostRoute(interface: "en0", isTunnel: false)),
        systemChange: HostSystemChange(
            from: HostSystem(version: "27.0", build: "26A428"), to: HostSystem(version: "27.0.1", build: "26A434")))

    public static func kind(of error: ServiceError) -> Kind {
        switch error {
        case .invalidSpecification: .invalidSpecification
        case .alreadyRunning: .alreadyRunning
        case .unknownMachine: .unknownMachine
        case .workerNotReady: .workerNotReady
        case .machineStopping: .machineStopping
        case .machinePaused: .machinePaused
        case .notPausedByPerson: .notPausedByPerson
        case .notPaused: .notPaused
        case .machineSuspended: .machineSuspended
        case .cannotSuspend: .cannotSuspend
        case .suspensionUnreadable: .suspensionUnreadable
        case .networkUnavailable: .networkUnavailable
        case .previousWorkerRunning: .previousWorkerRunning
        case .launchFailed: .launchFailed
        case .installationFailed: .installationFailed
        case .displayUnavailable: .displayUnavailable
        case .invalidInput: .invalidInput
        case .controlFailed: .controlFailed
        case .unknownImage: .unknownImage
        case .noSuchMachine: .noSuchMachine
        case .machineExists: .machineExists
        case .machineRunning: .machineRunning
        case .imageUnavailable: .imageUnavailable
        case .storageFailed: .storageFailed
        case .noSuchSnapshot: .noSuchSnapshot
        case .snapshotFailed: .snapshotFailed
        case .memoryNotSaved: .memoryNotSaved
        case .invalidGuestRequest: .invalidGuestRequest
        case .guestAgentUnavailable: .guestAgentUnavailable
        case .guestRequestFailed: .guestRequestFailed
        case .guestAgentBusy: .guestAgentBusy
        case .noSuchGuestProcess: .noSuchGuestProcess
        case .guestInputClosed: .guestInputClosed
        case .guestOutputDiscarded: .guestOutputDiscarded
        case .guestFeatureUnavailable: .guestFeatureUnavailable
        case .guestNotSignedIn(_, nil, _): .guestNotSignedIn
        case .guestNotSignedIn: .guestNotSignedInAsAnother
        case .guestScreenLocked: .guestScreenLocked
        case .guestPromptShows: .guestPromptShows
        case .guestAccessibilityNotAllowed: .guestAccessibilityNotAllowed
        case .staleElement: .staleElement
        case .noSuchJob: .noSuchJob
        case .noSuchRecording: .noSuchRecording
        case .noPassword: .noPassword
        case .clipboardChanged: .clipboardChanged
        case .clipboardLeftOut: .clipboardLeftOut
        case .clipboardWithheld: .clipboardWithheld
        case .clipboardNotOnThisGuest: .clipboardNotOnThisGuest
        case .shortcutsNotOnThisGuest: .shortcutsNotOnThisGuest
        case .soundNotOnThisMachine: .soundNotOnThisMachine
        case .videoRefused: .videoRefused
        case .invalidShare: .invalidShare
        case .shareUnavailable: .shareUnavailable
        case .insufficientSpace: .insufficientSpace
        case .creationExists(_, true): .creationExists
        case .creationExists: .creationInProgress
        case .installationFileNeeded: .installationFileNeeded
        case .mediaUnreadable: .mediaUnreadable
        case .imageChecksumRequired: .imageChecksumRequired
        case .unsupportedImage: .unsupportedImage
        case .imageChanged: .imageChanged
        case .guestAgentNeverAnswered: .guestAgentNeverAnswered
        case .diskBeingCompacted: .diskBeingCompacted
        case .machineBeingReverted: .machineBeingReverted
        case .machineBeingDeleted: .machineBeingDeleted
        case .compactingRunningMachine: .compactingRunningMachine
        case .diskNotGrowable: .diskNotGrowable
        case .diskGrowsWhileStopped: .diskGrowsWhileStopped
        case .diskBeingGrown: .diskBeingGrown
        case .diskLayoutNotGrowable: .diskLayoutNotGrowable
        case .diskGrowthNeedsClones: .diskGrowthNeedsClones
        case .installationEnded: .installationEnded
        case .sshUnavailable: .sshUnavailable
        case .sshHostKeyChanged: .sshHostKeyChanged
        case .sshHostKeysUnreadable: .sshHostKeysUnreadable
        case .settingOutOfRange: .settingOutOfRange
        case .settingNeedsStoppedMachine: .settingNeedsStoppedMachine
        case .ambiguousSnapshot: .ambiguousSnapshot
        case .snapshotNameInUse: .snapshotNameInUse
        case .guestAgentSilent: .guestAgentSilent
        case .guestAgentStalled: .guestAgentStalled
        case .guestProcessLost: .guestProcessLost
        case .displayNotDrawn: .displayNotDrawn
        case .frameOutdated(_, _, _, _, true): .frameOutdatedWhileResizing
        case .frameOutdated: .frameOutdated
        case .workerNotAnswering: .workerNotAnswering
        case .inputNotSent: .inputNotSent
        case .notPermitted: .notPermitted
        case .approvalPending: .approvalPending
        case .approvalRefused: .approvalRefused
        case .approvalExpired: .approvalExpired
        case .controlHeld: .controlHeld
        case .controlPausedByPerson: .controlPausedByPerson
        case .controlEnded(_, true): .controlEnded
        case .controlEnded: .controlEndedAsItStarted
        case .notThisSessionsProcess: .notThisSessionsProcess
        case .notThisSessionsJob: .notThisSessionsJob
        case .invalidForward: .invalidForward
        case .forwardUnavailable: .forwardUnavailable
        case .guestConnectFailed: .guestConnectFailed
        case .noSuchGuestTunnel: .noSuchGuestTunnel
        case .workspaceRefused: .workspaceRefused
        case .noWorkspace: .noWorkspace
        case .gitUnavailable: .gitUnavailable
        case .updatePending: .updatePending
        case .otherBuild: .otherBuild
        case .machineInUse: .machineInUse
        case .auditUnavailable: .auditUnavailable
        case .macOSMachineLimit(_, _, false, _): .macOSMachineLimit
        case .macOSMachineLimit: .macOSMachineLimitElsewhere
        case .installationMediaRefused: .installationMediaRefused
        case .notTypeable(let refusal, _?) where refusal.isMacOS: .notTypeableSigningInToMacOS
        case .notTypeable(.inputMethod, _): .notTypeableInputMethod
        case .notTypeable(.layoutNotOnThisMac, _): .notTypeableLayoutNotOnThisMac
        case .notTypeable(.loginWindow, _): .notTypeableLoginWindow
        case .notTypeable(let refusal, _) where refusal.isMacOS:
            if case .unknownLayout = refusal { .notTypeableUnknownMacLayout } else { .notTypeableOnMacOS }
        case .notTypeable: .notTypeable
        case .restoreImageRefused: .restoreImageRefused
        case .volumeFilled: .volumeFilled
        case .suspensionNotRestored(_, .hypervisor, let savedOn, let runningOn, _) where savedOn != runningOn:
            .suspensionNotRestoredOnTheEngine
        case .suspensionNotRestored(_, _, let savedOn, let runningOn, _) where savedOn != runningOn:
            .suspensionNotRestoredAfterUpdate
        case .suspensionNotRestored: .suspensionNotRestored
        case .hardwareModelUnsupported(_, let installedOn?, let runningOn?):
            version(of: runningOn).compare(version(of: installedOn), options: .numeric) == .orderedAscending
                ? .hardwareModelUnsupportedOnAnOlderMac : .hardwareModelUnsupportedOnANewerMac
        case .hardwareModelUnsupported: .hardwareModelUnsupported
        case .rosettaNotOnThisMachine: .rosettaNotOnThisMachine
        case .rosettaNeededBySavedMemory: .rosettaNeededBySavedMemory
        }
    }

    private static func version(of system: String) -> String {
        String(system.prefix { $0 != " " })
    }

    public static func sample(of kind: Kind) -> ServiceError {
        switch kind {
        case .invalidSpecification: .invalidSpecification("the spec names no disk")
        case .alreadyRunning: .alreadyRunning(id)
        case .unknownMachine: .unknownMachine(id)
        case .workerNotReady: .workerNotReady(id)
        case .machineStopping: .machineStopping(id)
        case .machinePaused:
            .machinePaused(
                id, PauseReason.volumeLow(path: "/Volumes/Data", resumesAt: 20 << 30).description,
                reason: .volumeLow(path: "/Volumes/Data", resumesAt: 20 << 30))
        case .notPausedByPerson: .notPausedByPerson(id, "the volume holding /Volumes/Data is full")
        case .notPaused: .notPaused(id)
        case .machineSuspended: .machineSuspended(machine)
        case .cannotSuspend: .cannotSuspend(machine, reason: "a temporary machine ends when it stops")
        case .suspensionUnreadable: .suspensionUnreadable(machine, reason: "its record is not JSON")
        case .networkUnavailable: .networkUnavailable(machine: machine, problem)
        case .previousWorkerRunning: .previousWorkerRunning(machine, worker: 4242)
        case .launchFailed: .launchFailed("the worker application is missing.")
        case .installationFailed: .installationFailed("macOS was not installed in time.")
        case .displayUnavailable: .displayUnavailable(id)
        case .invalidInput: .invalidInput("a key name is empty.")
        case .controlFailed: .controlFailed("the machine did not stop.")
        case .unknownImage: .unknownImage("debian-99")
        case .noSuchMachine: .noSuchMachine(machine)
        case .machineExists: .machineExists(machine)
        case .machineRunning: .machineRunning(machine)
        case .imageUnavailable: .imageUnavailable("HTTP 404 from cloud.debian.org")
        case .storageFailed: .storageFailed("the bundle is read-only.")
        case .noSuchSnapshot: .noSuchSnapshot("before-update")
        case .snapshotFailed: .snapshotFailed("the volume is full.")
        case .memoryNotSaved: .memoryNotSaved(machine, reason: "the guest drives a USB device")
        case .invalidGuestRequest: .invalidGuestRequest("the path is relative.")
        case .guestAgentUnavailable: .guestAgentUnavailable("it did not answer within 60 seconds")
        case .guestRequestFailed: .guestRequestFailed("access denied")
        case .guestAgentBusy: .guestAgentBusy("an update is being written")
        case .noSuchGuestProcess: .noSuchGuestProcess("17")
        case .guestInputClosed: .guestInputClosed
        case .guestOutputDiscarded: .guestOutputDiscarded(available: 4096)
        case .guestFeatureUnavailable: .guestFeatureUnavailable("no graphical session")
        case .guestNotSignedIn: .guestNotSignedIn(machine: machine, atScreen: nil, reason: "no one is signed in")
        case .guestNotSignedInAsAnother: .guestNotSignedIn(machine: machine, atScreen: user, reason: nil)
        case .guestScreenLocked: .guestScreenLocked(machine: machine, user: user)
        case .guestPromptShows: .guestPromptShows(machine: machine, user: user)
        case .guestAccessibilityNotAllowed: .guestAccessibilityNotAllowed(.accessibility)
        case .staleElement: .staleElement(ref: "kqzxw41", reason: "the window closed")
        case .noSuchJob: .noSuchJob(job.description)
        case .noSuchRecording: .noSuchRecording("r-1")
        case .noPassword: .noPassword(machine: machine)
        case .clipboardChanged: .clipboardChanged
        case .clipboardLeftOut: .clipboardLeftOut("The image is over the clipboard's limits.")
        case .clipboardWithheld: .clipboardWithheld("text copied on the Mac")
        case .clipboardNotOnThisGuest: .clipboardNotOnThisGuest("macOS guests share no clipboard with the Mac yet.")
        case .shortcutsNotOnThisGuest: .shortcutsNotOnThisGuest("macOS machines have no keyboard shortcut style.")
        case .soundNotOnThisMachine: .soundNotOnThisMachine(SoundError.notOnThisEngine.description)
        case .videoRefused: .videoRefused("This Mac has no hardware HEVC encoder, which a recording's video needs.")
        case .invalidShare: .invalidShare("The folder is OSMates' own.")
        case .shareUnavailable: .shareUnavailable("the folder is gone")
        case .insufficientSpace:
            .insufficientSpace(needed: 20 << 30, available: 12 << 30, volume: "Macintosh HD", purpose: .start)
        case .creationExists: .creationExists(machine, interrupted: true)
        case .creationInProgress: .creationExists(machine, interrupted: false)
        case .installationFileNeeded: .installationFileNeeded(file: "win.iso", creation: "win", kind: .iso)
        case .mediaUnreadable: .mediaUnreadable("it is a folder")
        case .imageChecksumRequired: .imageChecksumRequired(offered: URL(string: "https://example.org/SHA256SUMS"))
        case .unsupportedImage: .unsupportedImage(.vmdk)
        case .imageChanged: .imageChanged("disk.qcow2")
        case .guestAgentNeverAnswered: .guestAgentNeverAnswered(machine: machine)
        case .diskBeingCompacted: .diskBeingCompacted(machine, job: job)
        case .machineBeingReverted: .machineBeingReverted(machine)
        case .machineBeingDeleted: .machineBeingDeleted(machine)
        case .compactingRunningMachine: .compactingRunningMachine(machine)
        case .diskNotGrowable: .diskNotGrowable(machine, .notWholeMiB)
        case .diskGrowsWhileStopped: .diskGrowsWhileStopped(machine)
        case .diskBeingGrown: .diskBeingGrown(machine, job: job)
        case .diskLayoutNotGrowable: .diskLayoutNotGrowable(machine, reason: "its last partition is not APFS")
        case .diskGrowthNeedsClones: .diskGrowthNeedsClones(machine, volume: "Scratch")
        case .installationEnded: .installationEnded("mac3's creation ended")
        case .sshUnavailable: .sshUnavailable("mac3 has no SSH host keys.")
        case .sshHostKeyChanged: .sshHostKeyChanged(machine)
        case .sshHostKeysUnreadable: .sshHostKeysUnreadable(machine: machine, reason: "its file is not JSON")
        case .settingOutOfRange: .settingOutOfRange("A machine has 1 to 8 CPUs.")
        case .settingNeedsStoppedMachine: .settingNeedsStoppedMachine(machine)
        case .ambiguousSnapshot: .ambiguousSnapshot("daily", [UUID(), UUID()])
        case .snapshotNameInUse: .snapshotNameInUse("daily")
        case .guestAgentSilent: .guestAgentSilent(silence)
        case .guestAgentStalled:
            .guestAgentStalled(machine: machine, program: "make", pid: 812, silence: silence, capped: false)
        case .guestProcessLost: .guestProcessLost("the guest restarted")
        case .displayNotDrawn: .displayNotDrawn("macOS draws nothing of the window while it is hidden.")
        case .frameOutdated:
            .frameOutdated(machine: machine, frame: frame, width: 1920, height: 1200, isResizing: false)
        case .frameOutdatedWhileResizing:
            .frameOutdated(machine: machine, frame: frame, width: 1920, height: 1200, isResizing: true)
        case .workerNotAnswering:
            .workerNotAnswering(machine: machine, call: "the stop", after: .seconds(10), worker: 4242, isInput: false)
        case .inputNotSent: .inputNotSent(machine: machine, earlierUnansweredFor: .seconds(40), worker: 4242)
        case .notPermitted: .notPermitted(PermissionDenial(operation: "deleting a machine", reason: .personOnly))
        case .approvalPending:
            .approvalPending(ApprovalTicket(id: ApprovalID(), summary: "delete mac3", expiresAt: .distantFuture))
        case .approvalRefused: .approvalRefused("delete mac3", until: .distantFuture)
        case .approvalExpired: .approvalExpired("delete mac3")
        case .controlHeld: .controlHeld(by: "claude-code", until: .distantFuture)
        case .controlPausedByPerson: .controlPausedByPerson(machine: machine, since: .now, interruptedInput: false)
        case .controlEnded: .controlEnded(machine: machine, interruptedInput: true)
        case .controlEndedAsItStarted: .controlEnded(machine: machine, interruptedInput: false)
        case .notThisSessionsProcess: .notThisSessionsProcess("17")
        case .notThisSessionsJob: .notThisSessionsJob(job.description)
        case .invalidForward: .invalidForward("Port 0 is not a port.")
        case .forwardUnavailable: .forwardUnavailable("127.0.0.1:8080 is in use by another program.")
        case .guestConnectFailed: .guestConnectFailed(.refused, "connection refused")
        case .noSuchGuestTunnel: .noSuchGuestTunnel("no tunnel 3")
        case .workspaceRefused: .workspaceRefused("The folder is not a git work tree's top.")
        case .noWorkspace: .noWorkspace(machine)
        case .gitUnavailable: .gitUnavailable
        case .updatePending: .updatePending("debian-13 and 1 job")
        case .otherBuild:
            .otherBuild(
                ServiceIdentity(
                    build: AppBuild(version: "1.1", signature: "a"), application: "/Applications/OSMates.app",
                    processIdentifier: 99, phase: .serving))
        case .machineInUse: .machineInUse(machine, holder: WorkerLock(pid: 4242, build: "1.0"))
        case .auditUnavailable: .auditUnavailable("the volume is full")
        case .macOSMachineLimit:
            .macOSMachineLimit(machine: machine, running: ["mac1", "mac2"], othersHoldSlots: false, canWait: true)
        case .macOSMachineLimitElsewhere:
            .macOSMachineLimit(machine: machine, running: ["mac1"], othersHoldSlots: true, canWait: false)
        case .installationMediaRefused:
            .installationMediaRefused(creation: "win", file: "Win11_x64.iso", .setupDidNotStart("Not Found"))
        case .notTypeable:
            .notTypeable(.character("ê", layout: .windows("040C040C")))
        case .notTypeableOnMacOS:
            .notTypeable(.character("a", layout: .macOS("com.apple.keylayout.Russian")))
        case .notTypeableInputMethod:
            .notTypeable(.inputMethod("com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese"))
        case .notTypeableLayoutNotOnThisMac:
            .notTypeable(.layoutNotOnThisMac("com.example.keylayout.Colemak"))
        case .notTypeableUnknownMacLayout:
            .notTypeable(.unknownLayout(installed: .macOS("com.apple.keylayout.Dvorak")))
        case .notTypeableLoginWindow:
            .notTypeable(.loginWindow(installed: "com.apple.keylayout.French"))
        case .notTypeableSigningInToMacOS:
            .notTypeable(.loginWindow(installed: "com.apple.keylayout.French"), signingInTo: machine)
        case .restoreImageRefused: .restoreImageRefused(creation: machine, file: "UniversalMac.ipsw", .needsHostUpdate)
        case .volumeFilled: .volumeFilled(volume: "Macintosh HD", purpose: .creation, creation: "win", file: .iso)
        case .suspensionNotRestored:
            .suspensionNotRestored(
                machine: machine, engine: .virtualization, savedOn: "27.0.1 (26A434)", runningOn: "27.0.1 (26A434)",
                reason: "invalid argument")
        case .suspensionNotRestoredAfterUpdate:
            .suspensionNotRestored(
                machine: machine, engine: .virtualization, savedOn: "27.0 (26A428)", runningOn: "27.0.1 (26A434)",
                reason: "invalid argument")
        case .suspensionNotRestoredOnTheEngine:
            .suspensionNotRestored(
                machine: "win", engine: .hypervisor, savedOn: "27.0 (26A428)", runningOn: "27.0.1 (26A434)",
                reason: "the saved interrupt controller does not match this Mac")
        case .hardwareModelUnsupported:
            .hardwareModelUnsupported(machine: machine, installedOn: nil, runningOn: "27.0.1 (26A434)")
        case .hardwareModelUnsupportedOnAnOlderMac:
            .hardwareModelUnsupported(machine: machine, installedOn: "27.2 (26C100)", runningOn: "27.0.1 (26A434)")
        case .hardwareModelUnsupportedOnANewerMac:
            .hardwareModelUnsupported(machine: machine, installedOn: "27.0.1 (26A434)", runningOn: "27.2 (26C100)")
        case .rosettaNotOnThisMachine: .rosettaNotOnThisMachine(RosettaError.notOnThisMachine.description)
        case .rosettaNeededBySavedMemory: .rosettaNeededBySavedMemory(machine: "dev", availability: .notInstalled)
        }
    }
}

// One sample of each action, for the tests that run each through a surface (ADR-0104).
public enum RecoveryActionSamples {
    public static var all: [RecoveryAction] { RecoveryAction.Kind.allCases.map(sample(of:)) }

    public static func sample(of kind: RecoveryAction.Kind) -> RecoveryAction {
        switch kind {
        case .start: .start(machine: "mac3", withoutNetwork: false, queue: true)
        case .startFromDisk: .startFromDisk(machine: "mac3")
        case .shutDown: .shutDown(machine: "mac3")
        case .resumeCreation: .resumeCreation(name: "win", file: .iso)
        case .delete: .delete(name: "win")
        case .signIn: .signIn(machine: "mac", locked: true)
        case .setPassword: .setPassword(machine: "win")
        case .renewHostKey: .renewHostKey(machine: "debian")
        case .snapshotWithoutMemory: .snapshotWithoutMemory(machine: "mac3")
        case .pushWorkspace: .pushWorkspace(machine: "debian")
        case .listImages: .listImages
        case .openPage: .openPage(.windowsArm64Download)
        case .openLoginItems: .openLoginItems
        case .captureScreen: .captureScreen(machine: "debian")
        }
    }

    // The other forms of the actions whose arguments vary.
    public static let variants: [RecoveryAction] = [
        .signIn(machine: "win", locked: false),
        .start(machine: "mac3", withoutNetwork: false, queue: false),
        .start(machine: "dev", withoutNetwork: true, queue: false),
        .start(machine: "mac3", withoutNetwork: false, queue: true),
    ]
}
