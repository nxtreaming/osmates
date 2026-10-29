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
            case .guestScreenLocked, .guestPromptShows, .guestNotSignedIn(_, _?, _): true
            default: false
            }
        }
        #expect(samples.count == 3)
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

    @Test func eachCaseIsSampledOnce() {
        let kinds = ServiceErrorSamples.all.map(ServiceErrorSamples.kind(of:))
        #expect(kinds == ServiceErrorSamples.Kind.allCases)
    }

    // decision 4's kinds: what can work later with nothing changed, and a wrong file, image or frame (ADR-0108).
    @Test func kindsSayWhetherToTryAgainOrHandOverAnotherFile() {
        let temporary: Set<String> = [
            "macOSMachineLimit", "previousWorkerRunning", "workerNotReady", "machinePaused", "guestAgentBusy",
            "guestAgentSilent", "diskBeingCompacted", "diskBeingGrown", "machineBeingReverted", "updatePending",
            "otherBuild", "approvalPending", "approvalExpired", "controlHeld", "controlPausedByPerson",
        ]
        let wrongInput: Set<String> = [
            "installationMediaRefused", "restoreImageRefused", "unsupportedImage", "imageChecksumRequired",
            "imageChanged", "frameOutdated",
        ]
        for error in ServiceErrorSamples.all {
            let expected: ProblemKind =
                temporary.contains(error.caseName)
                ? .temporary : wrongInput.contains(error.caseName) ? .wrongInput : .failed
            if case .controlPausedByPerson(_, _, true) = error { continue }
            #expect(error.explanation.kind == expected, "\(error.caseName)")
        }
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
}
