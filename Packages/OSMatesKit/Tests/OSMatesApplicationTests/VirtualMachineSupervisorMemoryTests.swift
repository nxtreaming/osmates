import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// osmatesd asks a running or paused machine's worker for its memory, within a quick answer (ADR-0149).
extension VirtualMachineSupervisorTests {
    static let workerMemory = MachineMemory(
        footprint: 84 << 20, peak: 90 << 20,
        budget: MemoryBudget(for: Fixtures.spec()), isOverBudget: false)

    @Test func showsTheMemoryOfARunningOrPausedMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        control.memoryResult = Self.workerMemory
        #expect(try await supervisor.info(of: machine.name).memory == Self.workerMemory)

        try await supervisor.report(.paused, detail: Self.fullVolume, for: machine.id)
        #expect(try await supervisor.info(of: machine.name).memory == Self.workerMemory)
        #expect(control.memoryCalls == 2)
    }

    @Test func showsNoMemoryOfAStoppedMachine() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        control.memoryResult = Self.workerMemory
        #expect(try await supervisor.info(of: machine.name).memory == nil)
        #expect(control.memoryCalls == 0)
    }

    // A worker that fails the question, or does not answer it, leaves the memory out and nothing else.
    @Test func showsTheRestWhenTheWorkerDoesNotTellItsMemory() async throws {
        let clock = ManualClock()
        let supervisor = answeringSupervisor(clock: clock)
        let machine = try await libraryMachine(supervisor)
        try await run(machine, in: supervisor)
        control.memoryResult = Self.workerMemory
        control.memoryFailure = .invalidInput("no figure")
        let failed = try await supervisor.info(of: machine.name)
        #expect(failed.memory == nil && failed.status.state == .running && failed.agent != nil)

        control.memoryFailure = nil
        control.hang("memory")
        defer { control.answer("memory") }
        let started = clock.now
        let asking = Task { try await supervisor.info(of: machine.name) }
        try await eventually { control.held("memory") == 1 && clock.sleepers == 1 }
        clock.advance(by: .milliseconds(100))
        let info = try await asking.value
        #expect(started.duration(to: clock.now) < .seconds(5))
        #expect(info.memory == nil)
        #expect(info.status.state == .running && info.shares != nil && info.agent != nil)
    }
}
