import Foundation
import OSMatesDomain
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
        try await eventually { presenter.openings.count == 1 }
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

    // The worker records an over once per crossing, so one within the half hour is told once it ends, not never.
    @Test func anOverAgainWithinTheHalfHourIsToldWhenItEnds() async throws {
        let id = VirtualMachineID()
        source.set([listed(id, "dev")])
        var timing = Self.short
        timing.repeatAfter = .seconds(2)
        let (notices, running) = makeNotices(timing)
        defer { running.cancel() }

        note(notices, .memoryOverBudget(Self.memory(over: true)), id, "dev")
        try await eventually { seen.count == 1 }
        note(notices, .memoryWithinBudget(Self.memory(over: false)), id, "dev")
        try await eventually { seen.count == 2 }
        note(notices, .memoryOverBudget(Self.memory(over: true)), id, "dev")
        try await settle(notices)
        #expect(seen.count == 2, "not before the half hour ends")
        try await eventually { seen.count == 3 }

        let told = seen
        try #require(told.count == 3)
        let (first, again) = (told[0], told[2])
        #expect(again.id == .memory(id) && !again.isWithdrawn)
        #expect(again.date.timeIntervalSince(first.date) >= timing.repeatAfter.timeInterval - 0.05)
    }

    @Test func anOverThatEndsBeforeTheHalfHourEndsTellsNothing() async throws {
        let (within, stopped, deleted) = (VirtualMachineID(), VirtualMachineID(), VirtualMachineID())
        let machines = [(within, "a"), (stopped, "b"), (deleted, "c")]
        source.set(machines.map { listed($0.0, $0.1) })
        var timing = Self.short
        timing.repeatAfter = .milliseconds(500)
        let (notices, running) = makeNotices(timing)
        defer { running.cancel() }

        for (id, name) in machines {
            note(notices, .memoryOverBudget(Self.memory(over: true)), id, name)
            note(notices, .memoryWithinBudget(Self.memory(over: false)), id, name)
            note(notices, .memoryOverBudget(Self.memory(over: true)), id, name)
        }
        try await settle(notices)
        note(notices, .memoryWithinBudget(Self.memory(over: false)), within, "a")
        note(notices, .state(.stopped, detail: nil), stopped, "b")
        note(notices, .deleted, deleted, "c")
        try await Task.sleep(for: timing.repeatAfter * 2)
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
        try await eventually { seen.count == 1 }
        note(notices, .state(.failed, detail: nil), id, "dev")
        try await settle(notices)

        #expect(seen.map(\.isWithdrawn) == [false, true] && seen.allSatisfy { $0.id == .memory(id) })
    }
}
