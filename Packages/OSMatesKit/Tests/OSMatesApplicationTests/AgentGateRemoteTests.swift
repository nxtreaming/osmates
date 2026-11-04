import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0150 point 8.
@Suite(.timeLimit(.minutes(1))) struct AgentGateRemoteTests {
    let world = AgentWorld()
    let remote: RemoteSessions

    init() {
        let world = world
        remote = RemoteSessions(
            store: FakeRemoteStore(settings: RemoteSettings(local: true)), access: world.access,
            launcher: FakeRemoteHelperLauncher(), now: { world.clock.now },
            sessionEnded: { await world.supervisor.agentSessionEnded($0) })
    }

    func session(_ token: RemoteTokenCreated, era: RemoteEra = .modern) async throws -> AgentSession {
        try await remote.open(
            RemoteAgentHello(
                credential: .token(RemoteTokenDigest(of: token.secret)), era: era, address: "127.0.0.1:52144")
        ).0
    }

    func reason(_ body: () async throws -> Void) async -> PermissionDenial.Reason? {
        do {
            try await body()
        } catch ServiceError.notPermitted(let denial) {
            return denial.reason
        } catch {
            Issue.record("not a denial: \(error)")
        }
        return nil
    }

    static let program = GuestProcessRequest(["id"])

    @Test func aTokensProfileBoundsItsSessions() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let token = try await remote.createRemoteToken(RemoteTokenRequest(name: "watcher", profile: .readOnly))
        let gate = world.gate(try await session(token))
        try await world.grant([.observe, .execAdmin], on: .machine("dev"), to: token.token.client.key, for: .always)

        _ = try await gate.info(of: "dev")
        let refused = await reason {
            _ = try await gate.guest(
                .startProcess(Self.program, id: "0123456789abcdef", again: false), in: machine.id)
        }
        #expect(refused == .profile(.readOnly))
    }

    @Test func aRemoteSessionAsksForWhatItsClientLacksAndIsAllowed() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let token = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let gate = world.gate(try await session(token))

        let ticket = try await world.ticket { _ = try await gate.info(of: "dev") }
        let question = try await world.question(ticket)
        #expect(question.client.key == token.token.client.key && question.transport == .http)
        try await world.access.answer(ticket.id, with: .allow(duration: .session, scopes: [.observe]))
        _ = try await gate.info(of: "dev")
    }

    // As for osmates mcp: a narrowing takes the session's lease, a widening is the person's (ADR-0086 decision 13).
    @Test func aRemoteSessionNarrowsNetworkAccessUnderItsLeaseAndNeverWidensIt() async throws {
        let machine = try await world.machine()
        let token = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let session = try await session(token)
        let gate = world.gate(session)
        try await world.grant([.network], on: .machine("dev"), to: token.token.client.key, for: .always)

        _ = try await gate.change(.egress(.mode(.blocked)), of: machine.name)
        #expect(try await world.supervisor.info(of: machine.name).control?.holder.session == session.id)
        #expect(await reason { _ = try await gate.change(.egress(.mode(.open)), of: machine.name) } == .personOnly)
        #expect(try await world.library.machine(named: machine.name).egress == .blocked)
    }

    @Test func sessionGrantsAreEachSessionsOwnAndEndWithIt() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let token = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let first = try await session(token, era: .legacy)
        let second = try await session(token, era: .legacy)
        #expect(first.id != second.id && first.client == second.client)

        let ticket = try await world.ticket { _ = try await world.gate(first).info(of: "dev") }
        try await world.access.answer(ticket.id, with: .allow(duration: .session, scopes: [.observe]))
        _ = try await world.gate(first).info(of: "dev")
        _ = try await world.ticket { _ = try await world.gate(second).info(of: "dev") }

        try await world.grant([.observe], on: .machine("dev"), to: token.token.client.key, for: .always)
        _ = try await world.gate(second).info(of: "dev")
        try await remote.endRemoteSession(try #require(first.id.remote))
        #expect(await reason { _ = try await world.gate(first).info(of: "dev") } == .sessionEnded)
        _ = try await world.gate(second).info(of: "dev")
    }
}
