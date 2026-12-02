import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The guest's step of a disk growth: asked once the agent answers, again after a sign-in while the guest said not yet,
// one call at a time, and no more in the run after any other answer (ADR-0088).
extension VirtualMachineRunnerTests {
    static let grownDisk: UInt64 = 72 << 30
    static let signedOut = GuestSessionState(isGraphical: true, showsLoginScreen: true)

    func growingMachine(before start: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in }) async throws
        -> (FakeMachine, Task<Void, Never>, FakeWorkerCoordinator)
    {
        var spec = spec
        spec.partitionGrowth = Self.grownDisk
        let (_, machine, run, coordinator) = try await runningMachine(spec, before: start)
        return (machine, run, coordinator)
    }

    func growthEvents(_ coordinator: FakeWorkerCoordinator) -> [VirtualMachineEvent.Kind] {
        coordinator.events.filter { PartitionGrowthOutcome($0) != nil }
    }

    func signIn(_ machine: FakeMachine, _ coordinator: FakeWorkerCoordinator) async throws {
        let before = coordinator.events.filter { $0 == .signedIn(user: "me") }.count
        machine.guest.session = GuestSessionState(isGraphical: true, user: "me")
        try await eventually { coordinator.events.filter { $0 == .signedIn(user: "me") }.count == before + 1 }
    }

    @Test func asksOnceTheClockIsSet() async throws {
        let (machine, run, coordinator) = try await growingMachine { guest in
            guest.holdsClockSettings = true
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(machine.guest.diskGrowths.isEmpty, "not before the clock")

        machine.guest.holdsClockSettings = false
        try await eventually { !growthEvents(coordinator).isEmpty }

        #expect(machine.guest.diskGrowths == [Self.grownDisk])
        let filled = FakeGuestAgent.filling(Self.grownDisk)
        #expect(
            growthEvents(coordinator)
                == [.partitionGrown(volume: "/", size: filled.volumeSize, free: filled.volumeFree)])
        machine.guest.session = Self.signedOut
        try await eventually { coordinator.events.contains(.loginScreen) }
        try await signIn(machine, coordinator)
        #expect(machine.guest.diskGrowths.count == 1, "nothing more in this run once it grew")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func asksAgainAfterASignInWhileTheGuestSaysNotYet() async throws {
        let (machine, run, coordinator) = try await growingMachine { guest in
            guest.session = Self.signedOut
            guest.diskGrowthAnswers = [
                GuestDiskGrowth(result: .notYet, reason: "no user is signed in"),
                FakeGuestAgent.filling(Self.grownDisk),
            ]
        }
        try await eventually { !growthEvents(coordinator).isEmpty }
        #expect(growthEvents(coordinator) == [.partitionGrowthWaits(reason: "no user is signed in")])
        try await Task.sleep(for: .milliseconds(200))
        #expect(machine.guest.diskGrowths.count == 1, "not again before a sign-in")

        try await signIn(machine, coordinator)

        try await eventually { growthEvents(coordinator).count == 2 }
        #expect(machine.guest.diskGrowths == [Self.grownDisk, Self.grownDisk])
        #expect(growthEvents(coordinator).last.flatMap(PartitionGrowthOutcome.init)?.isGrown == true)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aSignInWhileACallIsInFlightMakesNoSecond() async throws {
        let (machine, run, coordinator) = try await growingMachine { guest in
            guest.session = Self.signedOut
            guest.holdsDiskGrowths = true
        }
        try await eventually { machine.guest.diskGrowths.count == 1 }

        try await signIn(machine, coordinator)
        try await Task.sleep(for: .milliseconds(100))
        machine.guest.holdsDiskGrowths = false

        try await eventually { !growthEvents(coordinator).isEmpty }
        #expect(machine.guest.diskGrowths.count == 1 && machine.guest.mostDiskGrowthsInFlight == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    // A later start tries again; osmatesd counts the failures.
    @Test func aToolFailureMakesNoSecondCallInTheRun() async throws {
        let (machine, run, coordinator) = try await growingMachine { guest in
            guest.diskGrowthAnswers = [
                GuestDiskGrowth(result: .toolFailed, reason: "growpart exited with 2: FAILED: failed to resize")
            ]
        }
        try await eventually { !growthEvents(coordinator).isEmpty }
        #expect(
            growthEvents(coordinator)
                == [.partitionGrowthFailed(reason: "growpart exited with 2: FAILED: failed to resize", retries: true)])

        machine.guest.session = Self.signedOut
        try await eventually { coordinator.events.contains(.loginScreen) }
        try await signIn(machine, coordinator)
        #expect(machine.guest.diskGrowths.count == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    // An agent that answers with an error failed, and the failure counts as a tool's.
    @Test func anAgentsErrorIsAToolFailure() async throws {
        let (machine, run, coordinator) = try await growingMachine { guest in
            guest.diskGrowthRefusal = .guestRequestFailed("the growth did not settle in 12 steps")
        }
        try await eventually { !growthEvents(coordinator).isEmpty }
        #expect(
            growthEvents(coordinator)
                == [.partitionGrowthFailed(reason: "the growth did not settle in 12 steps", retries: true)])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func anAgentThatDoesNotAnswerWaits() async throws {
        let unavailable = ServiceError.guestAgentUnavailable("The agent did not answer disk/grow within 10 min.")
        let (machine, run, coordinator) = try await growingMachine { guest in
            guest.diskGrowthRefusal = unavailable
        }
        try await eventually { !growthEvents(coordinator).isEmpty }
        #expect(
            growthEvents(coordinator).first
                == .partitionGrowthWaits(reason: "the guest agent did not answer: \(unavailable)"))
        machine.finish(with: .stopped)
        await run.value
    }

    // The guest's words are checked against the size it was asked for. Signed out, as a sign-in after the answer asks
    // again.
    @Test func checksTheAnswerOnTheHostsTerms() async throws {
        let (machine, run, coordinator) = try await growingMachine { guest in
            guest.session = Self.signedOut
            guest.diskGrowthAnswers = [FakeGuestAgent.filling(64 << 30)]
        }
        try await eventually { !growthEvents(coordinator).isEmpty }
        #expect(
            growthEvents(coordinator) == [.partitionGrowthWaits(reason: "the guest sees a disk of 64 GiB, not 72 GiB")])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func asksNothingWithoutAPendingGrowth() async throws {
        let (_, machine, run, coordinator) = try await runningMachine()
        try await eventually { coordinator.events.contains(.signedIn(user: "me")) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.guest.diskGrowths.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }
}

extension PartitionGrowthOutcome {
    var isGrown: Bool {
        if case .grown = self { true } else { false }
    }
}
