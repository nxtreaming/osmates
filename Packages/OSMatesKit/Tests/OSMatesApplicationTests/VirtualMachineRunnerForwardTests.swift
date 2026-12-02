import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A machine's forwards in its worker, from the engine's start to its stop (ADR-0084).
extension VirtualMachineRunnerTests {
    static let web = PortForward(hostPort: 18_080, guestPort: 80)

    func forwardMachine(
        _ forwards: [PortForward], listening: FakeLoopbackListening
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        var spec = spec
        spec.forwards = forwards.isEmpty ? nil : forwards
        let assignment = MachineAssignment(spec: spec)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(
                heartbeatInterval: .milliseconds(20), heartbeatTimeout: .milliseconds(200)),
            guestAgents: .success(FakeGuestAgent.packages), listening: listening,
            socketPairs: {
                (
                    FakeConnectionPair().forward,
                    FileHandle(fileDescriptor: open("/dev/null", O_RDWR), closeOnDealloc: true)
                )
            },
            forwardTiming: PortForwardingTests.quick)
        engine.prepareGuest = { guest in
            guest.tunnels.serve(.echo, on: 80)
            guest.tunnels.serve(.echo, on: 22)
        }
        let made = engine.machines.count
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.dropFirst(made).first)
        return (runner, machine, run, coordinator)
    }

    @Test(.timeLimit(.minutes(1))) func startsForwardsOnceTheEngineRuns() async throws {
        let listening = FakeLoopbackListening()
        let (runner, machine, run, _) = try await forwardMachine([Self.web], listening: listening)

        #expect(listening.isListening(Self.web.hostPort))
        #expect(listening.listens.map(\.probing) == [true])
        #expect(try await runner.forwards().map(\.state) == [.listening])
        let client = try #require(listening.connect(to: Self.web.hostPort))
        try client.write(Data("hi".utf8))
        client.finish()
        #expect(try await client.readAll() == Data("hi".utf8))
        machine.finish(with: .stopped)
        await run.value
    }

    // The worker binds first, and a forward it cannot bind leaves the spec as it was.
    @Test(.timeLimit(.minutes(1))) func aForwardChangeThatCannotBindIsRefused() async throws {
        let listening = FakeLoopbackListening()
        let (runner, machine, run, _) = try await forwardMachine([], listening: listening)
        listening.refuse(Self.web.hostPort, with: .inUse(address: "127.0.0.1:18080"))

        await #expect(throws: ServiceError.self) { try await runner.apply(.forward(Self.web)) }

        #expect(await runner.assignment?.spec.forwards == nil)
        #expect(try await runner.forwards().isEmpty)
        listening.refuse(Self.web.hostPort, with: nil)
        try await runner.apply(.forward(Self.web))
        #expect(await runner.assignment?.spec.forwards == [Self.web])
        try await runner.apply(.unforward(Self.web.key))
        #expect(await runner.assignment?.spec.forwards == nil)
        #expect(!listening.isListening(Self.web.hostPort))
        machine.finish(with: .stopped)
        await run.value
    }

    // A restart of the agent ends the tunnels, not the sockets.
    @Test(.timeLimit(.minutes(1))) func forwardsOutliveAnAgentRestartWithNewTunnels() async throws {
        let listening = FakeLoopbackListening()
        let (_, machine, run, _) = try await forwardMachine([Self.web], listening: listening)
        let before = try #require(listening.connect(to: Self.web.hostPort))
        try before.write(Data("a".utf8))
        try await eventually { machine.guest.tunnels.received(on: 80) == Data("a".utf8) }

        machine.guest.restartAgent()

        try await eventually { before.wasReset }
        let after = try #require(listening.connect(to: Self.web.hostPort))
        try after.write(Data("b".utf8))
        after.finish()
        #expect(try await after.readAll() == Data("b".utf8))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func aStopResetsForwards() async throws {
        let listening = FakeLoopbackListening()
        let (_, machine, run, _) = try await forwardMachine([Self.web], listening: listening)
        let client = try #require(listening.connect(to: Self.web.hostPort))
        try client.write(Data("a".utf8))
        try await eventually { machine.guest.tunnels.received(on: 80) == Data("a".utf8) }

        machine.finish(with: .stopped)
        await run.value

        #expect(client.wasReset)
        #expect(!listening.isListening(Self.web.hostPort))
    }

    // The guest's running time counts toward a tunnel's wait for the agent; a pause does not (ADR-0046).
    @Test(.timeLimit(.minutes(1))) func waitsForTheAgentOnlyWhileTheGuestRuns() async throws {
        let listening = FakeLoopbackListening()
        let (runner, machine, run, _) = try await forwardMachine([], listening: listening)
        _ = try await runner.tunnelAgent(waiting: .seconds(5))
        machine.emit(.paused(Self.volumeFull))
        try await eventually { await runner.pauseReason != nil }

        let waiting = Task { try await runner.tunnelAgent(waiting: .milliseconds(200)) }
        try await Task.sleep(for: .milliseconds(500))
        machine.emit(.resumed)
        _ = try await waiting.value

        machine.guest.answering = .silent
        try await Task.sleep(for: .milliseconds(500))
        await #expect(throws: ServiceError.self) { _ = try await runner.tunnelAgent(waiting: .milliseconds(300)) }
        machine.guest.answerAgain()
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(.timeLimit(.minutes(1))) func opensAGuestStreamThroughTheAgent() async throws {
        let listening = FakeLoopbackListening()
        let (runner, machine, run, _) = try await forwardMachine([], listening: listening)

        _ = try await runner.openGuestStream(port: 22)

        #expect(machine.guest.tunnels.opened.map(\.port) == [22])
        await #expect(throws: ServiceError.self) { _ = try await runner.openGuestStream(port: 23) }
        machine.finish(with: .stopped)
        await run.value
    }
}
