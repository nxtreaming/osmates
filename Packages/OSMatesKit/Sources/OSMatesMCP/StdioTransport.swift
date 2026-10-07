import Foundation

/// Serves an MCP server on the process's standard input and output, one JSON-RPC message per line (the MCP stdio
/// transport). Logs go to standard error, never standard output.
public enum StdioTransport {
    /// Reads messages until standard input closes, which is how the client ends the session.
    public static func serve(_ makeServer: (@escaping @Sendable (JSONValue) async -> Void) -> MCPServer) async throws {
        let output = Output()
        let server = makeServer { message in await output.write(message) }
        for try await line in FileHandle.standardInput.bytes.lines where !line.isEmpty {
            await server.receive(Data(line.utf8))
        }
        await server.finish()
    }

    /// Writes whole messages, one at a time, so that concurrent responses never interleave.
    private actor Output {
        private let encoder: JSONEncoder = {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            return encoder
        }()

        func write(_ message: JSONValue) {
            guard let data = try? encoder.encode(message) else { return }
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        }
    }
}
