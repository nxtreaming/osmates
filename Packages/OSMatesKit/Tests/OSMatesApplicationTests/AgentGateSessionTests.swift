import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// What a session started and the clones bound to it belong to the session, whichever connection's gate asks: each
// `osmates agent` command has its own (ADR-0143).
extension AgentGateTests {
    // Claude Code (300) runs `osmates agent` through zsh (400).
    func commandSession(_ process: Int32) async throws -> AgentSession {
        world.processes.run(300, startedAt: Date(timeIntervalSince1970: 300), parent: 1)
        world.processes.run(400, startedAt: Date(timeIntervalSince1970: 400), parent: 300)
        world.identities.sign(try #require(world.processes.owner(300)), as: AgentWorld.claude)
        world.identities.sign(try #require(world.processes.owner(400)), as: FakeCodeIdentity.platform("/bin/zsh"))
        return try await world.command(process, parent: 400).session
    }

    // The job's program runs until it is signalled, so the cancel, not its own end, ends the job.
    @Test func aJobOneCommandStartedIsTheNextOnes() async throws {
        world.control.guest.endless = ["sleep"]
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.grant([.execAdmin], on: .machine("dev"), for: .always)
        let starting = world.gate(try await commandSession(600))
        let next = world.gate(try await commandSession(601))
        let other = world.gate(try await world.session(500, client: AgentWorld.codex, clientProcess: 350))

        let job = try await starting.startJob(
            .execute(machine: "dev", process: GuestProcessRequest(["sleep", "5"]), input: nil), media: nil)
        let id = "0123456789abcdef"
        _ = try await starting.guest(
            .startProcess(GuestProcessRequest(["sleep", "5"]), id: id, again: false), in: machine.id)

        await #expect(throws: ServiceError.notThisSessionsJob(job.id.description)) { try await other.cancelJob(job.id) }
        _ = try await next.guest(.signalProcess(process: id, signal: .terminate), in: machine.id)
        try await next.cancelJob(job.id)
        #expect(try await world.queue.job(job.id, waiting: .seconds(5)).state == .cancelled)
    }

    @Test func aReadOneCommandGotIsTheNextOnes() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.grant([.observe], on: .machine("dev"), for: .always)
        let reading = world.gate(try await commandSession(600))
        let next = world.gate(try await commandSession(601))
        let other = world.gate(try await world.session(500, client: AgentWorld.codex, clientProcess: 350))

        let first = try await read(reading, .tree(AccessibilityTreeRequest(), mode: .interactive), on: machine.id)

        let changes = try await read(next, .changes(since: first.id, timeout: .seconds(5)), on: machine.id)
        #expect(changes.mode == .interactive && changes.changes?.since == first.id)
        await #expect(throws: ServiceError.noSuchElementRead(first.id)) {
            try await read(other, .changes(since: first.id, timeout: .seconds(5)), on: machine.id)
        }
    }

    @Test func aBoundCloneBelongsToTheSession() async throws {
        _ = try await world.machine()
        try await world.grant([.lifecycle], on: .machine("dev"))
        try await world.grant([.lifecycle], on: .newMachines)
        let session = try await commandSession(600)

        let clone = try await world.gate(session).cloneMachine(
            CloneRequest(source: "dev", name: "copy", isEphemeral: true, boundToSession: true))

        #expect(clone.owner == session.id.process, "the client's process, not the command's")
        #expect(clone.isEphemeral)
    }

    @Test func anAgentNamesNoOwnerProcess() async throws {
        _ = try await world.machine()
        try await world.grant([.lifecycle], on: .machine("dev"))
        try await world.grant([.lifecycle], on: .newMachines)
        let gate = world.gate(try await world.session())

        await #expect(throws: ServiceError.self) {
            _ = try await gate.cloneMachine(CloneRequest(source: "dev", name: "copy", ownerProcess: 1))
        }
        await #expect(throws: ServiceError.self) {
            _ = try await gate.startJob(
                .cloneMachine(CloneRequest(source: "dev", name: "copy", ownerProcess: 1)), media: nil)
        }
        await #expect(throws: ServiceError.self, "the person's own clone is not bound to a session") {
            _ = try await world.supervisor.clone(CloneRequest(source: "dev", name: "copy", boundToSession: true))
        }
    }
}
