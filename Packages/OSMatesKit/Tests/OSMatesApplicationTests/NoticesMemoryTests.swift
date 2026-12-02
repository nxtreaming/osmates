import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// An over-budget machine is told, an agent's too, until it comes back, stops or goes (ADR-0149).
extension NoticesTests {
    static func memory(over: Bool) -> MachineMemory {
        MachineMemory(
            footprint: over ? 600 << 20 : 100 << 20, peak: 600 << 20, budget: MemoryBudget(for: Fixtures.spec()),
            isOverBudget: over)
    }

    @Test func tellsOfALibraryMachineOverItsMemoryBudget() async throws {
        let (person, agents) = (VirtualMachineID(), VirtualMachineID())
        source.set([listed(person, "dev"), listed(agents, "sandbox", creator: "claude", state: .paused)])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .memoryOverBudget(Self.memory(over: true)), person, "dev")
        note(notices, .memoryOverBudget(Self.memory(over: true)), agents, "sandbox")
        try await settle(notices)

        #expect(seen.map(\.id) == [.memory(person), .memory(agents)])
        #expect(
            seen.map(\.subject) == [
                .overMemoryBudget(machine: person, name: "dev", memory: Self.memory(over: true)),
                .overMemoryBudget(machine: agents, name: "sandbox", memory: Self.memory(over: true)),
            ])
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { presenter.openings.count == 1 }
    }

    @Test func withdrawsTheMemoryNotice() async throws {
        let (within, stopped, deleted) = (VirtualMachineID(), VirtualMachineID(), VirtualMachineID())
        source.set([listed(within, "a"), listed(stopped, "b"), listed(deleted, "c")])
        let (notices, running) = makeNotices()
        defer { running.cancel() }
        for (id, name) in [(within, "a"), (stopped, "b"), (deleted, "c")] {
            note(notices, .memoryOverBudget(Self.memory(over: true)), id, name)
        }
        try await settle(notices)
        #expect(try await current(notices).filter { !$0.isWithdrawn }.count == 3)

        note(notices, .state(.paused, detail: nil), stopped, "b")
        try await settle(notices)
        #expect(try await current(notices).filter { !$0.isWithdrawn }.count == 3, "a pause keeps it")

        note(notices, .memoryWithinBudget(Self.memory(over: false)), within, "a")
        note(notices, .state(.stopped, detail: nil), stopped, "b")
        note(notices, .deleted, deleted, "c")
        try await settle(notices)
        #expect(try await current(notices).allSatisfy(\.isWithdrawn))
        #expect(Set(seen.filter(\.isWithdrawn).map(\.id)) == [.memory(within), .memory(stopped), .memory(deleted)])
    }

    @Test func leavesOutAMachineFromASpecFileAndAnInstallation() async throws {
        let (fromFile, installing) = (VirtualMachineID(), VirtualMachineID())
        source.set([listed(installing, "win11", installing: true)])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .memoryOverBudget(Self.memory(over: true)), fromFile, "uefi")
        note(notices, .memoryOverBudget(Self.memory(over: true)), installing, "win11")
        try await settle(notices)

        #expect(seen.isEmpty)
    }

    @Test func tellsOnceInHalfAnHour() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .memoryOverBudget(Self.memory(over: true)), id, "dev")
        note(notices, .memoryWithinBudget(Self.memory(over: false)), id, "dev")
        note(notices, .memoryOverBudget(Self.memory(over: true)), id, "dev")
        try await settle(notices)

        #expect(seen.filter { !$0.isWithdrawn }.count == 1)
        #expect(seen.map(\.isWithdrawn) == [false, true])
    }

    // The half hour on a clock the test moves, which the waits sleep on too.
    func halfHour(_ clock: ManualClock) -> Notices.Timing {
        let start = ContinuousClock.now
        var timing = Self.short
        timing.alertClock = { start + clock.now.offset }
        timing.waitClock = clock
        return timing
    }

    // The worker records an over once per crossing, so one within the half hour is told once it ends, not never.
    @Test func anOverAgainWithinTheHalfHourIsToldWhenItEnds() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        let clock = ManualClock()
        let timing = halfHour(clock)
        let (notices, running) = makeNotices(timing)
        defer { running.cancel() }

        note(notices, .memoryOverBudget(Self.memory(over: true)), id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 1 }
        note(notices, .memoryWithinBudget(Self.memory(over: false)), id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 2 }
        note(notices, .memoryOverBudget(Self.memory(over: true)), id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == 1 }
        clock.advance(by: timing.repeatAfter - .seconds(1))
        try await settle(notices)
        #expect(seen.count == 2, "not before the half hour ends")
        clock.advance(by: .seconds(1))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 3 }

        let again = try #require(seen.last)
        #expect(again.id == .memory(id) && !again.isWithdrawn)
    }

    @Test func anOverThatEndsBeforeTheHalfHourEndsTellsNothing() async throws {
        let (within, stopped, deleted) = (VirtualMachineID(), VirtualMachineID(), VirtualMachineID())
        let machines = [(within, "a"), (stopped, "b"), (deleted, "c")]
        source.set(machines.map { listed($0.0, $0.1) })
        let clock = ManualClock()
        let timing = halfHour(clock)
        let (notices, running) = makeNotices(timing)
        defer { running.cancel() }

        for (id, name) in machines {
            note(notices, .memoryOverBudget(Self.memory(over: true)), id, name)
            note(notices, .memoryWithinBudget(Self.memory(over: false)), id, name)
            note(notices, .memoryOverBudget(Self.memory(over: true)), id, name)
        }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { clock.sleepers == machines.count }
        note(notices, .memoryWithinBudget(Self.memory(over: false)), within, "a")
        note(notices, .state(.stopped, detail: nil), stopped, "b")
        note(notices, .deleted, deleted, "c")
        try await settle(notices)
        #expect(clock.sleepers == 0, "the ends dropped the waits")
        clock.advance(by: timing.repeatAfter * 2)
        try await settle(notices)

        #expect(seen.filter { !$0.isWithdrawn }.count == 3, "\(seen.map(\.id))")
        #expect(try await current(notices).allSatisfy(\.isWithdrawn))
    }

    @Test func leavesOutAMachineThatNoLongerRuns() async throws {
        let (stopped, failed) = (VirtualMachineID(), VirtualMachineID())
        source.set([listed(stopped, "a", state: .stopped), listed(failed, "b", state: .failed)])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .memoryOverBudget(Self.memory(over: true)), stopped, "a")
        note(notices, .memoryOverBudget(Self.memory(over: true)), failed, "b")
        try await settle(notices)

        #expect(seen.isEmpty)
    }

    @Test func aFailedMachineWithdrawsItsMemoryNotice() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .memoryOverBudget(Self.memory(over: true)), id, "dev")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.count == 1 }
        note(notices, .state(.failed, detail: nil), id, "dev")
        try await settle(notices)

        #expect(seen.map(\.isWithdrawn) == [false, true] && seen.allSatisfy { $0.id == .memory(id) })
    }
}
