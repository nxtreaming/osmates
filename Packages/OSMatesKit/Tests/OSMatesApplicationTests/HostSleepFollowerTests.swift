import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The worker holds its machine before it answers macOS, answers within its limit whatever is under way, and lets the
// machine go at the full wake only (ADR-0109).
@Suite(.timeLimit(.minutes(1))) struct HostSleepFollowerTests {
    let world = HostSleepWorld()

    @Test func holdsTheMachineBeforeMacOSIsAnswered() async throws {
        let (machine, run) = try await world.run()
        let follower = world.follow()

        await world.hostSleep.sleep()

        #expect(machine.sleepCalls == ["hold"])
        #expect(world.hostSleep.readyCount == 1)
        #expect(
            world.coordinator.answeredReports.contains(
                .init(state: .paused, detail: Self.asleep, pauseReason: .hostAsleep)))
        world.hostSleep.wake()
        try await eventually { machine.sleepCalls == ["hold", "release"] }
        follower.cancel()
        machine.finish(with: .stopped)
        await run.value
    }

    // Only the limit can answer here, and it can answer before the hold reaches the machine.
    @Test func answersAfterTheLimit() async throws {
        let (machine, run) = try await world.run()
        machine.holdSleepHolds()
        let (follower, following) = world.following(answerLimit: .milliseconds(100))

        await world.hostSleep.sleep()

        try await eventually { machine.sleepCalls == ["hold"] }
        world.hostSleep.wake()
        try await eventually { await follower.waitsForHold }
        #expect(machine.sleepCalls == ["hold"])
        machine.releaseSleepHolds()
        try await eventually { machine.sleepCalls == ["hold", "release"] }
        following.cancel()
        machine.finish(with: .stopped)
        await run.value
    }

    // The report hangs until the test lets it go, after macOS has its answer: the answer did not wait for it.
    @Test func releasesWhileTheReportHangs() async throws {
        let (machine, run) = try await world.run()
        world.coordinator.holdsReports = true
        let follower = world.follow(answerLimit: .milliseconds(100))

        await world.hostSleep.sleep()
        world.hostSleep.wake()

        try await eventually { machine.sleepCalls == ["hold", "release"] }
        world.coordinator.holdsReports = false
        follower.cancel()
        machine.finish(with: .stopped)
        await run.value
    }

    // macOS sends nothing for a dark wake.
    @Test func staysHeldThroughADarkWake() async throws {
        let (machine, run) = try await world.run()
        let follower = world.follow()

        await world.hostSleep.sleep()
        try await Task.sleep(for: .milliseconds(300))

        #expect(machine.isHeldForSleep)
        #expect(world.coordinator.reports.last?.pauseReason == .hostAsleep)
        world.hostSleep.wake()
        try await eventually { world.coordinator.reports.last?.state == .running }
        #expect(!machine.isHeldForSleep)
        follower.cancel()
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func releasesOnceTheHoldIsTaken() async throws {
        let (machine, run) = try await world.run()
        let clock = ManualClock()
        machine.clock = clock
        machine.hostSleepHoldDelay = .milliseconds(300)
        let follower = world.follow(answerLimit: .milliseconds(50))

        await world.hostSleep.sleep()
        world.hostSleep.wake()
        try await eventually { clock.sleepers == 1 }
        #expect(machine.sleepCalls == ["hold"], "the release waits for the hold")

        clock.advance(by: .milliseconds(300))
        try await eventually { machine.sleepCalls == ["hold", "release"] }
        #expect(!machine.isHeldForSleep)
        follower.cancel()
        machine.finish(with: .stopped)
        await run.value
    }

    // The limit outlasts the suite's.
    @Test func answersAtOnceWithoutAMachine() async throws {
        let follower = world.follow(answerLimit: .seconds(3600))

        await world.hostSleep.sleep()

        world.hostSleep.wake()
        follower.cancel()
    }

    // A second hold would last until the test lets it go, and the limit outlasts the suite's.
    @Test func answersASecondSleepAtOnce() async throws {
        let (machine, run) = try await world.run()
        let follower = world.follow(answerLimit: .seconds(3600))

        await world.hostSleep.sleep()
        machine.holdSleepHolds()
        await world.hostSleep.sleep()

        #expect(world.hostSleep.readyCount == 2)
        world.hostSleep.wake()
        machine.releaseSleepHolds()
        try await eventually { machine.sleepCalls == ["hold", "release"] }
        follower.cancel()
        machine.finish(with: .stopped)
        await run.value
    }

    static let asleep = PauseReason.hostAsleep.description
}
