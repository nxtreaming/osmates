import Foundation
import Network
import Synchronization

// One side of an exchange: the guest's TLS connection, or the service's.
public protocol ByteChannel: AnyObject, Sendable {
    // Nil once the other end finished; a read waits at most `within`.
    func read(within: Duration) async throws -> [UInt8]?
    func write(_ bytes: [UInt8]) async throws
    // Sends what is queued, then the end of the stream.
    func finish() async
    // Ends both ways at once.
    func cancel()
}

public struct ChannelTimeout: Error, Hashable, Sendable {}

public struct ChannelClosed: Error, Hashable, Sendable {}

// A channel on an NWConnection that is ready.
public final class ConnectionChannel: ByteChannel, @unchecked Sendable {
    public static let readSize = 64 * 1024

    let connection: NWConnection
    private let queue: DispatchQueue

    public init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    public func read(within limit: Duration) async throws -> [UInt8]? {
        let timedOut = Mutex(false)
        let timer = DispatchWorkItem { [connection] in
            timedOut.withLock { $0 = true }
            connection.forceCancel()
        }
        queue.asyncAfter(deadline: .now() + limit.timeInterval, execute: timer)
        defer { timer.cancel() }
        do {
            return try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: Self.readSize) {
                    data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: [UInt8](data))
                    } else if let error {
                        continuation.resume(throwing: error)
                    } else if isComplete {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(returning: [])
                    }
                }
            }
        } catch {
            if timedOut.withLock({ $0 }) { throw ChannelTimeout() }
            throw error
        }
    }

    public func write(_ bytes: [UInt8]) async throws {
        guard !bytes.isEmpty else { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(
                content: Data(bytes),
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                })
        }
    }

    public func finish() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(
                content: nil, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { _ in continuation.resume() })
        }
    }

    public func cancel() {
        connection.cancel()
    }
}

// What a channel brought and the proxy has not taken yet.
final class ChannelReader: @unchecked Sendable {
    let channel: any ByteChannel
    private(set) var buffer: [UInt8] = []
    private(set) var ended = false
    let wait: Duration

    init(_ channel: any ByteChannel, wait: Duration) {
        self.channel = channel
        self.wait = wait
    }

    var isEmpty: Bool { buffer.isEmpty }

    // False once the channel ended.
    @discardableResult
    func fill() async throws -> Bool {
        guard !ended else { return false }
        guard let bytes = try await channel.read(within: wait) else {
            ended = true
            return false
        }
        buffer += bytes
        return true
    }

    func take(_ count: Int) -> [UInt8] {
        let taken = Array(buffer.prefix(count))
        buffer.removeFirst(taken.count)
        return taken
    }

    func takeAll() -> [UInt8] {
        defer { buffer = [] }
        return buffer
    }

    func replace(with rest: ArraySlice<UInt8>) {
        buffer = Array(rest)
    }

    // A head the parser reads whole; nil when the channel ends before a byte of it came.
    func head<Head>(_ parse: (ArraySlice<UInt8>) throws(HTTPRefusal) -> (Head, Int)?) async throws -> Head? {
        while true {
            if !buffer.isEmpty, let (head, consumed) = try parse(buffer[...]) {
                buffer.removeFirst(consumed)
                return head
            }
            guard try await fill() else {
                if buffer.isEmpty { return nil }
                throw HTTPRefusal(.malformed, "The connection ended inside a head.")
            }
        }
    }
}
