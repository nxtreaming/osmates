import Darwin
import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// The worker's end of a capture connection against an agent played on a socket pair (ADR-0174).
@Suite(.timeLimit(.minutes(1))) struct GuestScreenCaptureTests {
    // The agent's end: it reads the worker's frames and writes what the test gives it.
    final class Agent: Sendable {
        let socket: Int32

        init(_ socket: Int32) {
            self.socket = socket
        }

        func read(_ count: Int) -> Data {
            var bytes = [UInt8](repeating: 0, count: count)
            var got = 0
            while got < count {
                let read = bytes.withUnsafeMutableBytes { buffer in
                    guard let base = buffer.baseAddress else { return -1 }
                    return Darwin.read(socket, base + got, count - got)
                }
                guard read > 0 else { break }
                got += read
            }
            return Data(bytes.prefix(got))
        }

        // One JSON-RPC frame of the worker's.
        func request() -> [String: Any] {
            let header = [UInt8](read(8))
            let length = header.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            let json = read(length)
            return (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
        }

        func answer(_ json: String) {
            write(GuestAgentChannel.frame(GuestAgentChannel.Message(json: Data(json.utf8))))
        }

        func write(_ data: Data) {
            _ = data.withUnsafeBytes { Darwin.write(socket, $0.baseAddress, data.count) }
        }

        func close() {
            Darwin.close(socket)
        }
    }

    func pair() -> (FileHandle, Agent) {
        var sockets: [Int32] = [0, 0]
        _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets)
        // The agent's writes after the worker closed fail rather than end the test process.
        var on: Int32 = 1
        setsockopt(sockets[1], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return (FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true), Agent(sockets[1]))
    }

    @Test func helloThenOpenThenFramesAgainstCredits() async throws {
        let (connection, agent) = pair()
        let agentSide = Task.detached {
            let hello = agent.request()
            #expect(hello["method"] as? String == "hello")
            agent.answer(#"{"jsonrpc":"2.0","id":1,"result":{"version":2}}"#)
            let open = agent.request()
            #expect(open["method"] as? String == "capture/open")
            let params = open["params"] as? [String: Any]
            #expect(params?["interval_ms"] as? Int == 33 && params?["max_pixels"] as? Int == 5_184_000)
            #expect(params?["formats"] as? [String] == ["420v", "BGRA"])
            agent.answer(#"{"jsonrpc":"2.0","id":2,"result":{}}"#)
            // The worker's credits and full request, then a format and a full frame.
            #expect(agent.read(6) == CaptureMessage.want(credits: 2).encoded)
            #expect(agent.read(13) == CaptureMessage.full(token: 1).encoded)
            agent.write(
                CaptureFramesFuzz.format(64, 64).encoded + CaptureFramesFuzz.rect(0, 0, 64, 64).encoded
                    + CaptureFramesFuzz.end(1, full: true, token: 1).encoded)
        }
        let capture = try await GuestScreenCapture.open(over: connection)
        try capture.give(2)
        #expect(capture.askFull() == 1)
        var events: [CaptureEvent] = []
        for try await event in capture.events {
            events.append(event)
            if case .frame = event { break }
        }
        await agentSide.value
        #expect(events.count == 3)
        #expect(capture.credits == 1)
        #expect(throws: GuestScreenCapture.Failure.self) { try capture.give(2) }
        capture.close()
    }

    @Test func anAgentWithoutTheMethodIsTooOld() async {
        let (connection, agent) = pair()
        let agentSide = Task.detached {
            _ = agent.request()
            agent.answer(#"{"jsonrpc":"2.0","id":1,"result":{"version":2}}"#)
            _ = agent.request()
            agent.answer(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"there is no method"}}"#)
        }
        await #expect(throws: GuestScreenCapture.Failure.agentTooOld) {
            _ = try await GuestScreenCapture.open(over: connection)
        }
        await agentSide.value
    }

    @Test func aFrameWithoutACreditClosesTheConnectionWithWhy() async throws {
        let (connection, agent) = pair()
        let agentSide = Task.detached {
            _ = agent.request()
            agent.answer(#"{"jsonrpc":"2.0","id":1,"result":{"version":2}}"#)
            _ = agent.request()
            agent.answer(#"{"jsonrpc":"2.0","id":2,"result":{}}"#)
            agent.write(CaptureFramesFuzz.format(64, 64).encoded + CaptureFramesFuzz.rect(0, 0, 64, 64).encoded)
        }
        let capture = try await GuestScreenCapture.open(over: connection)
        await agentSide.value
        await #expect(throws: GuestScreenCapture.Failure.violation(CaptureViolation.noCredit.description)) {
            for try await _ in capture.events {}
        }
        agent.close()
    }

    @Test func anAgentThatSaysNothingIsGivenUpOn() async {
        let (connection, agent) = pair()
        await #expect(throws: GuestScreenCapture.Failure.self) {
            _ = try await GuestScreenCapture.open(over: connection, replyTimeout: .milliseconds(200))
        }
        agent.close()
    }
}
