import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0104 point 2: no explanation names an OSMates command, flag or tool, which is what its actions are for; the
// errors only an agent's session gets keep theirs.
@Suite(.timeLimit(.minutes(1))) struct ExplanationTextTests {
    let vocabulary: ReferenceVocabulary

    init() throws {
        vocabulary = try ReferenceVocabulary(repository: ReferenceVocabulary.repository(of: #filePath))
    }

    @Test func theReferenceIsRead() {
        #expect(vocabulary.subcommands.contains("vm") && vocabulary.longOptions.contains("--no-network"))
        #expect(vocabulary.tools.contains("vm_start"))
    }

    @Test func everyExplanationIsWordsAndItsStepsAreActions() {
        for error in ServiceErrorSamples.all {
            let explanation = error.explanation
            #expect(!explanation.problem.isEmpty, "\(error)")
            #expect(explanation.actions.count <= Explanation.maximumActions, "\(error)")
            #expect(explanation.code == error.caseName, "\(error)")
            guard !ServiceErrorSamples.isAgentSessionOnly(error) else { continue }
            let words = Self.hostWords(of: explanation)
            #expect(vocabulary.ownWords(in: words).isEmpty, "\(error.caseName): \(vocabulary.ownWords(in: words))")
        }
    }

    @Test func theUserTheAgentNamedIsOnlyInTheGuestsWords() {
        let samples = ServiceErrorSamples.all.filter { error in
            switch error {
            case .guestScreenLocked, .guestPromptShows, .guestNotSignedIn(_, _?, _, _, _): true
            default: false
            }
        }
        #expect(samples.count == 4)
        for error in samples {
            let explanation = error.explanation
            #expect(!Self.hostWords(of: explanation).contains(ServiceErrorSamples.user), "\(error)")
            #expect(explanation.text.pieces.contains(.guest(ServiceErrorSamples.user)), "\(error)")
        }
    }

    // OSMates' words, without the guest's pieces (ADR-0102).
    static func hostWords(of explanation: Explanation) -> String {
        explanation.text.pieces.compactMap { piece in
            if case .host(let words) = piece { words } else { nil }
        }.joined()
    }

    @Test func everyCaseIsSampled() {
        for code in ServiceError.EncodedCase.allCases {
            #expect(!ServiceErrorSamples.samples(of: code).isEmpty, "\(code)")
        }
    }

    // decision 4's kinds: what can work later with nothing changed, and a wrong file, image, request value or frame
    // (ADR-0108, ADR-0130).
    @Test func kindsSayWhetherToTryAgainOrHandOverAnotherFile() {
        let temporary: Set<String> = [
            "macOSMachineLimit", "previousWorkerRunning", "workerNotReady", "machinePaused", "guestAgentBusy",
            "guestAgentSilent", "diskBeingCompacted", "diskBeingGrown", "machineBeingReverted", "updatePending",
            "otherBuild", "approvalPending", "approvalExpired", "controlHeld", "controlPausedByPerson",
            "machineOffline", "machineBeingMoved", "machineIdentifierInUse",
            "accountUnreachable", "accountKeychainUnavailable", "loginScreenKeptKeys", "fragmentedDiskWhileRunning",
        ]
        let wrongInput: Set<String> = [
            "installationMediaRefused", "restoreImageRefused", "unsupportedImage", "imageChecksumRequired",
            "imageChanged", "frameOutdated", "notTypeable", "machineRequestRefused", "exportRefused",
            "invalidEgressRule", "noEgressLog", "egressAllowlistNeedsSpec", "networkNameTaken",
            "sessionSnapshotChanged", "agentSandbox", "noSuchCredential", "credentialExists", "invalidCredential",
            "credentialNotGranted", "credentialNeedsAllowlist", "credentialHostNotAllowed", "openAccessWithCredentials",
            "credentialsStillGranted", "machineIsTemplate", "notATemplate", "noAgentTemplate",
            "secureBootNeedsSignedLoader", "identifierNotKept", "accountFileRefused", "nothingToStartFrom",
            "machineExists", "invalidMachineName", "ambiguousMachine",
        ]
        for error in ServiceErrorSamples.all {
            let expected: ProblemKind =
                temporary.contains(error.caseName)
                ? .temporary : wrongInput.contains(error.caseName) ? .wrongInput : .failed
            if case .controlPausedByPerson(_, _, true) = error { continue }
            // ADR-0146: nobody yet at a Linux screen is most often the seconds before its autologin.
            if case .guestNotSignedIn(_, nil, _, .linux, false) = error {
                #expect(error.explanation.kind == .temporary)
                continue
            }
            // ADR-0117, ADR-0147: another app's machine is the wrong input unless it changed while read, its PC is here
            // or this Mac does not run its hardware model.
            // ADR-0152: a disc the guest holds or a machine busy now can change later; a file or a drive that cannot be
            // is the wrong input, unless macOS still asks about the file's folder or the machine runs from a spec file.
            switch error {
            case .discHeldByGuest:
                #expect(error.explanation.kind == .temporary)
                continue
            case .discUnavailable(_, let reason):
                #expect(error.explanation.kind == (reason.isTemporary ? .temporary : .wrongInput), "\(reason)")
                continue
            case .discNotNow(_, let reason):
                #expect(error.explanation.kind == (reason == .fromSpecFile ? .wrongInput : .temporary), "\(reason)")
                continue
            case .noDiscDrive:
                #expect(error.explanation.kind == .wrongInput)
                continue
            // ADR-0204: a start that lacks its disc waits only on macOS's question about the disc's folder.
            case .nothingToStartFrom(_, _, let reason):
                #expect(error.explanation.kind == (reason?.isTemporary == true ? .temporary : .wrongInput), "\(error)")
                continue
            // ADR-0191: a device in use or not ready, and a machine busy now, can go in later; a device or a machine
            // that refuses it is the wrong one; a framework's failure failed.
            case .usbDeviceRefused, .noSuchUSBDevice, .usbDeviceNotRemembered, .ambiguousUSBDevice:
                #expect(error.explanation.kind == .wrongInput)
                continue
            case .usbDeviceNotAttached(_, _, let reason):
                #expect(
                    error.explanation.kind == ([.inUse, .notReady].contains(reason) ? .temporary : .failed), "\(reason)"
                )
                continue
            case .usbNotNow(_, let availability):
                let kind: ProblemKind =
                    switch availability {
                    case .ready, .notNow: .temporary
                    case .notRunning, .refused: .wrongInput
                    case .unavailable, .needsMacOS: .failed
                    }
                #expect(error.explanation.kind == kind, "\(availability)")
                continue
            // ADR-0237: another system and a wait for the agent are the wrong request; a machine that runs or keeps its
            // memory needs its step first.
            case .recoveryRefused(_, let reason):
                let kind: ProblemKind =
                    switch reason {
                    case .notMacOS, .waitsForAgent: .wrongInput
                    case .running, .suspended: .failed
                    }
                #expect(error.explanation.kind == kind, "\(reason)")
                continue
            default:
                break
            }
            // A sign-in that met no answer can work later; one the account or this Mac ended failed.
            if case .accountSignInFailed(let problem) = error {
                #expect(error.explanation.kind == (problem == .unreachable ? .temporary : .failed), "\(problem)")
                continue
            }
            // ADR-0159: a volume that is away can come back; any other refusal of a volume is the wrong one.
            if case .volumeRefused(let problem) = error {
                let kind: ProblemKind =
                    if case .volume(.notAttached, _, _) = problem { .temporary } else { .wrongInput }
                #expect(error.explanation.kind == kind, "\(problem)")
                continue
            }
            // ADR-0068: a download, a creation or a move that ends, and a drive that comes back, let the image cache move
            // later; any other folder is the wrong one.
            if case .imageCacheRefused(let problem) = error {
                let kind: ProblemKind =
                    switch problem {
                    case .downloading, .creating, .moving, .volume(.notAttached, _, _): .temporary
                    default: .wrongInput
                    }
                #expect(error.explanation.kind == kind, "\(problem)")
                continue
            }
            // ADR-0161: a machine that runs or is suspended becomes a template once shut down; a temporary machine or
            // one a program owns never does.
            if case .templateRefused(_, let reason) = error {
                let never = reason == .temporary || reason == .owned
                #expect(error.explanation.kind == (never ? .wrongInput : .failed), "\(reason)")
                continue
            }
            // ADR-0133: an agent that starts, a listing and another update can end on their own; a machine or an update
            // OSMates does not install for is the wrong one.
            if case .macOSUpdate(_, let problem) = error {
                let kind: ProblemKind =
                    switch problem {
                    case .noAgent, .versionUnknown, .listingFailed, .updating: .temporary
                    case .notMacOS, .temporary, .noSuchUpdate, .upgrade, .notASystemUpdate, .noAccount: .wrongInput
                    case .notSaved, .installFailed: .failed
                    }
                #expect(error.explanation.kind == kind, "\(problem)")
                continue
            }
            // ADR-0172: another update ends on its own; a machine OSMates does not update, one that runs and a build it
            // cannot take are the wrong ones; a step in Windows or of OSMates' own that did not happen failed.
            if case .firmwareUpdate(_, let problem) = error {
                let kind: ProblemKind =
                    switch problem {
                    case .updating: .temporary
                    case .notWindowsOnTheEngine, .temporary, .running, .codeSize, .storeLayout: .wrongInput
                    case .notSaved, .agentSilent, .stopCode, .preBootScreen, .notSuspended, .didNotBoot, .notResumed,
                        .notFinished:
                        .failed
                    }
                #expect(error.explanation.kind == kind, "\(problem)")
                continue
            }
            // ADR-0186: a registry that is busy, away or failing now can answer later; a name, a credential or an image
            // that is wrong stays wrong; bytes that were not what their digest names failed.
            if case .imageTransfer(let problem) = error {
                let kind: ProblemKind =
                    switch problem {
                    case .tooManyRequests, .unreachable: .temporary
                    case .registryFailed(_, let status, _): status >= 500 ? .temporary : .failed
                    case .unauthorized, .denied, .notFound, .insecure, .notAMachineImage, .tooLarge, .unsigned,
                        .badSignature:
                        .wrongInput
                    case .blobMissing, .digestMismatch: .failed
                    }
                #expect(error.explanation.kind == kind, "\(problem)")
                continue
            }
            // ADR-0174: a view that resumes by itself, or once the person acts in the guest, is temporary; a machine
            // without a display, or with one too large, is the wrong one.
            if case .remoteViewUnavailable(_, let reason) = error {
                let kind: ProblemKind =
                    reason.isTemporary
                    ? .temporary : [.noDisplay, .displayTooLarge].contains(reason) ? .wrongInput : .failed
                #expect(error.explanation.kind == kind, "\(reason)")
                continue
            }
            // ADR-0148 point 8, amended: a network that runs takes the address once it stops; any other refusal is the
            // wrong address or network.
            if case .fixedAddressRefused(let refusal) = error {
                let kind: ProblemKind = if case .networkRuns = refusal { .temporary } else { .wrongInput }
                #expect(error.explanation.kind == kind, "\(refusal)")
                continue
            }
            if case .importRefused(let problem) = error {
                let kind: ProblemKind =
                    switch problem {
                    case .changedWhileRead: .temporary
                    case .identityInUse, .hardwareModelUnsupported: .failed
                    default: .wrongInput
                    }
                #expect(error.explanation.kind == kind, "\(problem)")
                continue
            }
            #expect(error.explanation.kind == expected, "\(error.caseName)")
        }
    }

    // ADR-0148: the network's kind and the machines on it, or the spec file's settings, and what to choose instead.
    @Test func aTakenNetworkNameSaysItsKindAndMachines() {
        let used = ServiceError.networkNameTaken(NetworkSpec(name: "lab", mode: .hostOnly), machines: ["dev", "web"])
        #expect(used.explanation.problem.description == "“lab” is a host-only network, which dev and web use.")
        #expect(used.explanation.suggestion == "Choose it as a host-only network, or give this network another name.")
        let running = ServiceError.networkNameTaken(NetworkSpec(name: "lab"), machines: [])
        #expect(running.explanation.problem.description == "“lab” is a shared network that runs now.")
        let own = ServiceError.networkNameTaken(NetworkSpec(name: "lab", externalInterface: "utun4"), machines: [])
        #expect(own.explanation.problem.description.contains("settings of its own, from a machine started from a spec"))
        #expect(own.explanation.suggestion?.contains("stop the machine that runs it") == true)
        #expect(own.explanation.code == "networkNameTaken" && own.explanation.kind == .wrongInput)
    }

    // ADR-0077 point 10: the confirmed snapshot is stale input, as an outdated frame is.
    @Test func aChangedSessionSnapshotNamesTheLatest() {
        let changed = ServiceError.sessionSnapshotChanged(machine: "dev", latest: "Before codex, 2026-11-06 10:41")
        #expect(
            changed.explanation.problem.description
                == "Nothing was undone: dev's latest agent session snapshot is now “Before codex, 2026-11-06 10:41”, "
                + "not the one you confirmed.")
        #expect(
            changed.explanation.suggestion == "Undo the session again to go back to “Before codex, 2026-11-06 10:41”.")
        #expect(changed.explanation.code == "sessionSnapshotChanged" && changed.explanation.kind == .wrongInput)
    }

    @Test func actionsNeedingAMachineComeOnlyWithItsName() {
        let unnamed = ServiceError.guestScreenLocked(machine: nil, user: "alice")
        #expect(unnamed.explanation.actions.isEmpty)
        let problem = HostNetworkProblem(step: .createNetwork, cause: .noAnswer(afterMilliseconds: 1))
        #expect(ServiceError.networkUnavailable(machine: nil, problem).explanation.actions.isEmpty)
        #expect(
            ServiceError.macOSMachineLimit(machine: "mac3", running: [], othersHoldSlots: false, canWait: true)
                .explanation.actions.isEmpty)
    }

    // ADR-0132: no step of OSMates' fixes it; both versions show only when both are known and differ, and the same
    // macOS suggests the Mac it was installed on.
    @Test func aModelThisMacDoesNotRunHasNoActionAndNamesTheVersionsThatDiffer() {
        let versions = "It was installed on macOS"
        let errors: [(ServiceError, Bool)] = [
            (
                .hardwareModelUnsupported(machine: "mac3", installedOn: "27.2 (26C100)", runningOn: "27.0.1 (26A434)"),
                true
            ),
            (
                .hardwareModelUnsupported(machine: "mac3", installedOn: "27.0.1 (26A434)", runningOn: "27.2 (26C100)"),
                true
            ),
            (
                .hardwareModelUnsupported(
                    machine: "mac3", installedOn: "27.0.1 (26A434)", runningOn: "27.0.1 (26A434)"), false
            ),
            (.hardwareModelUnsupported(machine: "mac3", installedOn: nil, runningOn: "27.0.1 (26A434)"), false),
            (.hardwareModelUnsupported(machine: "mac3", installedOn: "27.0.1 (26A434)", runningOn: nil), false),
        ]
        for (error, namesBoth) in errors {
            let explanation = error.explanation
            #expect(explanation.kind == .failed && explanation.actions.isEmpty, "\(error)")
            #expect(explanation.code == "hardwareModelUnsupported")
            #expect(explanation.problem.description.contains(versions) == namesBoth, "\(error)")
        }
        let same = ServiceError.hardwareModelUnsupported(
            machine: "mac3", installedOn: "27.0.1 (26A434)", runningOn: "27.0.1 (26A434)")
        #expect(
            same.explanation.suggestion
                == "Start mac3 on the Mac it was installed on, or make a new macOS machine here.")
    }

    @Test func aRoomShortfallSaysWhatToFreeAndWhere() {
        let explanation = ServiceError.insufficientSpace(
            needed: 20 << 30, available: 12 << 30, volume: "Macintosh HD", purpose: .start
        ).explanation
        let shortfall = UInt64(8 << 30).formatted(.byteCount(style: .file))
        #expect(explanation.suggestion == "Free \(shortfall) on Macintosh HD, then try again.")
        #expect(explanation.actions.isEmpty)
        let paused = ServiceError.machinePaused(
            VirtualMachineID(), "the volume is nearly full", reason: .volumeLow(path: "/v", resumesAt: 1))
        #expect(paused.explanation.kind == .temporary)
        #expect(paused.explanation.suggestion?.contains("continues by itself once the volume has room") == true)
    }

    // Media refused before anything was recorded names no creation to resume, and says what to download (ADR-0115).
    @Test func aRefusalBeforeTheCopyHasNoResume() {
        let problems: [WindowsMediaProblem] = [
            .notUDF, .damagedVolume(.checksum), .noWindowsImage, .splitImage, .unreadableImageList(.declaration),
            .architecture(9, evaluation: true), .architecture(9, evaluation: false), .build(22631), .noClientEdition,
            .windowsServer(9, evaluation: true), .windowsServer(12, evaluation: false),
            .lacksEdition("Education", language: "de-DE"),
        ]
        for problem in problems {
            let refused = ServiceError.installationMediaRefused(creation: nil, file: "Win11_x64.iso", problem)
                .explanation
            #expect(refused.actions == [.openPage(.windowsArm64Download)], "\(problem)")
            #expect(refused.kind == .wrongInput && refused.problem.description.contains("Win11_x64.iso"))
            let resumed = ServiceError.installationMediaRefused(creation: "win", file: "Win11_x64.iso", problem)
            #expect(resumed.explanation.actions.contains(.resumeCreation(name: "win", file: .iso)))
        }
        let evaluation = WindowsMediaProblem.architecture(9, evaluation: true).explanation(file: "a.iso", creation: nil)
        #expect(evaluation.problem.description.contains("x64 only"))
        #expect(
            WindowsMediaProblem.build(22631).explanation(file: "a.iso", creation: nil).problem.description.contains(
                "26100"))
    }

    // Nothing was typed, for one of three reasons; at the sign-in screen, the way out is a password Windows types.
    @Test func notTypeableSaysNothingWasTyped() {
        let character = ServiceError.notTypeable(.character("ê", layout: .windows("040C040C"))).explanation
        #expect(
            character.problem.description.contains("Nothing was typed") && character.problem.description.contains("ê"))
        let unknown = ServiceError.notTypeable(.unknownLayout(installed: .windows("0000040C"))).explanation
        #expect(unknown.problem.description.contains("French"))
        let long = ServiceError.notTypeable(.tooLong(.seconds(31), layout: nil)).explanation
        #expect(long.problem.description.contains("31 s") || long.problem.description.contains("31 seconds"))
        let signingIn = ServiceError.notTypeable(.password(layout: nil), signingInTo: "win").explanation
        #expect(signingIn.actions == [.setPassword(machine: "win")])
        // A layout the guest cannot read is no fault of the password.
        let unread = ServiceError.notTypeable(.unknownLayout(installed: .windows("0000040C")), signingInTo: "win")
            .explanation
        #expect(unread.actions.isEmpty && unread.suggestion?.contains("yourself") == true)
    }
}
