import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A running machine on the fake engine, with the Mac's sleep, its keep-awake assertion and its own path as a test
// drives them (ADR-0109).
struct HostSleepWorld {
    let engine = FakeEngine()
    let coordinator: FakeWorkerCoordinator
    let idleSleep = FakeIdleSleepPrevention()
    let path = FakeInternetPath()
    let host = FakeHostNetwork([IPv4Address(0x0808_0808)])
    let hostSleep = FakeHostSleep()
    let runner: VirtualMachineRunner
    let spec: VirtualMachineSpec

    init(
        spec: VirtualMachineSpec = Fixtures.spec(), guestAgentWait: Duration = .seconds(10),
        agentUpdateWait: Duration = .seconds(10), wakeRecheck: Duration = .milliseconds(20),
        pathSteady: Duration = .milliseconds(20), pathWait: Duration = .milliseconds(500),
        lossJoinEvery: Duration = .seconds(60), heartbeatTimeout: Duration = .milliseconds(200), windows: Bool = false,
        guestClock: (@Sendable () -> SuspendingClock.Instant)? = nil
    ) {
        var spec = spec
        if windows {
            spec.boot = .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/machine/nvram.bin"),
                    processor: .standard))
            spec.guestSystem = .windows
            spec.display = DisplaySpec(width: 800, height: 600)
        }
        self.spec = spec
        coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        var timing = VirtualMachineRunner.Timing(
            guestAgentWait: guestAgentWait, heartbeatInterval: .milliseconds(20),
            heartbeatTimeout: heartbeatTimeout, agentLostAfter: .milliseconds(100),
            unresponsiveAfter: .milliseconds(200), agentUpdateWait: agentUpdateWait,
            shutDownRequestShown: .milliseconds(400), snapshotWait: .seconds(1),
            shutdownWatch: .milliseconds(200), windowsShutdownStall: .seconds(30), lateAgentEvery: .seconds(60),
            screenReadWait: .seconds(1), stopReadPause: .milliseconds(20), displayWake: .zero,
            addressWithin: .milliseconds(200), addressPoll: .milliseconds(10), addressRecheck: .milliseconds(20),
            readinessRecheck: .seconds(30), probeTimeout: .milliseconds(100), startNetworkWindow: .zero,
            wakeRecheck: wakeRecheck, pathSteady: pathSteady, pathWait: pathWait, lossJoinEvery: lossJoinEvery)
        if let guestClock {
            timing.guestClock = guestClock
        }
        runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: host,
            retryDelays: [.milliseconds(1)], timing: timing,
            guestAgents: .success(FakeGuestAgent.packages), screenReader: windows ? FakeTextRecognizer() : nil,
            idleSleep: idleSleep, internetPath: path)
    }

    func run(
        sharedNetwork: NetworkLease? = nil, before start: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in }
    ) async throws -> (FakeMachine, Task<Void, Never>) {
        let system = spec.guestSystem ?? .linux
        engine.prepareGuest = { guest in
            guest.identity = FakeGuestAgent.identity(system: system)
            start(guest)
        }
        let run = Task { [runner, spec] in
            await runner.run(MachineAssignment(spec: spec, sharedNetwork: sharedNetwork))
        }
        try await Self.eventually { coordinator.reportedStates == [.running] }
        return (try #require(engine.machines.first), run)
    }

    // The follower answers the sleep, as the worker's does.
    func follow(answerLimit: Duration = .seconds(5)) -> Task<Void, Never> {
        following(answerLimit: answerLimit).run
    }

    func following(answerLimit: Duration) -> (follower: HostSleepFollower, run: Task<Void, Never>) {
        let follower = HostSleepFollower(sleep: hostSleep, runner: runner, answerLimit: answerLimit)
        return (follower, Task { await follower.run() })
    }

    func networks() -> [GuestNetwork] {
        coordinator.events.compactMap { if case .networkChanged(let network) = $0 { network } else { nil } }
    }

    var details: [String] {
        coordinator.reports.compactMap(\.detail)
    }

    static func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }

    static let didNotComeBack = "The network did not come back after the Mac woke"
    static let joinedAgain = "Joined the network again."
    static let attachmentDropped = MachineEvent.networkLost("The network attachment was disconnected.")
}

extension VirtualMachineRunner {
    var networkJoinsAsked: Int { networkJoins.asked }
}
