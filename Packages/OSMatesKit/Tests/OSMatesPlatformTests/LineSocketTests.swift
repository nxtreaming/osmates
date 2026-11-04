import Darwin
import Foundation
import Testing

@testable import OSMatesPlatform

@Suite(.timeLimit(.minutes(1))) struct LineSocketTests {
    static func pair() throws -> (FileHandle, Int32) {
        var descriptors: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        _ = fcntl(descriptors[1], F_SETFL, fcntl(descriptors[1], F_GETFL) | O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(descriptors[1], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return (FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true), descriptors[1])
    }

    // What the other end could write within `limit`, without blocking.
    static func write(_ descriptor: Int32, lines: Int, of size: Int, for limit: Duration) async throws -> Int {
        let line = [UInt8](repeating: UInt8(ascii: "a"), count: size - 1) + [UInt8(ascii: "\n")]
        var written = 0
        let deadline = ContinuousClock.now + limit
        while written < lines * size, ContinuousClock.now < deadline {
            let offset = written % size
            let count = line[offset...].withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                written += count
            } else {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        return written
    }

    @Test func aReaderThatDoesNotTakeLinesStopsTheReading() async throws {
        let (handle, other) = try Self.pair()
        defer { close(other) }
        let socket = LineSocket(handle, limit: 64 << 10)
        let size = 1 << 10
        let first = try await Self.write(other, lines: 4096, of: size, for: .milliseconds(500))
        #expect(first < 1 << 20, "\(first) bytes went in while nothing was read")

        var iterator = socket.lines.makeAsyncIterator()
        var taken = 0
        while taken < first / size / 2, let line = await iterator.next() {
            #expect(line.count == size - 1)
            taken += 1
        }
        let more = try await Self.write(other, lines: 64, of: size, for: .milliseconds(500))
        #expect(more > 0, "taking lines lets the reading go on")
        socket.close()
    }
}
