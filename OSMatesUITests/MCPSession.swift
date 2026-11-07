import Foundation
import OSMatesDomain
import Synchronization
import XCTest

// An agent's `osmates mcp` process started by the test runner, which the person allowed on one machine first
// (ADR-0077), speaking the legacy protocol over its standard input and output. A reader thread takes the replies by
// their id, with when each arrived, so that calls can run side by side (ADR-0085).
final class MCPSession {
    // A tool's answer and when it arrived.
    struct Reply {
        var result: [String: Any]
        var isError: Bool
        var arrived: Date

        var text: String {
            ((result["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
    }

    // Each reply's line by its id, as the reader thread found it.
    private final class Replies: Sendable {
        let lines = Mutex<[Int: (line: Data, at: Date)]>([:])
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let replies = Replies()
    private var nextID = 1

    // Every scope unless the test leaves some out, as one without `exec_admin` meets a question at its first program
    // run as root (ADR-0111). With `mac`, the session is on that paired Mac, which asks there (ADR-0151).
    init(cli: URL, allowedOn machine: String, scopes: [AgentScope] = AgentScope.allCases, mac: String? = nil) throws {
        try UITestSupport.osmates(
            "agents", "allow", Bundle.main.executablePath ?? CommandLine.arguments[0], "--vm", machine, "--scope",
            scopes.map(\.rawValue).joined(separator: ","), "--for", "24h")
        process.executableURL = cli
        process.arguments = ["mcp"] + (mac.map { ["--mac", $0] } ?? [])
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let reading = output.fileHandleForReading
        let replies = replies
        Thread {
            var buffer = Data()
            while true {
                let chunk = reading.availableData
                guard !chunk.isEmpty else { return }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    guard let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                        let id = reply["id"] as? Int
                    else { continue }
                    let arrived = Date.now
                    replies.lines.withLock { $0[id] = (line, arrived) }
                }
            }
        }.start()
        _ = try wait(
            for: send(
                "initialize",
                ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "uitest"]]))
    }

    @discardableResult
    func call(_ tool: String, _ arguments: [String: Any]) throws -> [String: Any] {
        let reply = try answer(tool, arguments)
        guard !reply.isError else {
            throw UITestSupport.CommandFailure(command: tool, reason: "answered \(reply.result)")
        }
        return reply.result
    }

    // The tool's answer, an error included.
    func answer(_ tool: String, _ arguments: [String: Any]) throws -> Reply {
        try reply(to: start(tool, arguments), of: tool)
    }

    // Sends the call and returns its id at once, for `reply(to:of:)`.
    func start(_ tool: String, _ arguments: [String: Any]) throws -> Int {
        try send("tools/call", ["name": tool, "arguments": arguments])
    }

    func reply(to id: Int, of tool: String) throws -> Reply {
        let (message, arrived) = try wait(for: id)
        guard let result = message["result"] as? [String: Any] else {
            throw UITestSupport.CommandFailure(command: tool, reason: "answered \(message)")
        }
        return Reply(result: result, isError: result["isError"] as? Bool == true, arrived: arrived)
    }

    private func send(_ method: String, _ params: [String: Any]) throws -> Int {
        let id = nextID
        nextID += 1
        let message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))
        return id
    }

    private func wait(for id: Int) throws -> (reply: [String: Any], at: Date) {
        let deadline = Date.now.addingTimeInterval(UITestSupport.commandTimeout)
        while Date.now < deadline {
            if let found = replies.lines.withLock({ $0.removeValue(forKey: id) }),
                let reply = try JSONSerialization.jsonObject(with: found.line) as? [String: Any]
            {
                return (reply, found.at)
            }
            guard process.isRunning else { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        throw UITestSupport.CommandFailure(command: "osmates mcp request \(id)", reason: "did not answer")
    }

    // The process exits, which ends its session.
    func end() {
        try? input.fileHandleForWriting.close()
        process.terminate()
        process.waitUntilExit()
    }
}

extension UITestSupport {
    static func mcpSession(
        on machine: String, scopes: [AgentScope] = AgentScope.allCases, mac: String? = nil
    ) throws -> MCPSession {
        try MCPSession(cli: cli, allowedOn: machine, scopes: scopes, mac: mac)
    }
}
