import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// tunnel/*, checked as any reply of an untrusted guest is (ADR-0084).
@Suite(.timeLimit(.minutes(1))) struct GuestAgentClientTunnelTests {
    static let id = "0123456789abcdef"

    // One answer for every request, as JSON with its bytes.
    func client(
        result: [String: Any]? = nil, error: (code: Int, message: String, data: [String: Any]?)? = nil,
        data: Data = Data()
    ) async throws -> any GuestAgent {
        let json = try JSONSerialization.data(withJSONObject: result ?? [:])
        let details = try error?.data.map { try JSONSerialization.data(withJSONObject: $0) }
        let failure = error.map { ($0.code, $0.message) }
        let agent = try ScriptedAgent { id, _, _, _ in
            if let (code, message) = failure {
                let data = details.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                return .send([ScriptedAgent.error(id, code: code, message: message, details: data)])
            }
            return .send([ScriptedAgent.result(id, (try? JSONSerialization.jsonObject(with: json)) ?? [:], data: data)])
        }
        return try await agent.connect()
    }

    func request(_ target: ForwardTarget = .localhost, _ transport: ForwardTransport = .tcp) -> GuestTunnelRequest {
        GuestTunnelRequest(id: Self.id, transport: transport, target: target, port: 80)
    }

    @Test func opensATunnelAndNamesWhereItConnected() async throws {
        let client = try await client(result: ["tunnel": Self.id, "address": "::1"])
        #expect(try await client.openTunnel(request()) == .ipv6(.loopback))
    }

    @Test func refusesAnOpenAnswerForAnotherTunnel() async throws {
        let client = try await client(result: ["tunnel": "fedcba9876543210", "address": "127.0.0.1"])
        await #expect(throws: ServiceError.self) { try await client.openTunnel(request()) }
        #expect(!client.isConnected)
    }

    @Test(arguments: ["10.0.0.5", "::1", "not an address"])
    func refusesAnAddressTheRequestDoesNotAllow(_ address: String) async throws {
        // A UDP tunnel to localhost is 127.0.0.1's; one to an address is that address.
        let client = try await client(result: ["tunnel": Self.id, "address": address])
        let target: ForwardTarget = address == "::1" ? .localhost : .address(.ipv4(IPv4Address(0xC0A8_4005)))
        await #expect(throws: ServiceError.self) { try await client.openTunnel(request(target, .udp)) }
        #expect(!client.isConnected)
    }

    @Test(arguments: [["taken": 120, "room": 0], ["taken": 104, "room": (1 << 20) + 1], ["taken": 104]])
    func refusesASendAnswerOutsideTheRequest(_ answer: [String: Int]) async throws {
        let client = try await client(result: answer)
        await #expect(throws: ServiceError.self) {
            _ = try await client.sendTunnel(Data(count: 10), at: 100, closing: false, to: Self.id)
        }
        #expect(!client.isConnected)
    }

    @Test func takesWhatTheAgentTookAndItsRoom() async throws {
        let client = try await client(result: ["taken": 104, "room": 0])
        #expect(
            try await client.sendTunnel(Data(count: 10), at: 100, closing: false, to: Self.id)
                == GuestTunnelTaken(taken: 104, room: 0))
    }

    @Test func readsBytesAndTheEnd() async throws {
        let client = try await client(
            result: [
                "offset": 7, "taken": 3, "room": 1000, "end": "failed",
                "error": "bad\u{1B}[2J" + String(repeating: "x", count: 300),
            ],
            data: Data("abc".utf8))
        let chunk = try await client.readTunnel(Self.id, .tcp, at: 7, length: 10, waiting: .zero, room: false)
        #expect(chunk.data == Data("abc".utf8) && chunk.offset == 7 && chunk.taken == 3 && chunk.room == 1000)
        guard case .failed(let reason) = chunk.end else {
            Issue.record("The tunnel did not fail: \(String(describing: chunk.end))")
            return
        }
        #expect(reason.hasPrefix("bad\\u{1b}[2J") && reason.count <= 200)
    }

    static var readViolations: [String: ([String: Any], Data, ForwardTransport)] {
        [
            "another offset": (["offset": 8, "taken": 0, "room": 0], Data(), .tcp),
            "more bytes than asked": (["offset": 7, "taken": 0, "room": 0], Data(count: 11), .tcp),
            "an unknown end": (["offset": 7, "taken": 0, "room": 0, "end": "gone"], Data(), .tcp),
            "a partial UDP frame": (["offset": 7, "taken": 0, "room": 0], Data([0, 5, 1]), .udp),
            "room above a megabyte": (["offset": 7, "taken": 0, "room": (1 << 20) + 1], Data(), .tcp),
            "datagrams dropped from TCP": (["offset": 7, "taken": 0, "room": 0, "dropped": 1], Data(), .tcp),
            "more drops than a worker counts": (
                ["offset": 7, "taken": 0, "room": 0, "dropped": UInt64.max], Data(), .udp
            ),
        ]
    }

    @Test(arguments: readViolations.keys.sorted())
    func refusesAReadThatDoesNotFit(_ violation: String) async throws {
        let (result, data, transport) = try #require(Self.readViolations[violation])
        let client = try await client(result: result, data: data)
        await #expect(throws: ServiceError.self) {
            _ = try await client.readTunnel(Self.id, transport, at: 7, length: 10, waiting: .zero, room: false)
        }
        #expect(!client.isConnected, "\(violation)")
    }

    @Test(arguments: [
        ("refused", GuestConnectFailure.refused), ("timedOut", .timedOut), ("unreachable", .unreachable),
        ("notThisGuest", .notThisGuest),
    ])
    func mapsConnectFailedToTheReason(_ reason: String, _ failure: GuestConnectFailure) async throws {
        let client = try await client(
            error: (-32012, "nothing listens on localhost:80 in the guest", ["reason": reason]))
        await #expect(throws: ServiceError.guestConnectFailed(failure, "nothing listens on localhost:80 in the guest"))
        {
            try await client.openTunnel(request())
        }
        #expect(client.isConnected)
    }

    @Test func aConnectFailureWithoutItsReasonBreaksTheProtocol() async throws {
        let client = try await client(error: (-32012, "no", nil))
        await #expect(throws: ServiceError.self) { try await client.openTunnel(request()) }
        #expect(!client.isConnected)
    }

    @Test func mapsNoSuchTunnel() async throws {
        let client = try await client(error: (-32013, "there is no tunnel \"0123456789abcdef\"", nil))
        let error = ServiceError.noSuchGuestTunnel("there is no tunnel \"0123456789abcdef\"")
        await #expect(throws: error) {
            _ = try await client.readTunnel(Self.id, .tcp, at: 0, length: 10, waiting: .zero, room: false)
        }
        #expect(
            error.description
                == "The guest agent no longer holds the tunnel and says there is no tunnel \"0123456789abcdef\": it or "
                + "the guest restarted, or its memory was restored.")
    }

    @Test func refusesARequestOutsideTheLimits() async throws {
        let client = try await client(result: [:])
        var bad = request()
        bad.id = "short"
        await #expect(throws: ServiceError.self) { try await client.openTunnel(bad) }
        await #expect(throws: ServiceError.self) {
            _ = try await client.sendTunnel(
                Data(count: GuestTunnelLimits.maximumChunk + 1), at: 0, closing: false, to: Self.id)
        }
        await #expect(throws: ServiceError.self) {
            _ = try await client.readTunnel(Self.id, .tcp, at: 0, length: 1, waiting: .seconds(11), room: false)
        }
        #expect(client.isConnected, "nothing was sent")
    }
}
