import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

// What a worker's Quit does: the person's asks or follows the setting, macOS's never asks (ADR-0091).
@Suite struct QuitPolicyTests {
    static let full = PauseReason.volumeFull(path: "/Volumes/Full/disk.img")
    static let tpm = PauseReason.tpmStateUnsaved(path: "/m/tpm", reason: "the disk is read-only")
    static let low = PauseReason.volumeLow(path: "/Volumes/Low/disk.img", resumesAt: 6 << 30)
    static let refusals: [SuspendRefusal] = [
        .noPlace, .unsupported("Virtualization.framework cannot save this machine's configuration"), .starting,
        .notRunning, .held(low), .shuttingDown, .memoryRefused(.notToldByAgent),
        .memoryRefused(.controllersWithoutDriver(["0000:00:0b.0"])),
    ]

    func plan(
        _ report: MachineReport?, refusal: SuspendRefusal? = nil, choice: QuitChoice = .ask,
        origin: QuitOrigin = .person
    ) -> QuitPlan {
        QuitPolicy.plan(report, refusal: refusal, choice: choice, origin: origin)
    }

    @Test func quitsAtOnceWhenNothingRuns() {
        for origin in [QuitOrigin.person, .macOS] {
            for state in [VirtualMachineState.stopped, .failed, .suspended] {
                #expect(plan(MachineReport(state: state), refusal: .notRunning, origin: origin) == .now, "\(state)")
            }
            #expect(plan(nil, origin: origin) == .now)
        }
    }

    @Test func refusesMacOSsQuitWhileAStopWaitsForWindows() {
        let report = MachineReport(state: .stopping, shutdownWait: ShutdownWait(work: .shuttingDown, since: .now))

        #expect(plan(report, refusal: .shuttingDown, origin: .macOS) == .refuse)
        #expect(plan(report, refusal: .shuttingDown, origin: .person) == .run(.shutDown))
    }

    @Test func aPersonsQuitJoinsWhatIsUnderWay() {
        #expect(plan(MachineReport(state: .stopping, isSuspending: true), refusal: .shuttingDown) == .run(.suspend))
        #expect(plan(MachineReport(state: .running, isSuspending: true)) == .run(.suspend))
        for choice in QuitChoice.allCases {
            #expect(plan(MachineReport(state: .stopping), refusal: .shuttingDown, choice: choice) == .run(.shutDown))
        }
    }

    @Test func macOSsQuitJoinsWithItsFallback() {
        let suspending = MachineReport(state: .stopping, isSuspending: true)
        #expect(plan(suspending, refusal: .shuttingDown, origin: .macOS) == .run(.suspendElseShutDown))
        #expect(plan(MachineReport(state: .stopping), refusal: .shuttingDown, origin: .macOS) == .run(.shutDown))
    }

    @Test func asksToSuspendOrShutDownByDefault() {
        #expect(plan(MachineReport(state: .running)) == .ask(.suspendOrShutDown))
        #expect(plan(MachineReport(state: .paused, pauseReason: .person)) == .ask(.suspendOrShutDown))
    }

    @Test func asksOnlyToShutDownWhatCannotSuspend() {
        for refusal in Self.refusals {
            let report =
                if case .held(let reason) = refusal {
                    MachineReport(state: .paused, pauseReason: reason)
                } else {
                    MachineReport(state: refusal == .starting ? .starting : .running)
                }
            #expect(plan(report, refusal: refusal) == .ask(.shutDown(refusal, cutsPower: false)), "\(refusal)")
        }
        for held in [Self.full, Self.tpm] {
            #expect(
                plan(MachineReport(state: .paused, pauseReason: held), refusal: .held(held))
                    == .ask(.shutDown(.held(held), cutsPower: true)))
        }
    }

    // A temporary machine the host holds is asked about as one whose stop cuts power, with its own refusal.
    @Test func aStopThatCutsPowerKeepsTheRunnersRefusal() {
        let report = MachineReport(state: .paused, pauseReason: Self.full)

        #expect(plan(report, refusal: .noPlace) == .ask(.shutDown(.noPlace, cutsPower: true)))
        #expect(plan(report) == .ask(.shutDown(.held(Self.full), cutsPower: true)))
    }

    @Test func theSuspendChoiceSuspendsWithoutAsking() {
        #expect(plan(MachineReport(state: .running), choice: .suspend) == .run(.suspend))
        #expect(plan(MachineReport(state: .paused, pauseReason: .person), choice: .suspend) == .run(.suspend))
    }

    @Test func theSuspendChoiceStillAsksWhenItCannot() {
        for refusal in Self.refusals {
            #expect(
                plan(MachineReport(state: .running), refusal: refusal, choice: .suspend)
                    == .ask(.shutDown(refusal, cutsPower: false)), "\(refusal)")
        }
    }

    @Test func theShutDownChoiceShutsDownWithoutAsking() {
        #expect(plan(MachineReport(state: .running), choice: .shutDown) == .run(.shutDown))
        #expect(plan(MachineReport(state: .running), refusal: .noPlace, choice: .shutDown) == .run(.shutDown))
        #expect(plan(MachineReport(state: .starting), refusal: .starting, choice: .shutDown) == .run(.shutDown))
        #expect(
            plan(MachineReport(state: .paused, pauseReason: Self.low), refusal: .held(Self.low), choice: .shutDown)
                == .run(.shutDown), "a guest held for room shuts down on the room it kept")
    }

    @Test func theShutDownChoiceStillAsksWhenTheStopCutsPower() {
        for held in [Self.full, Self.tpm] {
            #expect(
                plan(MachineReport(state: .paused, pauseReason: held), refusal: .held(held), choice: .shutDown)
                    == .ask(.shutDown(.held(held), cutsPower: true)))
        }
    }

    // The refusal can wait for the guest's agent, and a guest paused for its save cannot answer (ADR-0079 point 13).
    @Test func aPersonsPlanNeedsTheRefusalOnlyWhenItUsesIt() {
        func draft(_ report: MachineReport?, _ choice: QuitChoice) -> QuitDraft {
            QuitPolicy.draft(report, choice: choice, origin: .person)
        }
        for choice in QuitChoice.allCases {
            #expect(draft(nil, choice) == .plan(.now))
            #expect(draft(MachineReport(state: .stopped), choice) == .plan(.now))
            #expect(draft(MachineReport(state: .running, isSuspending: true), choice) == .plan(.run(.suspend)))
            #expect(draft(MachineReport(state: .stopping), choice) == .plan(.run(.shutDown)))
            for held in [Self.full, Self.tpm] {
                #expect(draft(MachineReport(state: .paused, pauseReason: held), choice) == .needsRefusal(heldBy: held))
            }
        }
        let reports = [
            MachineReport(state: .running), MachineReport(state: .starting),
            MachineReport(state: .paused, pauseReason: .person), MachineReport(state: .paused, pauseReason: Self.low),
        ]
        for report in reports {
            #expect(draft(report, .shutDown) == .plan(.run(.shutDown)), "\(report.state)")
            #expect(draft(report, .ask) == .needsRefusal(heldBy: nil), "\(report.state)")
            #expect(draft(report, .suspend) == .needsRefusal(heldBy: nil), "\(report.state)")
        }
    }

    @Test func macOSsPlanNeedsNoRefusal() {
        let reports: [MachineReport?] = [
            nil, MachineReport(state: .running), MachineReport(state: .starting), MachineReport(state: .stopping),
            MachineReport(state: .running, isSuspending: true), MachineReport(state: .paused, pauseReason: Self.full),
        ]
        for report in reports {
            for choice in QuitChoice.allCases {
                let draft = QuitPolicy.draft(report, choice: choice, origin: .macOS)
                #expect(draft == .plan(plan(report, choice: choice, origin: .macOS)))
            }
        }
    }

    @Test func macOSsQuitNeverAsks() {
        let reports = [
            MachineReport(state: .running), MachineReport(state: .starting),
            MachineReport(state: .paused, pauseReason: .person), MachineReport(state: .paused, pauseReason: Self.full),
            MachineReport(state: .paused, pauseReason: Self.tpm),
        ]
        for report in reports {
            for refusal in [nil] + Self.refusals {
                #expect(plan(report, refusal: refusal, choice: .ask, origin: .macOS) == .run(.suspendElseShutDown))
                #expect(plan(report, refusal: refusal, choice: .suspend, origin: .macOS) == .run(.suspendElseShutDown))
                #expect(plan(report, refusal: refusal, choice: .shutDown, origin: .macOS) == .run(.shutDown))
            }
        }
    }

    @Test func arrivalsTakeTurns() {
        #expect(QuitPolicy.arrival(.person, during: .idle) == .planForPerson)
        #expect(QuitPolicy.arrival(.macOS, during: .idle) == .planForMacOS(closesQuestion: false))
        #expect(QuitPolicy.arrival(.person, during: .asking) == .bringQuestionForward)
        #expect(QuitPolicy.arrival(.macOS, during: .asking) == .planForMacOS(closesQuestion: true))
        #expect(QuitPolicy.arrival(.person, during: .acting) == .cancel)
        #expect(QuitPolicy.arrival(.macOS, during: .acting) == .planForMacOS(closesQuestion: false))
        #expect(QuitPolicy.arrival(.person, during: .macOSQuit) == .cancel)
        #expect(QuitPolicy.arrival(.macOS, during: .macOSQuit) == .cancel)
    }

    // Only a stop that waits for Windows refuses a quit macOS waits on; the window's Shut Down that sees the update
    // screen does not (ADR-0060).
    @Test func refusesAPendingQuitOnlyForAWindowsWait() {
        let since = Date.now
        var report = MachineReport(state: .stopping)
        #expect(!QuitPolicy.refusesPendingQuit(report))

        report.shutdownWait = ShutdownWait(work: .shuttingDown, since: since)
        #expect(QuitPolicy.refusesPendingQuit(report))

        report.shutdownWait = ShutdownWait(work: .installingUpdates, percent: 19, since: since)
        #expect(QuitPolicy.refusesPendingQuit(report))

        let running = MachineReport(
            state: .running, isShutDownRequested: true,
            shutdownWait: ShutdownWait(work: .installingUpdates, since: since))
        #expect(!QuitPolicy.refusesPendingQuit(running))
    }
}
