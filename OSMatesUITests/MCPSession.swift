import Foundation
import OSMatesDomain
import XCTest

// An agent's `osmates mcp` process started by the test runner, which the person allowed on one machine first
// (ADR-0077), speaking the legacy protocol over its standard input and output.
final class MCPSession {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var nextID = 1

    init(cli: URL, allowedOn machine: String) throws {
        try UITestSupport.osmates(
            "agents", "allow", Bundle.main.executablePath ?? CommandLine.arguments[0], "--vm", machine, "--scope",
            AgentScope.allCases.map(\.rawValue).joined(separator: ","), "--for", "24h")
        process.executableURL = cli
        process.arguments = ["mcp"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        _ = try send(
            "initialize", ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "uitest"]])
    }

    @discardableResult
    func call(_ tool: String, _ arguments: [String: Any]) throws -> [String: Any] {
        let reply = try send("tools/call", ["name": tool, "arguments": arguments])
        guard let result = reply["result"] as? [String: Any], result["isError"] as? Bool != true else {
            throw UITestSupport.CommandFailure(command: tool, reason: "answered \(reply)")
        }
        return result
    }

    private func send(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        let id = nextID
        nextID += 1
        let message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: message) + Data("\n".utf8))
        let deadline = Date.now.addingTimeInterval(UITestSupport.commandTimeout)
        while Date.now < deadline {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[..<newline]
                buffer.removeSubrange(...newline)
                if let reply = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                    reply["id"] as? Int == id
                {
                    return reply
                }
                continue
            }
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { break }
            buffer.append(chunk)
        }
        throw UITestSupport.CommandFailure(command: "osmates mcp \(method)", reason: "did not answer")
    }

    // The process exits, which ends its session.
    func end() {
        try? input.fileHandleForWriting.close()
        process.terminate()
        process.waitUntilExit()
    }
}

extension UITestSupport {
    static func mcpSession(on machine: String) throws -> MCPSession {
        try MCPSession(cli: cli, allowedOn: machine)
    }
}
