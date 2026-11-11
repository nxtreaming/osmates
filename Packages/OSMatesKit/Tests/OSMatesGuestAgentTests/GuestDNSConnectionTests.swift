import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// The worker's end of a DNS connection against an agent played on a socket pair (ADR-0015, amended).
@Suite(.timeLimit(.minutes(1))) struct GuestDNSConnectionTests {
    typealias Agent = GuestScreenCaptureTests.Agent

    func pair() -> (FileHandle, Agent) {
        var sockets: [Int32] = [0, 0]
        _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets)
        var on: Int32 = 1
        setsockopt(sockets[1], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return (FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true), Agent(sockets[1]))
    }

    // The agent's side blocks on its socket, so it runs on a thread of its own, off the pool the connection's own
    // work needs.
    static func agentSide<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            Thread { continuation.resume(returning: body()) }.start()
        }
    }

    // The methods and params the worker sent before the switch.
    static func opened(_ agent: Agent, framesAfterTheAnswer: [UInt8] = []) -> [String] {
        let hello = agent.request()
        agent.answer(#"{"jsonrpc":"2.0","id":1,"result":{"version":2}}"#)
        let open = agent.request()
        // The answer and the first query in one write, as the agent may send them.
        agent.write(
            GuestAgentChannel.frame(
                GuestAgentChannel.Message(json: Data(#"{"jsonrpc":"2.0","id":2,"result":{}}"#.utf8)))
                + Data(framesAfterTheAnswer))
        return [
            "\(hello["method"] ?? "-") \((hello["params"] as? [String: Any])?["version"] ?? "-")",
            "\(open["method"] ?? "-") \((open["params"] as? [String: Any])?.count ?? -1)",
        ]
    }

    static func refused(_ agent: Agent, with error: String) {
        _ = agent.request()
        agent.answer(#"{"jsonrpc":"2.0","id":1,"result":{"version":2}}"#)
        _ = agent.request()
        agent.answer(#"{"jsonrpc":"2.0","id":2,"error":\#(error)}"#)
    }

    @Test func helloThenOpenThenQueriesInAndAnswersOut() async throws {
        let (connection, agent) = pair()
        let query = DNSQueriesFuzz.query(7, "intranet.corp.example")
        async let side = Self.agentSide {
            let asked = Self.opened(agent, framesAfterTheAnswer: DNSQueriesFuzz.frame(1, tag: 1, query))
            return (asked, agent.read(7 + 28), agent.read(7 + query.count))
        }
        let dns = try await GuestDNSConnection.open(over: connection)
        var asked: [GuestDNSQuery] = []
        for try await arrived in dns.queries {
            asked.append(arrived)
            break
        }
        #expect(asked == [GuestDNSQuery(tag: 1, overTCP: false, message: query)])
        try dns.setSearchDomains(["corp.example", "not a name", "lab.internal."])
        try dns.answer(asked[0], with: query)
        let (requests, domains, answer) = await side
        #expect(requests == ["hello 2", "dns/open 0"])
        #expect(
            domains
                == Data(
                    [4, 0, 0, 0, 0, 0, 28] + [4] + Array("corp".utf8) + [7] + Array("example".utf8) + [0] + [3]
                        + Array("lab".utf8) + [8] + Array("internal".utf8) + [0]))
        #expect(answer == Data([3, 0, 0, 0, 1, 0, UInt8(query.count)] + query))
        #expect(throws: GuestDNSFrames.Violation.self) { try dns.answer(asked[0], with: query) }
        dns.close()
        agent.close()
    }

    @Test func anAgentWithoutTheMethodIsTooOld() async {
        let (connection, agent) = pair()
        async let side: Void = Self.agentSide {
            Self.refused(agent, with: #"{"code":-32601,"message":"no such method"}"#)
        }
        await #expect(throws: GuestDNSOpenFailure.agentTooOld) {
            _ = try await GuestDNSConnection.open(over: connection)
        }
        await side
        agent.close()
    }

    @Test func aGuestWithoutResolvedSaysWhy() async {
        let (connection, agent) = pair()
        let reason = "the guest does not resolve names through systemd-resolved"
        async let side: Void = Self.agentSide {
            Self.refused(agent, with: #"{"code":-32007,"message":"\#(reason)"}"#)
        }
        await #expect(throws: GuestDNSOpenFailure.refused(reason)) {
            _ = try await GuestDNSConnection.open(over: connection)
        }
        await side
        agent.close()
    }

    // A frame the agent may not send closes the connection, and the queries end with why.
    @Test func whatIsNotAQueryClosesTheConnection() async throws {
        let (connection, agent) = pair()
        async let side = Self.agentSide {
            Self.opened(
                agent, framesAfterTheAnswer: DNSQueriesFuzz.frame(3, tag: 1, DNSQueriesFuzz.query(1, "example.com")))
        }
        let dns = try await GuestDNSConnection.open(over: connection)
        _ = await side
        await #expect(throws: GuestDNSConnection.Failure.self) {
            for try await _ in dns.queries {}
        }
        #expect(throws: GuestDNSConnection.Failure.closed) { try dns.setSearchDomains([]) }
        agent.close()
    }

    @Test func theAgentsCloseEndsTheQueries() async throws {
        let (connection, agent) = pair()
        async let side = Self.agentSide { Self.opened(agent) }
        let dns = try await GuestDNSConnection.open(over: connection)
        _ = await side
        agent.close()
        for try await _ in dns.queries {}
        #expect(throws: GuestDNSConnection.Failure.closed) { try dns.setSearchDomains(["corp.example"]) }
    }
}

// The agent's frames as the worker reads them, and what it sends back.
@Suite struct GuestDNSFramesTests {
    @Test func queriesInPartsWaitForTheirRest() throws {
        var frames = GuestDNSFrames()
        let udp = DNSQueriesFuzz.query(1, "a.example")
        let tcp = DNSQueriesFuzz.query(2, "b.example")
        let bytes = DNSQueriesFuzz.frame(1, tag: 5, udp) + DNSQueriesFuzz.frame(2, tag: 6, tcp)
        #expect(try frames.read(bytes.prefix(10)).isEmpty)
        let read = try frames.read(bytes.dropFirst(10))
        #expect(
            read == [
                GuestDNSQuery(tag: 5, overTCP: false, message: udp), GuestDNSQuery(tag: 6, overTCP: true, message: tcp),
            ])
        #expect(frames.waiting == [5, 6])
        _ = try frames.answer(read[0], with: udp)
        #expect(frames.waiting == [6])
    }

    @Test(arguments: [
        DNSQueriesFuzz.frame(3, tag: 1, DNSQueriesFuzz.query(1, "example.com")),
        DNSQueriesFuzz.frame(4, tag: 0, []),
        DNSQueriesFuzz.frame(1, tag: 1, [UInt8](repeating: 0, count: 11)),
        [1, 0, 0, 0, 1, 0x10, 0x01],
    ])
    func refusesWhatIsNotAQuery(_ bytes: [UInt8]) {
        var frames = GuestDNSFrames()
        #expect(throws: GuestDNSFrames.Violation.self) { try frames.read(bytes) }
    }

    @Test func aTagWaitsForItsAnswerBeforeItComesAgain() throws {
        var frames = GuestDNSFrames()
        let query = DNSQueriesFuzz.frame(1, tag: 9, DNSQueriesFuzz.query(1, "example.com"))
        let read = try frames.read(query)
        #expect(throws: GuestDNSFrames.Violation.self) { try frames.read(query) }
        var again = GuestDNSFrames()
        _ = try again.read(query)
        _ = try again.answer(read[0], with: read[0].message)
        #expect(try again.read(query).count == 1)
    }

    @Test func atMost128QueriesWait() throws {
        var frames = GuestDNSFrames()
        let message = DNSQueriesFuzz.query(1, "example.com")
        for tag in 1...UInt32(GuestDNSFrames.inFlightLimit) {
            _ = try frames.read(DNSQueriesFuzz.frame(1, tag: tag, message))
        }
        #expect(throws: GuestDNSFrames.Violation.self) {
            try frames.read(DNSQueriesFuzz.frame(1, tag: 1000, message))
        }
    }

    @Test func anAnswerFitsAMessage() throws {
        var frames = GuestDNSFrames()
        let query = try frames.read(DNSQueriesFuzz.frame(1, tag: 3, DNSQueriesFuzz.query(1, "example.com")))[0]
        #expect(throws: GuestDNSFrames.Violation.self) { try frames.answer(query, with: [0, 1]) }
        #expect(throws: GuestDNSFrames.Violation.self) {
            try frames.answer(GuestDNSQuery(tag: 4, overTCP: false, message: []), with: query.message)
        }
    }

    // Only host names go; the agent writes them into resolved's configuration.
    @Test func searchDomainsAreHostNamesWithinTheirBound() {
        let body = Array(
            GuestDNSFrames.domains(["corp.example.", "a b", "", "x..y", "lab_1.internal", "é.example"]).dropFirst(7))
        #expect(
            body
                == [4] + Array("corp".utf8) + [7] + Array("example".utf8) + [0] + [5] + Array("lab_1".utf8) + [8]
                + Array("internal".utf8) + [0])
        let many = (0..<20).map { "d\($0).example" }
        #expect(Self.names(in: GuestDNSFrames.domains(many)) == Array(many.prefix(GuestDNSFrames.mostDomains)))
        let long = (0..<10).map {
            "\($0)" + String(repeating: "a", count: 60) + "." + String(repeating: "b", count: 60) + ".example"
        }
        let fitting = GuestDNSFrames.domains(long)
        #expect(fitting.count - GuestDNSFrames.header <= GuestDNSFrames.mostDomainBytes)
        #expect(Self.names(in: fitting) == Array(long.prefix(7)))
    }

    static func names(in frame: [UInt8]) -> [String] {
        var names: [String] = []
        var labels: [String] = []
        var rest = frame.dropFirst(GuestDNSFrames.header)
        while let size = rest.popFirst() {
            guard size > 0 else {
                names.append(labels.joined(separator: "."))
                labels = []
                continue
            }
            labels.append(String(decoding: rest.prefix(Int(size)), as: UTF8.self))
            rest = rest.dropFirst(Int(size))
        }
        return names
    }
}
