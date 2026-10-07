import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

private final class ScriptedAgent: Sendable {
    enum Answer: Sendable {
        case send([Data])
        case silence
        case hangUp
    }

    typealias Responder = @Sendable (_ id: Int, _ method: String, _ params: [String: Any]) -> Answer

    let host: FileHandle

    init(version: Int = 1, _ respond: @escaping Responder) throws {
        var descriptors: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        host = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let guest = descriptors[1]
        var on: Int32 = 1
        setsockopt(guest, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        Thread {
            defer { close(guest) }
            while let message = Self.readMessage(from: guest),
                let request = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
                let id = request["id"] as? Int, let method = request["method"] as? String
            {
                let params = request["params"] as? [String: Any] ?? [:]
                let answer =
                    method == "hello" ? .send([Self.result(id, ["version": version])]) : respond(id, method, params)
                switch answer {
                case .send(let messages):
                    for message in messages {
                        Self.write(Self.frame(message), to: guest)
                    }
                case .silence:
                    continue
                case .hangUp:
                    return
                }
            }
        }.start()
    }

    func connect(replyTimeout: Duration = .seconds(5)) async throws -> GuestAgentClient {
        try await GuestAgentClient.connect(over: host, replyTimeout: replyTimeout)
    }

    static func result(_ id: Int, _ result: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
    }

    static func error(_ id: Int, code: Int, message: String) -> Data {
        try! JSONSerialization.data(
            withJSONObject: ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    static func frame(_ message: Data) -> Data {
        var frame = Data()
        withUnsafeBytes(of: UInt32(message.count).bigEndian) { frame.append(contentsOf: $0) }
        return frame + message
    }

    static func write(_ data: Data, to descriptor: Int32) {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                guard count > 0 else { return }
                offset += count
            }
        }
    }

    private static func readMessage(from descriptor: Int32) -> Data? {
        guard let header = read(4, from: descriptor) else { return nil }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        return read(length, from: descriptor)
    }

    private static func read(_ count: Int, from descriptor: Int32) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let received = data.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress! + offset, count - offset)
            }
            guard received > 0 else { return nil }
            offset += received
        }
        return data
    }
}

private func base64(_ text: String) -> String {
    Data(text.utf8).base64EncodedString()
}

@Suite struct GuestAgentClientTests {
    @Test func runsACommandWithItsArguments() async throws {
        let agent = try ScriptedAgent { id, method, params in
            #expect(method == "exec")
            #expect(params["argv"] as? [String] == ["sh", "-c", "echo $X"])
            #expect(params["env"] as? [String: String] == ["X": "1"])
            #expect(params["user"] as? String == "dat")
            #expect(params["cwd"] == nil)
            #expect(params["stdin"] as? String == base64("input"))
            #expect(params["timeoutMs"] as? Int == 1500)
            #expect(params["outputLimit"] as? Int == 100)
            return .send([
                ScriptedAgent.result(
                    id,
                    [
                        "exitCode": 3, "signal": NSNull(), "stdout": base64("out"), "stderr": base64("err"),
                        "stdoutTruncated": true, "stderrTruncated": false, "timedOut": false,
                    ])
            ])
        }
        let client = try await agent.connect()
        let result = try await client.run(
            GuestCommand(
                ["sh", "-c", "echo $X"], environment: ["X": "1"], user: "dat", standardInput: Data("input".utf8),
                timeout: .milliseconds(1500), outputLimit: 100))

        #expect(
            result
                == GuestCommandResult(
                    exitCode: 3, standardOutput: Data("out".utf8), standardError: Data("err".utf8),
                    standardOutputTruncated: true))
        #expect(client.isConnected)
    }

    @Test func movesFilesAndSetsTheClock() async throws {
        let agent = try ScriptedAgent { id, method, params in
            switch method {
            case "file/read":
                #expect(params["path"] as? String == "/etc/hostname")
                #expect(params["offset"] as? Int == 4)
                #expect(params["length"] as? Int == 8)
                return .send([ScriptedAgent.result(id, ["data": base64("name\n"), "eof": true])])
            case "file/write":
                #expect(params["path"] as? String == "/tmp/x")
                #expect(params["data"] as? String == base64("hello"))
                #expect(params["truncate"] as? Bool == true)
                #expect(params["mode"] as? Int == 0o600)
                #expect(params["owner"] as? String == "dat")
                return .send([ScriptedAgent.result(id, [String: Any]())])
            case "clock/set":
                #expect(params["seconds"] as? Int == 1_800_000_000)
                #expect(params["nanoseconds"] as? Int == 250_000_000)
                return .send([ScriptedAgent.result(id, [String: Any]())])
            default:
                Issue.record("Unexpected method \(method)")
                return .hangUp
            }
        }
        let client = try await agent.connect()

        #expect(
            try await client.read("/etc/hostname", offset: 4, length: 8)
                == GuestFileChunk(data: Data("name\n".utf8), isEnd: true))
        try await client.write(
            GuestFileWrite(
                path: "/tmp/x", offset: 0, data: Data("hello".utf8), truncates: true, mode: 0o600, owner: "dat"))
        try await client.setClock(to: Date(timeIntervalSince1970: 1_800_000_000.25))
    }

    @Test func reportsWhatTheAgentRefused() async throws {
        let agent = try ScriptedAgent { id, _, _ in
            .send([ScriptedAgent.error(id, code: -32000, message: "cannot open /missing: No such file or directory")])
        }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.guestRequestFailed("cannot open /missing: No such file or directory")) {
            try await client.read("/missing", offset: 0, length: 1)
        }
        #expect(client.isConnected)
    }

    @Test func refusesAnAgentOfAnotherProtocolVersion() async throws {
        let agent = try ScriptedAgent(version: 2) { _, _, _ in .hangUp }

        await #expect(throws: ServiceError.guestAgentUnavailable("The agent answered with protocol version 2.")) {
            try await agent.connect()
        }
    }

    @Test(arguments: [
        "a reply to no request", "a message too large", "more output than the limit", "a reply without a result",
    ])
    func closesTheConnectionWhenTheGuestBreaksTheProtocol(_ violation: String) async throws {
        let agent = try ScriptedAgent { id, _, _ in
            switch violation {
            case "a reply to no request":
                .send([ScriptedAgent.result(id + 100, [String: Any]())])
            case "a message too large":
                .send([Data(count: GuestAgentClient.maximumMessage + 1)])
            case "more output than the limit":
                .send([
                    ScriptedAgent.result(
                        id,
                        [
                            "exitCode": 0, "stdout": base64("too much"), "stderr": "", "stdoutTruncated": false,
                            "stderrTruncated": false, "timedOut": false,
                        ])
                ])
            default:
                .send([try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id])])
            }
        }
        let client = try await agent.connect()

        await #expect {
            try await client.run(GuestCommand(["true"], outputLimit: 4))
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
        // A closed connection fails at once.
        await #expect(throws: ServiceError.self) { try await client.read("/x", offset: 0, length: 1) }
    }

    @Test func givesUpOnAnAgentThatDoesNotAnswer() async throws {
        let agent = try ScriptedAgent { _, _, _ in .silence }
        let client = try await agent.connect(replyTimeout: .milliseconds(200))

        let started = ContinuousClock.now
        await #expect {
            try await client.read("/x", offset: 0, length: 1)
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func failsWaitingRequestsWhenTheGuestHangsUp() async throws {
        let agent = try ScriptedAgent { _, _, _ in .hangUp }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.guestAgentUnavailable("The guest closed the connection.")) {
            try await client.run(GuestCommand(["true"]))
        }
        #expect(!client.isConnected)
    }

    @Test func splitsTheStreamIntoMessages() throws {
        let first = ScriptedAgent.frame(Data("{\"id\":1}".utf8))
        let second = ScriptedAgent.frame(Data("{\"id\":2}".utf8))
        var buffer = first + second.prefix(3)

        #expect(try GuestAgentClient.takeMessages(from: &buffer) == [Data("{\"id\":1}".utf8)])
        #expect(buffer == second.prefix(3))
        buffer += second.dropFirst(3)
        #expect(try GuestAgentClient.takeMessages(from: &buffer) == [Data("{\"id\":2}".utf8)])
        #expect(buffer.isEmpty)

        var empty = Data([0, 0, 0, 0])
        #expect(throws: GuestAgentProtocolError.self) { try GuestAgentClient.takeMessages(from: &empty) }
    }
}
