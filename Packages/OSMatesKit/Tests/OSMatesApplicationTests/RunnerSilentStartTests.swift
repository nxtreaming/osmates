import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// A Linux guest that writes nothing to its disks and never answers after its start is logged once, with its Secure
// Boot setting.
@Suite(.timeLimit(.minutes(1))) struct RunnerSilentStartTests {
    let engine = FakeEngine()
    let log = Log()

    final class Log: Sendable {
        let lines = Mutex<[String]>([])
    }

    static func spec(secureBoot: Bool?) -> VirtualMachineSpec {
        VirtualMachineSpec(
            name: "fedora", cpuCount: 2, memorySize: 2 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/fedora/nvram.bin"), secureBoot: secureBoot)),
            disks: [DiskSpec(image: URL(filePath: "/fedora/disk.img"))], guestSystem: .linux)
    }

    func run(_ spec: VirtualMachineSpec, guestAgentWait: Duration = .milliseconds(300)) -> (
        task: Task<Void, Never>, coordinator: FakeWorkerCoordinator
    ) {
        engine.prepareGuest = { $0.isReachable = false }
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let log = log
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: guestAgentWait, heartbeatInterval: .milliseconds(20),
                heartbeatTimeout: .milliseconds(200)),
            guestAgents: .success(FakeGuestAgent.packages), log: { line in log.lines.withLock { $0.append(line) } })
        return (Task { await runner.run(MachineAssignment(spec: spec)) }, coordinator)
    }

    var silentLines: [String] {
        log.lines.withLock { $0 }.filter { $0.hasPrefix("The guest wrote nothing to its disks") }
    }

    func stop(_ task: Task<Void, Never>) async {
        engine.machines.first?.finish(with: .stopped)
        await task.value
    }

    @Test func aGuestThatNeverWritesNorAnswersIsLoggedOnceWithItsSecureBoot() async throws {
        let (task, _) = run(Self.spec(secureBoot: true))
        let deadline = ContinuousClock.now + .seconds(20)
        while silentLines.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(
            silentLines == [
                "The guest wrote nothing to its disks and its agent never answered 300 milliseconds after the start, "
                    + "with Secure Boot on."
            ])
        await stop(task)
    }

    // A booting guest's agent is tried every 100 ms, so five refused tries cost about half a second, where the
    // half-second wait between tries made them two and a half (ADR-0162).
    @Test func aBootingGuestsAgentIsTriedOften() async throws {
        let (task, coordinator) = run(Self.spec(secureBoot: nil), guestAgentWait: .seconds(10))
        let deadline = ContinuousClock.now + .seconds(20)
        while coordinator.reportedStates != [.running], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let machine = try #require(engine.machines.first)
        machine.refuseGuestAgentConnections(5)
        let listens = ContinuousClock.now
        machine.guest.isReachable = true
        while machine.guestAgentConnections == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let took = ContinuousClock.now - listens
        #expect(machine.guestAgentConnections > 0)
        #expect(took < .milliseconds(1500), "\(took)")
        await stop(task)
    }

    // A wait well over a loaded host's gap between the start and the first write.
    @Test func aGuestThatWritesIsNotLogged() async throws {
        let (task, coordinator) = run(Self.spec(secureBoot: nil), guestAgentWait: .seconds(2))
        let deadline = ContinuousClock.now + .seconds(20)
        while coordinator.reportedStates != [.running], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let machine = try #require(engine.machines.first)
        for count in 1...75 {
            machine.setDiskWrites(UInt64(count))
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(silentLines.isEmpty)
        await stop(task)
    }
}
