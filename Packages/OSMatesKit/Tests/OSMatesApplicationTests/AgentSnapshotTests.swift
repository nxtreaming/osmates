import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The snapshots an agent takes carry its client, are kept by the policy's Keep and need the room a program's in the
// guest needs; the person's stay manual (ADR-0079).
@Suite(.timeLimit(.minutes(1))) struct AgentSnapshotTests {
    let world = AgentWorld()

    @Test func aSessionThatTakesEightKeepsTheFiveNewestAndThoseThePersonKept() async throws {
        let machine = try await world.machine()
        try await world.grant([.snapshots], on: .machine("dev"))
        let persons = try await world.supervisor.createSnapshot(of: "dev", named: "mine", includingMemory: false)
        let gate = world.gate(try await world.session())

        for number in 1...8 {
            let taken = try await gate.createSnapshot(
                of: machine.name, named: "agent \(number)", includingMemory: false)
            #expect(taken.origin == .agent(client: "claude-code"))
            if number == 2 {
                _ = try await world.supervisor.editSnapshot("agent 2", of: "dev", SnapshotEdit(isKept: true))
            }
        }

        let records = try await world.supervisor.snapshotRecords(of: "dev")
        #expect(
            records.filter { $0.origin.kind == .agent }.map(\.name) == [
                "agent 2", "agent 4", "agent 5", "agent 6", "agent 7", "agent 8",
            ])
        #expect(records.contains { $0.id == persons.id && $0.origin == .manual })
        #expect(records.filter { $0.session != nil }.count == 1, "the session's snapshot follows its own rule")
    }

    // Beside the 6 GiB every snapshot keeps, the disk as it is now: 40 GiB of it on a volume with 44 GiB free.
    @Test func aSnapshotUnderTheFloorIsRefusedWithItsReason() async throws {
        let machine = try await world.machine()
        try await world.grant([.snapshots], on: .machine("dev"))
        await world.store.setDiskUsage(DiskUsage(size: 64 << 30, allocated: 40 << 30), of: machine.id)
        await world.store.setVolume(LibraryVolume(name: "Macintosh HD", available: 50 << 30, free: 44 << 30))
        let gate = world.gate(try await world.session())

        await #expect(
            throws: ServiceError.snapshotFailed(
                SnapshotRoom(free: 44 << 30, allocated: 40 << 30).refusal(of: "dev", by: .agent) ?? "")
        ) {
            _ = try await gate.createSnapshot(of: machine.name, named: "agent", includingMemory: false)
        }

        let records = try await world.supervisor.snapshotRecords(of: "dev")
        #expect(!records.contains { $0.origin.kind == .agent })
        #expect(records.contains { $0.session != nil }, "the session's snapshot needs the floor alone")
        let persons = try await world.supervisor.createSnapshot(of: "dev", named: "mine", includingMemory: false)
        #expect(persons.origin == .manual)
    }

    // What the app and the command line reach through osmatesd: never pruned, whatever Keep says.
    @Test func thePersonsSnapshotsStayManual() async throws {
        _ = try await world.machine()
        _ = try await world.supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(keep: 1)), of: "dev")

        for number in 1...3 {
            let taken = try await world.supervisor.createSnapshot(
                of: "dev", named: "mine \(number)", includingMemory: false)
            #expect(taken.origin == .manual)
        }

        #expect(
            try await world.supervisor.snapshotRecords(of: "dev").map(\.name) == ["mine 1", "mine 2", "mine 3"])
    }
}
