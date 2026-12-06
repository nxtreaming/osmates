import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesInterface
@testable import OSMatesPresentation

@MainActor
@Suite struct OnboardingWordsTests {
    static let identity = ServiceIdentity(
        build: AppBuild(version: "0.2.0", signature: "aaaa1111"), application: "/Users/alex/Downloads/OSMates.app",
        processIdentifier: 512, phase: .outdated)

    static let situations: [UpdateSituation] = [
        .current, .replaced, .readOnly(identity), .otherCopy(identity),
        .pending(identity, UpdatePlan(phase: .outdated, room: 0, items: []), []),
        .finishing(UpdatePlan(phase: .draining, room: 0, items: [])), .bringingBack([]), .notBack([]),
        .needsApproval, .failed("debian: its memory could not be saved"), .unavailable("it did not answer"),
    ]

    func row(_ kind: UpdateItemKind, state: String, build: String? = nil) -> UpdateModel.Row {
        UpdateModel.Row(
            id: "row", name: "debian", kind: kind, state: state, choices: [], choice: nil, why: nil, step: .holds,
            reason: nil, build: build)
    }

    @Test func eachSituationHasATitleAndASymbolTheSystemHas() {
        for situation in Self.situations {
            #expect(!UpdateWords.title(of: situation).isEmpty, "\(situation)")
            let symbol = UpdateWords.symbolName(of: situation)
            #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "\(symbol)")
        }
    }

    @Test func aFailureIsTheTransitionsOwnWords() {
        let failed = UpdateSituation.failed("debian: its memory could not be saved")
        #expect(
            UpdateWords.message(of: failed, installed: "0.2.99", running: "0.2.0")
                == "debian: its memory could not be saved")
        let pending = UpdateWords.message(
            of: .pending(Self.identity, UpdatePlan(phase: .outdated, room: 0, items: []), []), installed: "0.2.99",
            running: "0.2.0")
        #expect(pending.contains("0.2.99") && pending.contains("0.2.0"))
        #expect(
            UpdateWords.message(of: .otherCopy(Self.identity), installed: nil, running: nil).contains(
                "/Users/alex/Downloads/OSMates.app"))
    }

    // ADR-0240: present only while there is something to do, and finishing an installed update first.
    @Test func theUpdateItemOffersTheReleaseOrTheFinish() {
        let release = ReleaseOffer(version: "0.4.0", build: "0.4.0", channel: "beta")

        #expect(UpdateCall(available: nil, canFinish: false) == nil)
        let install = UpdateCall(available: release, canFinish: false)
        #expect(install == .install(release))
        #expect(install?.title == "Update" && install?.help == "OSMates 0.4.0 beta is available.")
        let finish = UpdateCall(available: release, canFinish: true)
        #expect(finish == .finish && finish?.title == "Finish Updating…")
        #expect(finish?.help == "Machines can’t start until you finish the update.")
    }

    // One word per state: a row's state and step say what the library and the machine's window say.
    @Test func rowsUseTheSharedStatusWords() {
        #expect(UpdateWords.state(of: row(.machine, state: "running")) == "Running")
        #expect(UpdateWords.state(of: row(.machine, state: "hibernating")) == "hibernating")
        #expect(
            UpdateWords.state(of: row(.foreignMachine, state: "paused", build: "0.1.0 (cccc3333)"))
                == "Paused in OSMates 0.1.0 (cccc3333)")
        #expect(UpdateWords.state(of: row(.job, state: "running on debian")) == "running on debian")
        #expect(UpdateWords.progress(of: .holds) == nil)
        #expect(UpdateWords.progress(of: .stopped) == MachineStatus.Phase.stopped.title())
        #expect(UpdateWords.progress(of: .shuttingDown) == MachineStatus.Phase.stopping.title())
        #expect(UpdateWords.progress(of: .suspended) == MachineStatus.Phase.suspended.title())
        #expect(UpdateWords.progress(of: .failed) == MachineStatus.Phase.failed.title())
    }

    // The request names the machine by its identifier; the step names it as the person knows it.
    @Test func theGuestStepNamesTheChosenMachine() {
        let id = VirtualMachineID()
        let step = DiagnosticsWords.step(.readingGuest(id.description), machine: "debian")
        #expect(step.contains("“debian”") && !step.contains(id.description))
        #expect(DiagnosticsWords.step(.askingDaemon, machine: nil) == DiagnosticsWords.asking)
    }

    @Test func windowsSayHowFarBack() {
        #expect(
            DiagnosticsRequest.windows.map(DiagnosticsWords.window) == [
                "The last hour", "The last 6 hours", "The last 24 hours", "The last 3 days", "The last 7 days",
            ])
    }

    @Test func aFileThatCannotBeWrittenIsNamedWithTheSystemsReason() {
        let explanation = DiagnosticsWords.explanation(
            of: .saving(file: "OSMates-Diagnostics.zip", reason: "The volume is read only."))
        #expect(explanation.problem.description.contains("“OSMates-Diagnostics.zip”"))
        #expect(explanation.suggestion == "The volume is read only.")
        let collection = Explanation(problem: "osmatesd did not answer")
        #expect(DiagnosticsWords.explanation(of: .collection(collection)) == collection)
    }

    // The listing can fail while osmatesd answers, so the note does not say why the names are unknown.
    @Test func theNoteSaysWhenNamesStay() {
        let unknown = DiagnosticsWords.personalNote(namesKnown: false)
        #expect(!DiagnosticsWords.personalNote(namesKnown: true).contains("stay"))
        #expect(unknown.contains("Machine names couldn’t be read") && unknown.contains("may stay in the archive"))
        #expect(!unknown.contains("background service"))
    }

    // Return shows the original in Finder and Escape quits; the title is what the release test reads (ADR-0213,
    // ADR-0236 point 15).
    @Test func theMoveAlertShowsTheCopyByDefaultAndEscapeQuits() {
        let alert = MoveToApplicationsAlert.make()

        #expect(alert.buttons.map(\.title) == ["Show in Finder", "Quit"])
        #expect(alert.buttons.map(\.keyEquivalent) == ["\r", "\u{1b}"])
        #expect(alert.messageText == "Move OSMates to Applications")
        #expect(
            alert.informativeText
                == "OSMates is open from its disk image, so it can’t run machines or update itself. Drag OSMates to the Applications folder, then open it from there."
        )
    }
}
