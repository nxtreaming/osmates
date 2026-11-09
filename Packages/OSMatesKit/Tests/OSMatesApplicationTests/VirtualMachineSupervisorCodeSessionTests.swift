import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The snapshot `osmates code` takes at each open: automatic, kept by the policy's Keep, with memory only as the policy
// says and only of a running machine (ADR-0163).
extension VirtualMachineSupervisorTests {
    @Test func aCodingSessionsSnapshotsAreKeptByThePolicysKeep() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine("web-code", in: supervisor)
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(keep: 2)), of: "web-code")
        let manual = try await supervisor.createSnapshot(of: "web-code", named: "mine", includingMemory: false)

        var taken: [SnapshotRecord] = []
        for agent in [CodingAgent.claude, .codex, .claude] {
            taken.append(try await supervisor.snapshotCodeSession(of: "web-code", agent: agent))
        }

        #expect(taken.map(\.origin.kind) == [.codeSession, .codeSession, .codeSession])
        #expect(taken.allSatisfy { !$0.includesMemory && !$0.isKept })
        #expect(taken.last?.name.hasPrefix("Before Claude Code, ") == true)
        let left = try await supervisor.snapshots(of: "web-code", includingReclaimableBytes: false).map(\.record.id)
        #expect(Set(left) == Set([manual.id] + taken.suffix(2).map(\.id)), "the oldest session's went")
    }

    @Test func aCodingSessionsSnapshotSavesMemoryOfARunningMachineAsThePolicySays() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine("web-code", in: supervisor)
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(includesMemory: true)), of: "web-code")

        let stopped = try await supervisor.snapshotCodeSession(of: "web-code", agent: .claude)
        #expect(!stopped.includesMemory, "a stopped machine has no memory to save")

        _ = try await runMachine(machine, in: supervisor)
        let running = try await supervisor.snapshotCodeSession(of: "web-code", agent: .claude)
        #expect(running.includesMemory && running.origin.kind == .codeSession)
    }

    @Test func aTemplateTakesNoCodingSessionsSnapshot() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine("base", in: supervisor)
        _ = try await supervisor.makeTemplate(of: "base")
        await #expect(throws: ServiceError.machineIsTemplate("base")) {
            try await supervisor.snapshotCodeSession(of: "base", agent: .claude)
        }
    }
}
