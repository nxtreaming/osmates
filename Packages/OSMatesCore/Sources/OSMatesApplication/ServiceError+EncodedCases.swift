import Foundation
import OSMatesDomain

// The case names the audit trail records, every surface gives as a failure's code, and api.json lists (ADR-0130).
extension ServiceError: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case invalidSpecification, alreadyRunning, unknownMachine, workerNotReady, machineStopping, machinePaused
        case notPausedByPerson, notPaused, machineSuspended, recoveryRefused, cannotSuspend, suspensionUnreadable
        case networkUnavailable
        case previousWorkerRunning, launchFailed, installationFailed, displayUnavailable, invalidInput, controlFailed
        case unknownImage, noSuchMachine, machineExists, machineRunning, machineNotRunning, imageUnavailable
        case invalidMachineName, ambiguousMachine
        case storageFailed, noSuchSnapshot, snapshotFailed, memoryNotSaved, invalidGuestRequest, guestAgentUnavailable
        case guestRequestFailed, guestAgentBusy, noSuchGuestProcess, guestInputClosed, guestOutputDiscarded
        case guestFeatureUnavailable, guestNotSignedIn, guestScreenLocked, guestPromptShows, loginScreenKeptKeys
        case guestAccessibilityNotAllowed, staleElement, noSuchElementRead, noSuchJob, jobCancelled, noSuchRecording
        case noPassword
        case clipboardChanged, clipboardLeftOut, clipboardWithheld, clipboardNotOnThisGuest, shortcutsNotOnThisGuest
        case soundNotOnThisMachine, videoRefused, invalidShare, shareUnavailable, insufficientSpace, creationExists
        case installationFileNeeded, mediaUnreadable, imageChecksumRequired, unsupportedImage, imageChanged
        case guestAgentNeverAnswered, diskBeingCompacted, fragmentedDiskWhileRunning, machineBeingReverted
        case machineBeingDeleted
        case compactingRunningMachine, diskNotGrowable, diskGrowsWhileStopped, diskBeingGrown, diskLayoutNotGrowable
        case diskGrowthNeedsClones, installationEnded, sshUnavailable, sshHostKeyChanged, sshHostKeysUnreadable
        case settingOutOfRange, settingNeedsStoppedMachine, ambiguousSnapshot, snapshotNameInUse, guestAgentSilent
        case guestAgentStalled, guestProcessLost, displayNotDrawn, frameOutdated, workerNotAnswering, inputNotSent
        case notPermitted, approvalPending, approvalRefused, approvalExpired, controlHeld, controlPausedByPerson
        case controlEnded, notThisSessionsProcess, notThisSessionsJob, invalidForward, forwardUnavailable
        case guestConnectFailed, noSuchGuestTunnel, workspaceRefused, noWorkspace, gitUnavailable, updatePending
        case otherBuild, serviceUnreachable, machineInUse, auditUnavailable, remoteUnavailable, remoteTokenRefused
        case deviceNotAllowed, deviceProtocolMismatch, remoteViewUnavailable
        case macOSMachineLimit, editionRequired
        case installationMediaRefused
        case notTypeable, restoreImageRefused, volumeFilled, suspensionNotRestored, hardwareModelUnsupported
        case rosettaNotOnThisMachine, rosettaNeededBySavedMemory, importRefused, machineRequestRefused
        case secureBootNeedsSignedLoader
        case exportRefused, controlRefusedForMicrophone, invalidEgressRule, noEgressLog, egressAllowlistNeedsSpec
        case networkNameTaken, fixedAddressRefused
        case discHeldByGuest, discUnavailable, discNotNow, noDiscDrive, nothingToStartFrom
        case usbDeviceRefused, usbDeviceNotAttached, noSuchUSBDevice, usbDeviceNotRemembered, ambiguousUSBDevice
        case usbNotNow
        case sessionSnapshotChanged
        case agentSandbox
        case managedByOrganization
        case machineOffline, volumeRefused, machineBeingMoved, imageCacheRefused
        case noSuchCredential, credentialExists, invalidCredential, credentialNotGranted, credentialKeychainFailed
        case credentialNeedsAllowlist, credentialHostNotAllowed, openAccessWithCredentials, credentialsStillGranted
        case credentialTrustUnavailable
        case machineIsTemplate, templateRefused, notATemplate, noAgentTemplate, macOSUpdate, firmwareUpdate
        case identifierNotKept, machineIdentifierInUse
        case imageTransfer
        case accountUnavailable, accountSignInFailed, accountUnreachable, accountKeychainUnavailable, accountMacLimit
        case accountMacHeldOffline, accountSignInRequired, accountFileRefused
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .invalidSpecification: .invalidSpecification
        case .alreadyRunning: .alreadyRunning
        case .unknownMachine: .unknownMachine
        case .workerNotReady: .workerNotReady
        case .machineStopping: .machineStopping
        case .machinePaused: .machinePaused
        case .notPausedByPerson: .notPausedByPerson
        case .notPaused: .notPaused
        case .machineSuspended: .machineSuspended
        case .recoveryRefused: .recoveryRefused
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
        case .invalidMachineName: .invalidMachineName
        case .ambiguousMachine: .ambiguousMachine
        case .machineRunning: .machineRunning
        case .machineNotRunning: .machineNotRunning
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
        case .guestNotSignedIn: .guestNotSignedIn
        case .guestScreenLocked: .guestScreenLocked
        case .guestPromptShows: .guestPromptShows
        case .loginScreenKeptKeys: .loginScreenKeptKeys
        case .guestAccessibilityNotAllowed: .guestAccessibilityNotAllowed
        case .staleElement: .staleElement
        case .noSuchElementRead: .noSuchElementRead
        case .noSuchJob: .noSuchJob
        case .jobCancelled: .jobCancelled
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
        case .creationExists: .creationExists
        case .installationFileNeeded: .installationFileNeeded
        case .mediaUnreadable: .mediaUnreadable
        case .imageChecksumRequired: .imageChecksumRequired
        case .unsupportedImage: .unsupportedImage
        case .imageChanged: .imageChanged
        case .guestAgentNeverAnswered: .guestAgentNeverAnswered
        case .fragmentedDiskWhileRunning: .fragmentedDiskWhileRunning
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
        case .frameOutdated: .frameOutdated
        case .workerNotAnswering: .workerNotAnswering
        case .inputNotSent: .inputNotSent
        case .notPermitted: .notPermitted
        case .approvalPending: .approvalPending
        case .approvalRefused: .approvalRefused
        case .approvalExpired: .approvalExpired
        case .controlHeld: .controlHeld
        case .controlPausedByPerson: .controlPausedByPerson
        case .controlEnded: .controlEnded
        case .controlRefusedForMicrophone: .controlRefusedForMicrophone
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
        case .serviceUnreachable: .serviceUnreachable
        case .machineInUse: .machineInUse
        case .auditUnavailable: .auditUnavailable
        case .remoteUnavailable: .remoteUnavailable
        case .remoteTokenRefused: .remoteTokenRefused
        case .deviceNotAllowed: .deviceNotAllowed
        case .deviceProtocolMismatch: .deviceProtocolMismatch
        case .remoteViewUnavailable: .remoteViewUnavailable
        case .macOSMachineLimit: .macOSMachineLimit
        case .editionRequired: .editionRequired
        case .installationMediaRefused: .installationMediaRefused
        case .notTypeable: .notTypeable
        case .restoreImageRefused: .restoreImageRefused
        case .volumeFilled: .volumeFilled
        case .suspensionNotRestored: .suspensionNotRestored
        case .hardwareModelUnsupported: .hardwareModelUnsupported
        case .rosettaNotOnThisMachine: .rosettaNotOnThisMachine
        case .rosettaNeededBySavedMemory: .rosettaNeededBySavedMemory
        case .secureBootNeedsSignedLoader: .secureBootNeedsSignedLoader
        case .importRefused: .importRefused
        case .machineRequestRefused: .machineRequestRefused
        case .exportRefused: .exportRefused
        case .invalidEgressRule: .invalidEgressRule
        case .noEgressLog: .noEgressLog
        case .egressAllowlistNeedsSpec: .egressAllowlistNeedsSpec
        case .networkNameTaken: .networkNameTaken
        case .fixedAddressRefused: .fixedAddressRefused
        case .discHeldByGuest: .discHeldByGuest
        case .discUnavailable: .discUnavailable
        case .discNotNow: .discNotNow
        case .noDiscDrive: .noDiscDrive
        case .nothingToStartFrom: .nothingToStartFrom
        case .usbDeviceRefused: .usbDeviceRefused
        case .usbDeviceNotAttached: .usbDeviceNotAttached
        case .noSuchUSBDevice: .noSuchUSBDevice
        case .usbDeviceNotRemembered: .usbDeviceNotRemembered
        case .ambiguousUSBDevice: .ambiguousUSBDevice
        case .usbNotNow: .usbNotNow
        case .sessionSnapshotChanged: .sessionSnapshotChanged
        case .agentSandbox: .agentSandbox
        case .managedByOrganization: .managedByOrganization
        case .machineOffline: .machineOffline
        case .volumeRefused: .volumeRefused
        case .machineBeingMoved: .machineBeingMoved
        case .imageCacheRefused: .imageCacheRefused
        case .noSuchCredential: .noSuchCredential
        case .credentialExists: .credentialExists
        case .invalidCredential: .invalidCredential
        case .credentialNotGranted: .credentialNotGranted
        case .credentialKeychainFailed: .credentialKeychainFailed
        case .credentialNeedsAllowlist: .credentialNeedsAllowlist
        case .credentialHostNotAllowed: .credentialHostNotAllowed
        case .openAccessWithCredentials: .openAccessWithCredentials
        case .credentialsStillGranted: .credentialsStillGranted
        case .credentialTrustUnavailable: .credentialTrustUnavailable
        case .machineIsTemplate: .machineIsTemplate
        case .templateRefused: .templateRefused
        case .notATemplate: .notATemplate
        case .noAgentTemplate: .noAgentTemplate
        case .macOSUpdate: .macOSUpdate
        case .firmwareUpdate: .firmwareUpdate
        case .identifierNotKept: .identifierNotKept
        case .machineIdentifierInUse: .machineIdentifierInUse
        case .imageTransfer: .imageTransfer
        case .accountUnavailable: .accountUnavailable
        case .accountSignInFailed: .accountSignInFailed
        case .accountUnreachable: .accountUnreachable
        case .accountKeychainUnavailable: .accountKeychainUnavailable
        case .accountMacLimit: .accountMacLimit
        case .accountMacHeldOffline: .accountMacHeldOffline
        case .accountSignInRequired: .accountSignInRequired
        case .accountFileRefused: .accountFileRefused
        }
    }
}

extension ServiceError {
    // The error another Mac's or this helper's refusal names; a code osmatesd doesn't know is the helper's own.
    public init(_ refusal: DeviceRefusal) {
        switch EncodedCase(rawValue: refusal.code) {
        case .deviceNotAllowed: self = .deviceNotAllowed(refusal.message)
        case .deviceProtocolMismatch: self = .deviceProtocolMismatch(update: refusal.message)
        case .remoteViewUnavailable where refusal.viewReason != nil:
            self = .remoteViewUnavailable(machine: refusal.message, reason: refusal.viewReason ?? .notRunning)
        default: self = .remoteUnavailable(refusal.message)
        }
    }
}
