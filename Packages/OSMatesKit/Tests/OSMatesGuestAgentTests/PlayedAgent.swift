import Darwin
import Foundation
import Testing

@testable import OSMatesGuestAgent

// The agent's end of a socket pair, played by a test: it reads the worker's frames and writes what the test gives it.
final class PlayedAgent: Sendable {
    // A frame the worker never sends fails its test after this long, instead of holding the agent's side.
    static let readTimeout = 10

    let socket: Int32

    init(_ socket: Int32) {
        self.socket = socket
    }

    // The worker's end and the agent's.
    static func pair() -> (FileHandle, PlayedAgent) {
        var sockets: [Int32] = [0, 0]
        _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets)
        // The agent's writes after the worker closed fail rather than end the test process.
        var on: Int32 = 1
        setsockopt(sockets[1], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: readTimeout, tv_usec: 0)
        setsockopt(sockets[1], SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        return (FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true), PlayedAgent(sockets[1]))
    }

    // The agent's side blocks on its socket, so it runs on a thread of its own, off the pool the connection's own
    // work needs.
    static func play<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            Thread { continuation.resume(returning: body()) }.start()
        }
    }

    func read(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let read = bytes.withUnsafeMutableBytes { buffer in
                guard let base = buffer.baseAddress else { return -1 }
                return Darwin.read(socket, base + got, count - got)
            }
            if read < 0 && errno == EAGAIN {
                Issue.record("the worker sent \(got) of \(count) bytes in \(Self.readTimeout) s")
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
