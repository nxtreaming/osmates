import Foundation
import OSMatesDomain
import Testing

// At most 3 restarts in any hour, and what the person reads when the watchdog leaves a machine stopped (ADR-0158).
@Suite struct WatchdogTests {
    static let start = Date(timeIntervalSince1970: 2_000_000_000)

    func minutes(_ count: Double) -> Date {
        Self.start.addingTimeInterval(count * 60)
    }

    @Test func restartsThreeTimesInAnyHourThenStops() {
        var restarts = WatchdogRestarts()

        #expect(restarts.take(at: minutes(0)) == 1)
        #expect(restarts.take(at: minutes(20)) == 2)
        #expect(restarts.take(at: minutes(40)) == 3)
        #expect(restarts.take(at: minutes(59)) == nil, "the fourth time within the hour")
        #expect(restarts.take(at: minutes(59.9)) == nil, "and each time after it")
        #expect(restarts.take(at: minutes(60)) == 3, "the first one is an hour old")
        #expect(restarts.dates == [minutes(20), minutes(40), minutes(60)])
    }

    @Test func aRestartRefusedBeforeItsStopIsForgotten() {
        var restarts = WatchdogRestarts()
        let refused = minutes(1)

        #expect(restarts.take(at: minutes(0)) == 1)
        #expect(restarts.take(at: refused) == 2)
        restarts.forget(refused)

        #expect(restarts.take(at: minutes(2)) == 2)
    }

    @Test func isOverOnceItsLastRestartIsAnHourOld() {
        let restarts = WatchdogRestarts(dates: [minutes(0), minutes(30)])

        #expect(!restarts.isOver(at: minutes(89)))
        #expect(restarts.isOver(at: minutes(90)))
        #expect(WatchdogRestarts().isOver(at: minutes(0)))
    }

    @Test func countsThreeMinutesFromTheLastAnswer() {
        #expect(Watchdog.silence == .seconds(180))
        #expect(Watchdog.afterLoss == .seconds(170))
        #expect(Watchdog.restartsPerHour == 3)
    }

    @Test func leavesAMachineStoppedWithStart() {
        let explanation = Watchdog.leftStopped(name: "server")

        #expect(
            explanation.description
                == "server's guest agent didn't answer for 3 minutes a fourth time within an hour. OSMates restarted "
                + "it 3 times, then shut it down and left it stopped. Start it once you know why its guest agent "
                + "stops answering; its events say when it did.")
        #expect(explanation.actions == [.start(machine: "server", withoutNetwork: false, queue: false)])
        #expect(!explanation.description.contains("osmates "), "no command in the words")
    }

    @Test func aStartThatFailedKeepsItsWordsAndActions() {
        let failure = Explanation(
            code: "launchFailed", problem: "The worker did not launch.", suggestion: "Try again.",
            actions: [.startFromDisk(machine: "server")], kind: .temporary)

        let explanation = Watchdog.notStarted(name: "server", failure)

        #expect(
            explanation.problem.description
                == "server's guest agent didn't answer for 3 minutes, so OSMates shut it down to restart it, and it "
                + "didn't start: The worker did not launch.")
        #expect(explanation.suggestion == "Try again.")
        #expect(explanation.actions == [.startFromDisk(machine: "server")])
        #expect(explanation.code == "launchFailed" && explanation.kind == .temporary)
        let bare = Watchdog.notStarted(name: "server", Explanation(problem: "No room."))
        #expect(bare.actions == [.start(machine: "server", withoutNetwork: false, queue: false)])
    }
}
