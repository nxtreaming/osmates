import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesGuestAgent

private final class Log<Entry: Sendable>: Sendable {
    private let entries = Mutex<[Entry]>([])

    func append(_ entry: Entry) {
        entries.withLock { $0.append(entry) }
    }

    var all: [Entry] {
        entries.withLock { $0 }
    }
}

private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func package(_ payload: Data) throws -> GuestAgentPackage {
    GuestAgentPackage(
        system: .linux, architecture: "aarch64", version: "0.2.0", agentBuild: try GuestAgentBuild(sha256(payload)),
        payload: payload, payloadSHA256: sha256(payload))
}

@Suite(.timeLimit(.minutes(1))) struct GuestAgentChannelTests {
    // A 0.1.0 agent also names its methods, which the host ignores.
    @Test func helloCarriesTheIdentity() async throws {
        var identity = ScriptedAgent.identity
        identity["failedUpdate"] = ["build": String(repeating: "b", count: 64), "reason": "line one\nline two"]
        let agent = try ScriptedAgent(
            hello: ScriptedAgent.greeting(result: ["version": 2, "identity": identity, "methods": ["update/write"]])
        ) { _, _, _, _ in .hangUp }

        let connection = try await agent.connection()

        let failed = GuestAgentFailedUpdate(
            build: try GuestAgentBuild(String(repeating: "b", count: 64)), reason: "line one line two")
        #expect(
            connection.identity
                == GuestAgentIdentity(
                    version: "0.2.0", build: try GuestAgentBuild(String(repeating: "3fa2c1d0", count: 8)),
                    system: .linux, architecture: "aarch64", failedUpdate: failed))
        #expect(connection.identity.description == "0.2.0 (3fa2c1d0)")
        #expect(connection.agent != nil)
        #expect(connection.updater.isConnected)
    }

    // A reply to a request given up on still says the agent answers (ADR-0071).
    @Test func stampsALateReplyAsHeard() async throws {
        let answer = DispatchSemaphore(value: 0)
        let agent = try ScriptedAgent { id, _, _, _ in
            .held(ScriptedAgent.result(id, ["kind": "file", "size": 1]), until: answer)
        }
        let clock = ManualClock()
        let client = try await agent.connect(replyTimeout: .milliseconds(100), clock: clock)
        let greeted = try #require(client.lastHeard)

        let sent = SuspendingClock.now
        let status = Task { try await client.status(ofFile: "/x") }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(100))
        await #expect(throws: ServiceError.self) { try await status.value }
        #expect(client.lastHeard == greeted)
        answer.signal()
        try await eventually { client.lastHeard != greeted }

        let heard = try #require(client.lastHeard)
        #expect(heard > sent)
        #expect(client.isConnected)
    }

    // An older build's `versions` beside the identity is ignored.
    @Test func anAgentOfAnotherProtocolConnectsForUpdatesOnly() async throws {
        let writes = Log<Int>()
        let agent = try ScriptedAgent(
            hello: ScriptedAgent.greeting(
                error: -32002, message: "protocol version 2 is not supported",
                details: ["versions": [1], "identity": ScriptedAgent.identity])
        ) { id, method, params, _ in
            if method == "update/write", let offset = params["offset"] as? Int {
                writes.append(offset)
            }
            return .send([ScriptedAgent.result(id, [String: Any]())])
        }

        let connection = try await agent.connection()
        try await connection.updater.send(try package(Data("agent".utf8)))

        #expect(connection.agent == nil)
        #expect(connection.identity.build.short == "3fa2c1d0")
        #expect(writes.all == [0])
    }

    @Test(arguments: [false, true])
    func aHelloWithoutAnIdentityClosesTheConnection(servesVersion: Bool) async throws {
        let agent = try ScriptedAgent(
            hello: servesVersion
                ? ScriptedAgent.greeting(
                    result: ["version": 2, "agent": "0.2.0", "os": "linux", "methods": ["guest/info"]])
                : ScriptedAgent.greeting(
                    error: -32002, message: "protocol version 2 is not supported", details: ["versions": [1]])
        ) { _, _, _, _ in .hangUp }

        await #expect {
            try await agent.connection()
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
    }

    @Test(arguments: ["a build that is not one", "a long version", "an unknown system", "a long reason"])
    func malformedIdentityClosesTheConnection(_ fault: String) async throws {
        var identity = ScriptedAgent.identity
        switch fault {
        case "a build that is not one": identity["build"] = "../" + String(repeating: "a", count: 61)
        case "a long version": identity["version"] = String(repeating: "1", count: 10_000)
        case "an unknown system": identity["os"] = "plan9"
        default:
            identity["failedUpdate"] = [
                "build": String(repeating: "b", count: 64), "reason": String(repeating: "x", count: 10_000),
            ]
        }
        let agent = try ScriptedAgent(hello: ScriptedAgent.greeting(result: ["version": 2, "identity": identity])) {
            _, _, _, _ in .hangUp
        }

        await #expect {
            try await agent.connection()
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
    }

    @Test func updateSendsChunksOneAtATimeThenApply() async throws {
        let payload = Data((0..<1_200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let requests = Log<String>()
        let received = Log<Data>()
        let agent = try ScriptedAgent { id, method, params, data in
            switch method {
            case "update/write":
                requests.append("write \(params["offset"] as? Int ?? -1)")
                received.append(data)
            default:
                requests.append(
                    "apply \(params["size"] as? Int ?? -1) \(params["sha256"] as? String ?? "") "
                        + "\(params["build"] as? String ?? "")")
            }
            return .send([ScriptedAgent.result(id, [String: Any]())])
        }
        let connection = try await agent.connection()
        let package = try package(payload)

        try await connection.updater.send(package)
        try await connection.updater.apply(package)

        #expect(
            requests.all == [
                "write 0", "write 524288", "write 1048576",
                "apply 1200000 \(sha256(payload)) \(package.agentBuild.hex)",
            ])
        #expect(received.all.reduce(Data(), +) == payload)
    }

    // The next chunk goes only once the agent has taken the one before; the agent reads in order, so a request after
    // the failed send comes after any chunk the send wrote.
    @Test func waitsForEachChunk() async throws {
        let writes = Log<Int>()
        let agent = try ScriptedAgent { id, method, params, _ in
            guard method == "update/write" else { return .send([ScriptedAgent.result(id, [String: Any]())]) }
            writes.append(params["offset"] as? Int ?? -1)
            return .silence
        }
        let clock = ManualClock()
        let connection = try await agent.connection(replyTimeout: .milliseconds(200), clock: clock)

        let sending = Task { try await connection.updater.send(try package(Data(count: 600_000))) }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(200))
        await #expect(throws: ServiceError.self) { try await sending.value }
        try await #require(connection.agent).releaseProcess("00000000000000aa")
        #expect(writes.all == [0])
    }

    @Test func anUpdateTheAgentRefusesFailsWithItsReason() async throws {
        let agent = try ScriptedAgent { id, method, _, _ in
            method == "update/apply"
                ? .send([ScriptedAgent.error(id, code: -32602, message: "the update's SHA-256 is 00")])
                : .send([ScriptedAgent.result(id, [String: Any]())])
        }
        let connection = try await agent.connection()
        let package = try package(Data("agent".utf8))
        try await connection.updater.send(package)

        await #expect(throws: ServiceError.guestRequestFailed("the update's SHA-256 is 00")) {
            try await connection.updater.apply(package)
        }
    }

    @Test func anUpdateAnotherConnectionOwnsIsBusy() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.error(id, code: -32003, message: "another connection is writing an update")])
        }
        let connection = try await agent.connection()

        await #expect(throws: ServiceError.guestAgentBusy("another connection is writing an update")) {
            try await connection.updater.send(try package(Data("agent".utf8)))
        }
        #expect(connection.updater.isConnected)
    }

    // The messages of osmates-agent/tests/fixtures/bootstrap.json stay as they are from the first release on; the
    // agent's own tests read the same file (ADR-0040).
    @Test func keepsTheBootstrap() async throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bootstrap = try JSONDecoder().decode(
            Bootstrap.self,
            from: Data(contentsOf: repository.appending(path: "osmates-agent/tests/fixtures/bootstrap.json")))
        #expect(bootstrap.channels.vsockPort == GuestAgentChannel.port)
        #expect(bootstrap.channels.setUpPort == GuestAgentChannel.setUpPort)
        for frame in bootstrap.conversations.flatMap(\.frames) {
            let header = GuestAgentChannel.frame(GuestAgentChannel.Message(json: frame.jsonData, data: frame.bytes))
                .prefix(8)
            #expect(header.map { String(format: "%02x", $0) }.joined() == frame.header)
        }
        let identity = GuestAgentIdentity(
            version: bootstrap.identity.version, build: try GuestAgentBuild(bootstrap.identity.build),
            system: .linux, architecture: bootstrap.identity.arch,
            failedUpdate: GuestAgentFailedUpdate(
                build: try GuestAgentBuild(bootstrap.failureRecord.build), reason: bootstrap.failureRecord.reason))
        let payload = Data("agent".utf8)
        let package = GuestAgentPackage(
            system: .linux, architecture: "aarch64", version: "0.2.0",
            agentBuild: try GuestAgentBuild(bootstrap.failureRecord.build), payload: payload,
            payloadSHA256: sha256(payload))

        for conversation in bootstrap.conversations where conversation.agentOnly != true {
            let mismatches = Log<String>()
            let host = try Self.play(conversation.frames, noting: mismatches)

            let connection = try await GuestAgentClient.connect(over: host)
            try await connection.updater.send(package)
            try await connection.updater.apply(package)

            #expect(connection.identity == identity, "\(conversation.name)")
            #expect((connection.agent != nil) == !conversation.frames[1].json.contains("\"error\""))
            #expect(mismatches.all.isEmpty, "\(conversation.name)")
        }
    }

    // The guest's end: takes each request the host should send and compares it with the fixture's, and answers with
    // the fixture's bytes.
    private static func play(_ frames: [Bootstrap.Frame], noting mismatches: Log<String>) throws -> FileHandle {
        var descriptors: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        let guest = descriptors[1]
        Thread {
            defer { close(guest) }
            for frame in frames {
                guard frame.from == "host" else {
                    let message = GuestAgentChannel.Message(json: frame.jsonData, data: frame.bytes)
                    ScriptedAgent.write(GuestAgentChannel.frame(message), to: guest)
                    continue
                }
                guard let message = ScriptedAgent.readMessage(from: guest) else {
                    return mismatches.append("the host sent no \(frame.json)")
                }
                if !sameRequest(message.json, frame.jsonData) || message.data != frame.bytes {
                    mismatches.append("\(String(decoding: message.json, as: UTF8.self)) is not \(frame.json)")
                }
            }
        }.start()
        return FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
    }

    // hello's version is the host's own, which is not part of the bootstrap.
    private static func sameRequest(_ sent: Data, _ expected: Data) -> Bool {
        guard var sent = try? JSONSerialization.jsonObject(with: sent) as? [String: Any],
            var expected = try? JSONSerialization.jsonObject(with: expected) as? [String: Any]
        else { return false }
        if expected["method"] as? String == "hello" {
            guard (sent["params"] as? [String: Any])?["version"] is Int,
                (expected["params"] as? [String: Any])?["version"] is Int
            else { return false }
            sent["params"] = ["version": 0]
            expected["params"] = ["version": 0]
        }
        return NSDictionary(dictionary: sent).isEqual(to: expected)
    }
}

private struct Bootstrap: Decodable {
    // The serial port's product string is the engine's, which DeviceIdentifiersTests compares (ADR-0057).
    struct Channels: Decodable {
        let vsockPort: UInt32
        let setUpPort: UInt32
    }

    struct Identity: Decodable {
        let version: String
        let build: String
        let arch: String
    }

    struct Failure: Decodable {
        let build: String
        let reason: String
    }

    struct Conversation: Decodable {
        let name: String
        let agentOnly: Bool?
        let frames: [Frame]
    }

    struct Frame: Decodable, Sendable {
        let from: String
        let header: String
        let json: String
        let data: String

        var jsonData: Data { Data(json.utf8) }

        var bytes: Data {
            Data(
                stride(from: 0, to: data.count, by: 2).compactMap { offset in
                    let start = data.index(data.startIndex, offsetBy: offset)
                    return UInt8(data[start..<data.index(start, offsetBy: 2)], radix: 16)
                })
        }
    }

    let channels: Channels
    let identity: Identity
    let failureRecord: Failure
    let conversations: [Conversation]
}
