import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A running machine on the fake engine, with the Mac's sleep, its keep-awake assertion and its own path as a test
// drives them (ADR-0109). The runner counts every wait on `clock`, which a test that passes a ManualClock moves.
struct RunnerWorld {
    let engine = FakeEngine()
    let coordinator: FakeWorkerCoordinator
    let idleSleep = FakeIdleSleepPrevention()
    let path = FakeInternetPath()
    let host = FakeHostNetwork([IPv4Address(0x0808_0808)])
    let hostSleep = FakeHostSleep()
    let runner: VirtualMachineRunner
    let spec: VirtualMachineSpec

    init(
        spec: VirtualMachineSpec = Fixtures.spec(), windows: Bool = false,
        clock: any Clock<Duration> = SuspendingClock(),
        timing adjust: (inout VirtualMachineRunner.Timing) -> Void = { _ in }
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
        var timing = Self.timing(clock: clock)
        adjust(&timing)
        runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: host,
            retryDelays: [.milliseconds(1)], timing: timing,
            guestAgents: .success(FakeGuestAgent.packages), screenReader: windows ? FakeTextRecognizer() : nil,
            idleSleep: idleSleep, internetPath: path)
    }

    // Heartbeats 20 ms apart and short waits, so that a test on the suspending clock ends in moments.
    static func timing(clock: any Clock<Duration> = SuspendingClock()) -> VirtualMachineRunner.Timing {
        VirtualMachineRunner.Timing(
            guestAgentWait: .seconds(10), heartbeatInterval: .milliseconds(20),
            heartbeatTimeout: .milliseconds(200), agentLostAfter: .milliseconds(100),
            unresponsiveAfter: .milliseconds(200), agentUpdateWait: .seconds(10),
            shutDownRequestShown: .milliseconds(400), snapshotWait: .seconds(1),
            shutdownWatch: .milliseconds(200), windowsShutdownStall: .seconds(30), lateAgentEvery: .seconds(60),
            screenReadWait: .seconds(1), stopReadPause: .milliseconds(20), displayWake: .zero,
            addressWithin: .milliseconds(200), addressPoll: .milliseconds(10), addressRecheck: .milliseconds(20),
            readinessRecheck: .seconds(30), probeTimeout: .milliseconds(100), startNetworkWindow: .zero,
            wakeRecheck: .milliseconds(20), pathSteady: .milliseconds(20), pathWait: .milliseconds(500),
            lossJoinEvery: .seconds(60), clock: clock)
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
        try await eventually { coordinator.reportedStates == [.running] }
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

    static let didNotComeBack = "The network did not come back after the Mac woke"
    static let joinedAgain = "Joined the network again."
    static let attachmentDropped = MachineEvent.networkLost("The network attachment was disconnected.")
}

extension VirtualMachineRunner {
    var networkJoinsAsked: Int { networkJoins.asked }
}

// Moves `clock` by `step` while something waits on it, until `condition` holds, so that the loops on it go round as
// they would in time.
func drive(
    _ clock: ManualClock, by step: Duration = .milliseconds(20), until condition: @escaping () async throws -> Bool
) async throws {
    try await eventually(timeout: .seconds(30)) {
        if try await condition() { return true }
        if clock.sleepers > 0 {
            clock.advance(by: step)
        }
        return false
    }
}
