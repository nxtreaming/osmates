import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

private final class ScriptedAgent: Sendable {
    typealias Message = GuestAgentClient.Message

    enum Answer: Sendable {
        case send([Message])
        // Answers after the host has stopped waiting.
        case late(Message, after: Duration)
        // Bytes as they are, for what no message is.
        case raw(Data)
        case silence
        case hangUp
    }

    // `data` is the bytes that came with the request.
    typealias Responder = @Sendable (_ id: Int, _ method: String, _ params: [String: Any], _ data: Data) -> Answer

    let host: FileHandle

    init(version: Int = 2, _ respond: @escaping Responder) throws {
        var descriptors: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw POSIXError(.EIO) }
        host = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let guest = descriptors[1]
        var on: Int32 = 1
        setsockopt(guest, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        Thread {
            defer { close(guest) }
            while let message = Self.readMessage(from: guest),
                let request = try? JSONSerialization.jsonObject(with: message.json) as? [String: Any],
                let id = request["id"] as? Int, let method = request["method"] as? String
            {
                let params = request["params"] as? [String: Any] ?? [:]
                let answer =
                    method == "hello"
                    ? .send([Self.result(id, ["version": version])]) : respond(id, method, params, message.data)
                switch answer {
                case .send(let messages):
                    for message in messages {
                        Self.write(Self.frame(message), to: guest)
                    }
                case .late(let message, let delay):
                    Thread.sleep(
                        forTimeInterval: Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18)
                    Self.write(Self.frame(message), to: guest)
                case .raw(let bytes):
                    Self.write(bytes, to: guest)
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

    static func result(_ id: Int, _ result: Any, data: Data = Data()) -> Message {
        Message(
            json: try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result]),
            data: data)
    }

    static func error(_ id: Int, code: Int, message: String, details: [String: Any]? = nil) -> Message {
        var error: [String: Any] = ["code": code, "message": message]
        error["data"] = details
        return Message(json: try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "error": error]))
    }

    static func header(json: Int, data: Int) -> Data {
        var header = Data()
        for length in [json, data] {
            withUnsafeBytes(of: UInt32(length).bigEndian) { header.append(contentsOf: $0) }
        }
        return header
    }

    static func frame(_ message: Message) -> Data {
        header(json: message.json.count, data: message.data.count) + message.json + message.data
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

    private static func readMessage(from descriptor: Int32) -> Message? {
        guard let header = read(8, from: descriptor) else { return nil }
        let json = header.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        let data = header.suffix(4).reduce(0) { $0 << 8 | Int($1) }
        guard let body = read(json + data, from: descriptor) else { return nil }
        return Message(json: Data(body.prefix(json)), data: Data(body.dropFirst(json)))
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

@Suite struct GuestAgentClientTests {
    @Test func drivesAProcessThroughTheAgent() async throws {
        let agent = try ScriptedAgent { id, method, params, data in
            switch method {
            case "process/start":
                #expect(params["argv"] as? [String] == ["sh", "-c", "cat"])
                #expect(params["env"] as? [String: String] == ["X": "1"])
                #expect(params["user"] as? String == "dat")
                #expect(params["stdin"] as? Bool == true)
                #expect(params["timeoutMs"] as? Int == 1500)
                return .send([ScriptedAgent.result(id, ["process": "9f86d081884c7d65"])])
            case "process/input":
                #expect(data == Data("input".utf8))
                #expect(params["close"] as? Bool == true)
                #expect(params["waitMs"] as? Int == 2000)
                return .send([ScriptedAgent.result(id, ["accepted": 3])])
            case "process/output":
                #expect(params["stream"] as? String == "stderr")
                #expect(params["offset"] as? Int == 4)
                #expect(params["max"] as? Int == 100)
                return .send([ScriptedAgent.result(id, ["offset": 4, "end": true], data: Data("err".utf8))])
            case "process/wait":
                return .send([
                    ScriptedAgent.result(id, ["running": false, "exitCode": 3, "signal": NSNull(), "timedOut": false])
                ])
            case "process/signal":
                #expect(params["signal"] as? String == "terminate")
                return .send([ScriptedAgent.result(id, [String: Any]())])
            default:
                #expect(method == "process/release")
                return .send([ScriptedAgent.result(id, [String: Any]())])
            }
        }
        let client = try await agent.connect()

        let process = try await client.startProcess(
            GuestProcessRequest(
                ["sh", "-c", "cat"], environment: ["X": "1"], user: "dat", takesInput: true,
                timeout: .milliseconds(1500)))
        let accepted = try await client.writeInput(
            Data("input".utf8), closing: true, to: process, waiting: .seconds(2))
        let chunk = try await client.readOutput(.standardError, of: process, at: 4, length: 100, waiting: .zero)
        let state = try await client.waitForProcess(process, upTo: .seconds(1))
        try await client.signalProcess(process, with: .terminate)
        try await client.releaseProcess(process)

        #expect(process == "9f86d081884c7d65")
        #expect(accepted == 3)
        #expect(chunk == GuestOutputChunk(data: Data("err".utf8), offset: 4, isEnd: true))
        #expect(state == GuestProcessState(isRunning: false, exitCode: 3))
        #expect(client.isConnected)
    }

    // A command is a process run to its end: its output kept up to the limit, the rest read and dropped.
    @Test func runsACommandToItsEnd() async throws {
        let agent = try ScriptedAgent { id, method, params, data in
            switch method {
            case "process/start":
                .send([ScriptedAgent.result(id, ["process": "00000000000000aa"])])
            case "process/output" where params["stream"] as? String == "stdout":
                (params["offset"] as? Int) == 0
                    ? .send([ScriptedAgent.result(id, ["offset": 0, "end": false], data: Data("hello".utf8))])
                    : .send([ScriptedAgent.result(id, ["offset": 5, "end": true], data: Data(" world".utf8))])
            case "process/output":
                .send([ScriptedAgent.result(id, ["offset": 0, "end": true])])
            case "process/wait":
                .send([ScriptedAgent.result(id, ["running": false, "exitCode": 0, "timedOut": false])])
            default:
                .send([ScriptedAgent.result(id, [String: Any]())])
            }
        }
        let client = try await agent.connect()

        let result = try await client.run(GuestCommand(["echo", "hello world"], outputLimit: 8))

        #expect(
            result
                == GuestCommandResult(
                    exitCode: 0, standardOutput: Data("hello wo".utf8), standardOutputTruncated: true))
    }

    @Test func movesFilesSetsTheClockAndFlushesTheDisks() async throws {
        let agent = try ScriptedAgent { id, method, params, data in
            switch method {
            case "file/read":
                #expect(params["path"] as? String == "/etc/hostname")
                #expect(params["offset"] as? Int == 4)
                #expect(params["length"] as? Int == 8)
                return .send([ScriptedAgent.result(id, ["eof": true], data: Data("name\n".utf8))])
            case "file/write":
                #expect(params["path"] as? String == "/tmp/x")
                #expect(data == Data("hello".utf8))
                #expect(params["truncate"] as? Bool == true)
                #expect(params["mode"] as? Int == 0o600)
                #expect(params["owner"] as? String == "dat")
                return .send([ScriptedAgent.result(id, [String: Any]())])
            case "file/stat":
                return .send([ScriptedAgent.result(id, ["kind": "directory", "size": 64])])
            case "file/digest":
                return .send([ScriptedAgent.result(id, ["size": 5, "sha256": String(repeating: "ab", count: 32)])])
            case "clock/set":
                #expect(params["seconds"] as? Int == 1_800_000_000)
                #expect(params["nanoseconds"] as? Int == 250_000_000)
                return .send([ScriptedAgent.result(id, [String: Any]())])
            case "disk/flush":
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
        #expect(try await client.status(ofFile: "/tmp") == GuestFileStatus(kind: .directory, size: 64))
        #expect(try await client.digest(ofFile: "/tmp/x").size == 5)
        try await client.setClock(to: Date(timeIntervalSince1970: 1_800_000_000.25))
        try await client.flushDisks()
    }

    @Test func readsTheScreensSessionAndSetsTheClipboard() async throws {
        let agent = try ScriptedAgent { id, method, params, data in
            switch method {
            case "session/state":
                .send([
                    ScriptedAgent.result(
                        id,
                        [
                            "graphical": true, "user": "dat", "loginScreen": false, "locked": NSNull(),
                            "dialogs": ["elevation", "something-new"],
                        ])
                ])
            default:
                params["text"] as? String == "ä"
                    ? .send([ScriptedAgent.result(id, [String: Any]())]) : .hangUp
            }
        }
        let client = try await agent.connect()

        #expect(
            try await client.sessionState()
                == GuestSessionState(isGraphical: true, user: "dat", isLocked: nil, dialogs: [.elevation]))
        try await client.setClipboard("ä")
    }

    @Test(arguments: [
        (-32004, ServiceError.noSuchGuestProcess("gone")), (-32006, ServiceError.guestInputClosed),
        (-32007, ServiceError.guestFeatureUnavailable("gone")), (-32000, ServiceError.guestRequestFailed("gone")),
    ])
    func reportsWhatTheAgentRefused(code: Int, error: ServiceError) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in .send([ScriptedAgent.error(id, code: code, message: "gone")]) }
        let client = try await agent.connect()

        await #expect(throws: error) { try await client.releaseProcess("00000000000000aa") }
        #expect(client.isConnected)
    }

    @Test func reportsDiscardedOutputWithWhereItContinues() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.error(id, code: -32005, message: "discarded", details: ["available": 4096])])
        }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.guestOutputDiscarded(available: 4096)) {
            try await client.readOutput(.standardOutput, of: "00000000000000aa", at: 0, length: 1, waiting: .zero)
        }
    }

    @Test func refusesAnAgentOfAnotherProtocolVersion() async throws {
        let agent = try ScriptedAgent(version: 1) { _, _, _, _ in .hangUp }

        await #expect(throws: ServiceError.guestAgentUnavailable("The agent answered with protocol version 1.")) {
            try await agent.connect()
        }
    }

    @Test(arguments: [
        "a reply to no request", "a message too large", "more output than asked for", "a reply without a result",
        "a process id that is not one", "output at another offset", "bytes with an answer that has none",
        "a short chunk that is not the file's end",
    ])
    func closesTheConnectionWhenTheGuestBreaksTheProtocol(_ violation: String) async throws {
        let agent = try ScriptedAgent { id, method, _, _ in
            switch violation {
            case "a reply to no request":
                .send([ScriptedAgent.result(id + 100, [String: Any]())])
            case "a message too large":
                .raw(ScriptedAgent.header(json: 2, data: GuestAgentClient.maximumMessage + 1))
            case "more output than asked for":
                .send([ScriptedAgent.result(id, ["offset": 0, "end": true], data: Data("too much".utf8))])
            case "a process id that is not one":
                .send([ScriptedAgent.result(id, ["process": "../etc"])])
            case "bytes with an answer that has none":
                .send([ScriptedAgent.result(id, ["process": "00000000000000aa"], data: Data([1]))])
            case "output at another offset":
                .send([ScriptedAgent.result(id, ["offset": 9, "end": true])])
            case "a short chunk that is not the file's end":
                .send([ScriptedAgent.result(id, ["eof": false], data: Data([1, 2]))])
            default:
                .send([
                    ScriptedAgent.Message(
                        json: try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id]))
                ])
            }
        }
        let client = try await agent.connect()

        await #expect {
            if violation == "a process id that is not one" || violation == "bytes with an answer that has none" {
                _ = try await client.startProcess(GuestProcessRequest(["true"]))
            } else if violation == "a short chunk that is not the file's end" {
                _ = try await client.read("/etc/hostname", offset: 0, length: 8)
            } else {
                _ = try await client.readOutput(
                    .standardOutput, of: "00000000000000aa", at: 0, length: 4, waiting: .zero)
            }
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
        // A closed connection fails at once.
        await #expect(throws: ServiceError.self) { try await client.read("/x", offset: 0, length: 1) }
    }

    @Test func givesUpOnAnAgentThatDoesNotAnswer() async throws {
        let agent = try ScriptedAgent { _, _, _, _ in .silence }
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
        let agent = try ScriptedAgent { _, _, _, _ in .hangUp }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.guestAgentUnavailable("The guest closed the connection.")) {
            try await client.waitForProcess("00000000000000aa", upTo: .seconds(1))
        }
        #expect(!client.isConnected)
    }

    // A reply that comes after its request's deadline, or to a cancelled request, is not a protocol violation.
    @Test func dropsALateReplyAndGoesOn() async throws {
        let agent = try ScriptedAgent { id, method, _, _ in
            method == "file/stat"
                ? .late(ScriptedAgent.result(id, ["kind": "file", "size": 1]), after: .milliseconds(300))
                : .send([ScriptedAgent.result(id, [String: Any]())])
        }
        let client = try await agent.connect(replyTimeout: .milliseconds(100))

        await #expect(throws: ServiceError.self) { try await client.status(ofFile: "/x") }
        try await Task.sleep(for: .milliseconds(400))
        try await client.releaseProcess("00000000000000aa")

        #expect(client.isConnected)
    }

    @Test func aRequestOfACancelledTaskIsNotSent() async throws {
        let agent = try ScriptedAgent { _, _, _, _ in
            Issue.record("the request reached the agent")
            return .silence
        }
        let client = try await agent.connect()
        let request = Task {
            // Cancelled before it asks.
            try? await Task.sleep(for: .seconds(60))
            return try await client.status(ofFile: "/x")
        }
        request.cancel()

        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(client.isConnected)
    }

    @Test func splitsTheStreamIntoMessages() throws {
        let one = ScriptedAgent.Message(json: Data("{\"id\":1}".utf8))
        let two = ScriptedAgent.Message(json: Data("{\"id\":2}".utf8), data: Data([0, 255, 7]))
        let second = ScriptedAgent.frame(two)
        var buffer = ScriptedAgent.frame(one) + second.prefix(11)

        #expect(try GuestAgentClient.takeMessages(from: &buffer) == [one])
        #expect(buffer == second.prefix(11))
        buffer += second.dropFirst(11)
        #expect(try GuestAgentClient.takeMessages(from: &buffer) == [two])
        #expect(buffer.isEmpty)

        var empty = ScriptedAgent.header(json: 0, data: 0)
        #expect(throws: GuestAgentProtocolError.self) { try GuestAgentClient.takeMessages(from: &empty) }
    }
}
