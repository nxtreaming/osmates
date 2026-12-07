import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0134 decisions 6 and 7: the worker has the guest register Rosetta before it hands the agent out, for at most
// `rosettaWait`, again after a restore, and records what the guest answered once a run and once each new reason.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineRunnerRosettaTests {
    let engine = FakeEngine()
    let suspensions = FakeSuspensionStore()
    let place = SuspensionFiles(url: URL(filePath: "/machines/dev.osmate/suspended", directoryHint: .isDirectory))

    var spec: VirtualMachineSpec {
        var spec = Fixtures.spec(name: "dev")
        spec.guestSystem = .linux
        spec.rosetta = true
        spec.suspension = place.url
        return spec
    }

    func running(
        _ spec: VirtualMachineSpec? = nil, rosettaWait: Duration = .seconds(10),
        before start: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in }
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        let spec = spec ?? self.spec
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(10), heartbeatInterval: .milliseconds(20),
                heartbeatTimeout: .milliseconds(200), agentLostAfter: .milliseconds(100),
                unresponsiveAfter: .milliseconds(200), snapshotShownAfter: .seconds(30), snapshotWait: .seconds(1),
                suspendFlush: .milliseconds(300), startNetworkWindow: .zero, rosettaWait: rosettaWait),
            guestAgents: .success(FakeGuestAgent.packages), workerLog: { "worker log" }, suspensions: suspensions)
        engine.prepareGuest = start
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates.contains(.running) }
        let machine = try #require(engine.machines.last)
        return (runner, machine, run, coordinator)
    }

    static func registrations(_ coordinator: FakeWorkerCoordinator) -> [VirtualMachineEvent.Kind] {
        coordinator.events.filter {
            switch $0 {
            case .rosettaRegistered, .rosettaNotRegistered: true
            default: false
            }
        }
    }

    // `vm start --wait agent`, `vm exec` and `osmates run` wait for a ready agent, so none meets a guest without its
    // entry.
    @Test func theAgentIsReadyOnlyAfterRegistration() async throws {
        let clock = ManualClock()
        let (runner, machine, run, coordinator) = try await running(before: { guest in
            guest.rosettaDelay = .seconds(2)
            guest.clock = clock
        })

        try await eventually { machine.guest.rosettaRequests == [false] && clock.sleepers == 1 }
        #expect(coordinator.events.contains { if case .agentConnected = $0 { true } else { false } })
        #expect(await runner.agentStatus().identity == nil, "not handed out while the guest registers")
        #expect(Self.registrations(coordinator).isEmpty)

        clock.advance(by: .seconds(2))
        try await eventually { await runner.agentStatus().identity != nil }
        #expect(Self.registrations(coordinator) == [.rosettaRegistered(byGuest: false)])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aSlowRegistrationHandsTheAgentOutAfterTheWait() async throws {
        let clock = ManualClock()
        let (runner, machine, run, coordinator) = try await running(
            rosettaWait: .milliseconds(200),
            before: { guest in
                guest.rosettaDelay = .seconds(3)
                guest.clock = clock
            })

        try await eventually { await runner.agentStatus().identity != nil }
        #expect(machine.guest.rosettaRequests == [false])
        #expect(Self.registrations(coordinator).isEmpty, "the answer has not come yet")

        clock.advance(by: .seconds(3))
        try await eventually { Self.registrations(coordinator) == [.rosettaRegistered(byGuest: false)] }
        machine.finish(with: .stopped)
        await run.value
    }

    // The restored guest still has the saved run's entry and mount: only the first connection after it asks `again`.
    @Test func registersAgainAfterARestore() async throws {
        var spec = spec
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        let (runner, machine, run, _) = try await running(spec)

        try await eventually { machine.guest.rosettaRequests == [true] }
        machine.guest.disconnect()
        _ = try await runner.guest(.info)
        try await eventually { machine.guest.rosettaRequests == [true, false] }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func recordsRosettaRegisteredOncePerRun() async throws {
        let (runner, machine, run, coordinator) = try await running(before: { $0.rosettaByGuest = true })

        try await eventually { machine.guest.rosettaRequests == [false] }
        machine.guest.disconnect()
        _ = try await runner.guest(.info)
        try await eventually { machine.guest.rosettaRequests.count == 2 }
        try await Task.sleep(for: .milliseconds(100))

        #expect(Self.registrations(coordinator) == [.rosettaRegistered(byGuest: true)])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aRunWithoutTheShareRegistersNothing() async throws {
        var spec = spec
        spec.rosetta = nil
        let (runner, machine, run, coordinator) = try await running(spec)

        try await eventually { await runner.agentStatus().identity != nil }
        #expect(machine.guest.rosettaRequests.isEmpty)
        #expect(Self.registrations(coordinator).isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func recordsEachNewReasonOnce() async throws {
        let first = ServiceError.guestFeatureUnavailable("the guest turned off its binfmt_misc entry rosetta")
        let (runner, machine, run, coordinator) = try await running(before: { $0.rosettaRefusal = first })

        try await eventually { machine.guest.rosettaRequests.count == 1 }
        machine.guest.disconnect()
        _ = try await runner.guest(.info)
        try await eventually { machine.guest.rosettaRequests.count == 2 }
        machine.guest.rosettaRefusal = .guestRequestFailed("cannot register Rosetta with binfmt_misc: Invalid argument")
        machine.guest.disconnect()
        _ = try await runner.guest(.info)
        try await eventually { machine.guest.rosettaRequests.count == 3 }
        machine.guest.rosettaRefusal = nil
        machine.guest.disconnect()
        _ = try await runner.guest(.info)
        try await eventually { Self.registrations(coordinator).count == 3 }

        #expect(
            Self.registrations(coordinator) == [
                .rosettaNotRegistered(reason: "the guest turned off its binfmt_misc entry rosetta"),
                .rosettaNotRegistered(reason: "cannot register Rosetta with binfmt_misc: Invalid argument"),
                .rosettaRegistered(byGuest: false),
            ])
        machine.finish(with: .stopped)
        await run.value
    }

    // A restarted osmatesd keeps the guest's answer on the run's record only from the events it hears.
    @Test func recordsItsAnswerAgainAfterARejoin() async throws {
        let (runner, machine, run, coordinator) = try await running()
        try await eventually { Self.registrations(coordinator).count == 1 }

        await runner.rejoin()

        #expect(
            Self.registrations(coordinator) == [
                .rosettaRegistered(byGuest: false), .rosettaRegistered(byGuest: false),
            ])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(arguments: [true, false])
    func theSuspensionRecordsTheRunsRosetta(_ rosetta: Bool) async throws {
        var spec = self.spec
        spec.rosetta = rosetta ? true : nil
        let (runner, _, run, _) = try await running(spec)
        try await eventually { await runner.agentStatus().identity != nil }

        let suspension = try await runner.suspend(keepingWindow: false)
        await run.value

        #expect(suspension.rosetta == spec.rosetta)
        #expect(suspensions.suspensions[place.url]?.rosetta == spec.rosetta)
    }

    // The guest's refusal reaches the events only as a guest piece (ADR-0102).
    @Test func aHostileGuestsReasonIsAGuestPiece() async throws {
        let (_, machine, run, coordinator) = try await running(before: { HostileGuest.prepare($0) })
        try await eventually { !Self.registrations(coordinator).isEmpty }
        machine.finish(with: .stopped)
        await run.value

        guard case .rosettaNotRegistered(let reason)? = Self.registrations(coordinator).first else {
            Issue.record("no refusal recorded")
            return
        }
        #expect(reason.contains("OSMCANARY"))
        let problems = try VirtualMachineRunnerTests.problems(coordinator)
        #expect(problems.isEmpty, "\(problems)")
        let info = MachineInfo(
            status: VirtualMachineStatus(id: spec.id, name: "dev", state: .running),
            rosetta: RosettaStatus(on: true, availability: .installed, inThisRun: true, guest: .failed(reason: reason)))
        let marked = GuestMarkupScan.problems(
            inEncoded: try VirtualMachineRunnerTests.encoded(info), guestPaths: GuestFields.machineInfo)
        #expect(marked.isEmpty, "\(marked)")
    }
}
