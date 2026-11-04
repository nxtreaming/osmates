import Darwin
import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesPlatform
import OSMatesXPC

// `osmates mcp --mac` (ADR-0151 point 6).
enum RemoteMCP {
    static func run(mac: String, profile: AgentProfile) async throws {
        let service = makeService()
        let relay = RemoteMCPRelay { resuming in
            let (connection, socket) = try await service.connectRemoteMac(
                RemoteMacRequest(mac: mac, route: .mcp(profile: profile, resuming: resuming)))
            return (connection.session, LineSocket(socket, limit: DeviceProtocol.maximumLine + 1))
        }
        try await relay.run(input: StandardInputLines().lines) { line in
            FileHandle.standardOutput.write(line + Data("\n".utf8))
        }
    }
}

// Standard input's lines, read as they come; the agent's process holds the other end.
final class StandardInputLines: Sendable {
    let lines: AsyncStream<Data>

    init() {
        let (lines, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        self.lines = lines
        Thread.detachNewThread {
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 64 << 10)
            while true {
                let count = chunk.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                buffer.append(contentsOf: chunk.prefix(count))
                while let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer = Data(buffer[buffer.index(after: newline)...])
                    if !line.isEmpty {
                        continuation.yield(line)
                    }
                }
            }
            if !buffer.isEmpty {
                continuation.yield(buffer)
            }
            continuation.finish()
        }
    }
}
