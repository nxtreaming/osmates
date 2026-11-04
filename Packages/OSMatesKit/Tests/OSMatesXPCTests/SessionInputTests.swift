import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesXPC

// A client session's end reaches osmatesd once its last input request has replied (ADR-0074).
@Suite(.timeLimit(.minutes(1))) struct SessionInputTests {
    let sessions = FakeClientSessions()

    @Test func endsOnceTheLastReplyIsIn() async {
        let input = SessionInput(sessions: sessions)
        input.began()
        input.began()

        await input.ended()
        #expect(sessions.endedSessions.isEmpty)
        await input.replied()
        #expect(sessions.endedSessions.isEmpty)
        await input.replied()

        #expect(sessions.endedSessions == [input.caller])
    }

    @Test func aSessionWithNothingInFlightEndsAtOnce() async {
        let input = SessionInput(sessions: sessions)
        input.began()
        await input.replied()
        #expect(sessions.endedSessions.isEmpty, "the session goes on")

        await input.ended()

        #expect(sessions.endedSessions == [input.caller])
    }

    // XPC does not say that a session's messages come before its end.
    @Test func aRequestAfterTheEndIsReleasedToo() async {
        let input = SessionInput(sessions: sessions)
        await input.ended()

        input.began()
        await input.replied()

        #expect(sessions.endedSessions == [input.caller, input.caller])
    }

    @Test func eachSessionHasACallerOfItsOwn() {
        let first = SessionInput(sessions: sessions)
        let second = SessionInput(sessions: sessions)

        #expect(first.caller != second.caller)
        guard case .client = first.caller else {
            Issue.record("\(first.caller)")
            return
        }
    }

    // An agent's session: the client process above `osmates agent`, whose connections share one caller (ADR-0143).
    static let client = MachineOwner(processIdentifier: 300, startedAt: Date(timeIntervalSince1970: 300))
    static let session = AgentSession(
        id: .process(client),
        client: AgentClient(
            signature: FakeCodeIdentity.team(
                "/usr/local/bin/claude", identifier: "claude", team: "T", organization: "O")),
        profile: .full, transport: .command)

    // A hello that opened the session or joined it, once the trail wrote its open record.
    func connection(of inputs: AgentInputs) async throws -> Peer {
        let peer = Peer(role: .commandLine, sessions: sessions)
        let input = await inputs.join(Self.session, sessions: sessions, record: {})
        peer.share(try #require(input))
        return peer
    }

    @Test func heldInputOutlivesACommand() async throws {
        let inputs = AgentInputs()
        let first = try await connection(of: inputs)
        first.input.began()
        await first.input.replied()
        await first.connectionEnded()
        let second = try await connection(of: inputs)

        #expect(sessions.endedSessions.isEmpty, "the key_down stays down for the next command")
        #expect(second.input === first.input)
        #expect(second.input.caller == .agent(.process(Self.client)))
    }

    @Test func heldInputGoesUpWhenTheSessionEnds() async throws {
        let inputs = AgentInputs()
        let peer = try await connection(of: inputs)
        peer.input.began()
        await peer.input.replied()
        await peer.connectionEnded()
        inputs.helloBegan()

        await inputs.end(Self.session)?.ended()

        #expect(sessions.endedSessions == [.agent(.process(Self.client))])
        #expect(
            await inputs.join(Self.session, sessions: sessions, record: {}) == nil, "a command on its way gets none")
        inputs.helloAnswered()
        #expect(inputs.isEmpty)
    }

    // Two hellos of one session at once: the first to get here has the trail record the opening, and the other gets
    // the same caller only after that record (ADR-0143).
    @Test func aSecondHelloWaitsForTheOpenRecord() async throws {
        let (inputs, sessions) = (AgentInputs(), sessions)
        let (begun, begin) = AsyncStream<Void>.makeStream()
        let (written, write) = AsyncStream<Void>.makeStream()
        let order = Locked<[String]>([])
        let first = Task {
            await inputs.join(Self.session, sessions: sessions) {
                begin.yield()
                for await _ in written { break }
                order.withLock { $0.append("opened") }
            }
        }
        for await _ in begun { break }
        let second = Task {
            let input = await inputs.join(Self.session, sessions: sessions) { order.withLock { $0.append("again") } }
            order.withLock { $0.append("joined") }
            return input
        }
        try await Task.sleep(for: .milliseconds(50))
        write.yield()

        let (opener, joiner) = (await first.value, await second.value)
        #expect(order.value == ["opened", "joined"])
        #expect(opener != nil && opener === joiner)
    }

    // The client exited while the trail wrote the session's open record: the end waits for it, then goes up.
    @Test func anEndDuringTheOpenRecordWaitsForIt() async throws {
        let (inputs, sessions) = (AgentInputs(), sessions)
        let (begun, begin) = AsyncStream<Void>.makeStream()
        let (written, write) = AsyncStream<Void>.makeStream()
        let order = Locked<[String]>([])
        let joining = Task {
            await inputs.join(Self.session, sessions: sessions) {
                begin.yield()
                for await _ in written { break }
                order.withLock { $0.append("opened") }
            }
        }
        for await _ in begun { break }
        let ending = Task {
            let input = await inputs.end(Self.session)
            order.withLock { $0.append("ended") }
            return input
        }
        try await Task.sleep(for: .milliseconds(50))
        write.yield()

        let input = try #require(await joining.value)
        let ended = try #require(await ending.value)
        await ended.ended()

        #expect(order.value == ["opened", "ended"])
        #expect(ended === input)
        #expect(sessions.endedSessions == [.agent(.process(Self.client))])
        #expect(inputs.isEmpty)
    }

    // The client exited before its hello got a caller: the hello gets none, the trail no open record, and nothing is
    // kept for it.
    @Test func anEndBeforeTheHelloLeavesNoCaller() async {
        let inputs = AgentInputs()
        let recorded = Locked(false)
        inputs.helloBegan()

        #expect(await inputs.end(Self.session) == nil)
        #expect(await inputs.join(Self.session, sessions: sessions) { recorded.withLock { $0 = true } } == nil)
        inputs.helloAnswered()

        #expect(!recorded.value)
        #expect(inputs.isEmpty)
        #expect(sessions.endedSessions.isEmpty)
    }

    // A command still running when its client exited sends a key_down after the session's end: it goes up once it
    // replies (ADR-0074 point 3).
    @Test func aLateKeyOfAnEndedSessionGoesUp() async throws {
        let inputs = AgentInputs()
        let orphan = try await connection(of: inputs)
        await inputs.end(Self.session)?.ended()
        #expect(sessions.endedSessions == [.agent(.process(Self.client))])

        orphan.input.began()
        await orphan.input.replied()

        #expect(sessions.endedSessions == [.agent(.process(Self.client)), .agent(.process(Self.client))])
    }
}
