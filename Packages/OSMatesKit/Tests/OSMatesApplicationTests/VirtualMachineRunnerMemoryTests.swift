import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// Reads from start to end; records only the watch's changes (ADR-0149).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineRunnerMemoryTests {
    // What a Debug worker's test default would give, changed while the machine runs.
    final class Allowance: Sendable {
        let bytes = Mutex<UInt64?>(512 << 20)
    }

    let spec: VirtualMachineSpec
    let engine = FakeEngine()
    let coordinator: FakeWorkerCoordinator
    let allowance = Allowance()

    init() {
        spec = Fixtures.spec()
        coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
    }

    func makeRunner(_ memory: FakeProcessMemory?) -> VirtualMachineRunner {
        let allowance = allowance
        return VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(10), heartbeatInterval: .milliseconds(20),
                heartbeatTimeout: .milliseconds(200), agentLostAfter: .milliseconds(100),
                unresponsiveAfter: .milliseconds(200), startNetworkWindow: .zero, memoryInterval: .milliseconds(10)),
            guestAgents: .success(FakeGuestAgent.packages), workerLog: { "worker log" }, processMemory: memory,
            memoryAllowance: { allowance.bytes.withLock { $0 } })
    }

    func running(_ memory: FakeProcessMemory?) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>) {
        let runner = makeRunner(memory)
        let spec = spec
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually(every: .milliseconds(5)) { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.first)
        return (runner, machine, run)
    }

    var memoryEvents: [VirtualMachineEvent.Kind] {
        coordinator.events.filter {
            switch $0 {
            case .memoryOverBudget, .memoryWithinBudget: true
            default: false
            }
        }
    }

    static func overs(_ events: [VirtualMachineEvent.Kind]) -> [MachineMemory] {
        events.compactMap { if case .memoryOverBudget(let memory) = $0 { memory } else { nil } }
    }

    static func withins(_ events: [VirtualMachineEvent.Kind]) -> [MachineMemory] {
        events.compactMap { if case .memoryWithinBudget(let memory) = $0 { memory } else { nil } }
    }

    @Test func recordsOnceAMachinePassesItsBudget() async throws {
        let memory = FakeProcessMemory(mebibytes: [100, 900, 900, 900, 900])
        let (_, machine, run) = try await running(memory)
        try await eventually(every: .milliseconds(5)) { memory.reads >= 12 }
        machine.finish(with: .stopped)
        await run.value

        let overs = Self.overs(memoryEvents)
        #expect(overs.count == 1 && memoryEvents.count == 1, "\(memoryEvents)")
        #expect(overs.first?.footprint == 900 << 20 && overs.first?.isOverBudget == true)
        #expect(overs.first?.budget == MemoryBudget(for: spec, allowance: 512 << 20))
    }

    @Test func recordsTheWayBack() async throws {
        let memory = FakeProcessMemory(mebibytes: [900, 900, 900])
        let (_, machine, run) = try await running(memory)
        try await eventually(every: .milliseconds(5)) { Self.overs(memoryEvents).count == 1 }
        memory.then(FakeProcessMemory.reads(mebibytes: [300, 300, 300], peakFrom: 900 << 20))
        try await eventually(every: .milliseconds(5)) { Self.withins(memoryEvents).count == 1 }
        try await eventually(every: .milliseconds(5)) { memory.reads >= 12 }
        machine.finish(with: .stopped)
        await run.value

        let back = try #require(Self.withins(memoryEvents).first)
        #expect(back.footprint == 300 << 20 && back.peak == 900 << 20 && !back.isOverBudget)
        #expect(memoryEvents.count == 2, "\(memoryEvents)")
    }

    @Test func answersTheLatestReadWithItsPeak() async throws {
        let memory = FakeProcessMemory([ProcessFootprint(current: 200 << 20, peak: 260 << 20)])
        let (runner, machine, run) = try await running(memory)
        try await eventually(every: .milliseconds(5)) { try await runner.memory() != nil }
        let answer = try #require(try await runner.memory())
        #expect(answer.footprint == 200 << 20 && answer.peak == 260 << 20 && !answer.isOverBudget)
        #expect(answer.budget.bytes == 512 << 20 && answer.budget.guestMemory == spec.memorySize)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func answersNilBeforeTheFirstRead() async throws {
        let memory = FakeProcessMemory([nil])
        let (runner, machine, run) = try await running(memory)
        try await eventually(every: .milliseconds(5)) { memory.reads >= 3 }
        #expect(try await runner.memory() == nil, "a failed read is no figure")
        memory.then(FakeProcessMemory.reads(mebibytes: [100]))
        try await eventually(every: .milliseconds(5)) { try await runner.memory() != nil }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func watchesAPausedMachine() async throws {
        let memory = FakeProcessMemory(mebibytes: [100])
        let (runner, machine, run) = try await running(memory)
        machine.emit(.paused(.volumeFull(path: "/full/disk.img")))
        try await eventually(every: .milliseconds(5)) { coordinator.reportedStates.last == .paused }
        let paused = memory.reads
        memory.then(FakeProcessMemory.reads(mebibytes: [900, 900, 900]))
        try await eventually(every: .milliseconds(5)) { memory.reads >= paused + 4 }
        try await eventually(every: .milliseconds(5)) { Self.overs(memoryEvents).count == 1 }
        #expect(try await runner.memory()?.isOverBudget == true)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func stopsReadingWhenTheMachineEnds() async throws {
        let memory = FakeProcessMemory(mebibytes: [100])
        let (runner, machine, run) = try await running(memory)
        try await eventually(every: .milliseconds(5)) { memory.reads >= 2 }
        machine.finish(with: .stopped)
        await run.value
        let reads = memory.reads
        try await Task.sleep(for: .milliseconds(100))
        #expect(memory.reads == reads)
        #expect(try await runner.memory() == nil)
    }

    // A restarted osmatesd starts without the notice, so the worker tells it again while it is over.
    @Test func recordsAgainAtARejoinWhileOver() async throws {
        let memory = FakeProcessMemory(mebibytes: [900, 900, 900])
        let (runner, machine, run) = try await running(memory)
        try await eventually(every: .milliseconds(5)) { Self.overs(memoryEvents).count == 1 }
        await runner.rejoin()
        #expect(Self.overs(memoryEvents).count == 2)
        memory.then(FakeProcessMemory.reads(mebibytes: [100, 100, 100], peakFrom: 900 << 20))
        try await eventually(every: .milliseconds(5)) { Self.withins(memoryEvents).count == 1 }
        await runner.rejoin()
        #expect(Self.overs(memoryEvents).count == 2 && Self.withins(memoryEvents).count == 1, "\(memoryEvents)")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func takesTheAllowanceAtEachRead() async throws {
        allowance.bytes.withLock { $0 = nil }
        let memory = FakeProcessMemory(mebibytes: [100])
        let (runner, machine, run) = try await running(memory)
        try await eventually(every: .milliseconds(5)) { memory.reads >= 5 }
        #expect(memoryEvents.isEmpty)
        #expect(try await runner.memory()?.budget.allowance == MemoryBudget.virtualizationAllowance)
        allowance.bytes.withLock { $0 = 16 << 20 }
        try await eventually(every: .milliseconds(5)) { Self.overs(memoryEvents).count == 1 }
        #expect(Self.overs(memoryEvents).first?.budget.bytes == 16 << 20)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func noWatchWithoutAReader() async throws {
        let (runner, machine, run) = try await running(nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(try await runner.memory() == nil && memoryEvents.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }
}
