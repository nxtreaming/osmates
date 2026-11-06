import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The worker holds its machine before it answers macOS, answers within its limit whatever is under way, and lets the
// machine go at the full wake only (ADR-0109).
@Suite(.timeLimit(.minutes(1))) struct HostSleepFollowerTests {
    let world = HostSleepWorld()

    func eventually(_ condition: () async -> Bool) async throws {
        try await HostSleepWorld.eventually(condition)
    }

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

    @Test func answersAfterTheLimit() async throws {
        let (machine, run) = try await world.run()
        machine.hostSleepHoldDelay = .seconds(5)
        let follower = world.follow(answerLimit: .milliseconds(100))

        let asked = ContinuousClock.now
        await world.hostSleep.sleep()

        #expect(ContinuousClock.now - asked < .seconds(3))
        world.hostSleep.wake()
        // The release waits for the hold, which ignores cancellation.
        try await eventually { machine.sleepCalls == ["hold", "release"] }
        #expect(ContinuousClock.now - asked >= .seconds(5))
        follower.cancel()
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
        machine.hostSleepHoldDelay = .milliseconds(300)
        let follower = world.follow(answerLimit: .milliseconds(50))

        await world.hostSleep.sleep()
        world.hostSleep.wake()

        try await eventually { machine.sleepCalls == ["hold", "release"] }
        #expect(!machine.isHeldForSleep)
        follower.cancel()
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func answersAtOnceWithoutAMachine() async throws {
        let follower = world.follow()

        let asked = ContinuousClock.now
        await world.hostSleep.sleep()

        #expect(ContinuousClock.now - asked < .seconds(3), "not the 5 s limit")
        world.hostSleep.wake()
        follower.cancel()
    }

    @Test func answersASecondSleepAtOnce() async throws {
        let (machine, run) = try await world.run()
        machine.hostSleepHoldDelay = .seconds(6)
        let follower = world.follow(answerLimit: .seconds(3))

        await world.hostSleep.sleep()
        let asked = ContinuousClock.now
        await world.hostSleep.sleep()

        #expect(ContinuousClock.now - asked < .seconds(2), "not the 3 s limit")
        #expect(world.hostSleep.readyCount == 2)
        world.hostSleep.wake()
        try await eventually { machine.sleepCalls == ["hold", "release"] }
        follower.cancel()
        machine.finish(with: .stopped)
        await run.value
    }

    static let asleep = PauseReason.hostAsleep.description
}
