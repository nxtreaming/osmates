import CaptureCore
import Darwin
import Foundation

// The capture connection: the worker's messages on standard input, read on a thread of their own, and the capture's
// on standard output, written in order on a queue so the capture's queue never waits on the host.
final class Connection: Sendable {
    private let writes = DispatchQueue(label: "com.osmates.agent.capture.writes")

    init() {
        signal(SIGPIPE, SIG_IGN)
        // A host that takes nothing for 10 seconds ends the capture, as the agent's own sources do.
        var wait = timeval(tv_sec: 10, tv_usec: 0)
        // A pipe in place of the connection takes no timeout; its writes then wait as long as they take.
        _ = setsockopt(STDOUT_FILENO, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
    }

    func write(_ message: Data) {
        writes.async {
            guard Self.writeAll(message) else { exit(CaptureEnd.failed.rawValue) }
        }
    }

    // After what was queued before it.
    func finish(_ end: CaptureEnd) {
        writes.async { exit(end.rawValue) }
    }

    // Each message as it parses; `ended` once with nil at the connection's end, or with why it broke.
    func read(_ received: @escaping @Sendable (WorkerMessage) -> Void, ended: @escaping @Sendable (String?) -> Void) {
        Thread.detachNewThread {
            var reader = WorkerMessageReader()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
                if count == 0 { return ended(nil) }
                if count < 0 {
                    if errno == EINTR { continue }
                    return ended(String(cString: strerror(errno)))
                }
                reader.append(Data(buffer[..<count]))
                do {
                    while let message = try reader.next() {
                        received(message)
                    }
                } catch {
                    return ended(String(describing: error))
                }
            }
        }
    }

    private static func writeAll(_ message: Data) -> Bool {
        message.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(STDOUT_FILENO, base + offset, bytes.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }
}
