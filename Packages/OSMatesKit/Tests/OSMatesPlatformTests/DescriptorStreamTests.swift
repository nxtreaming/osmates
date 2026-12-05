import Darwin
import Dispatch
import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesPlatform

// A forward that refuses a connection closes its stream with a reset and drops it at once (ADR-0084).
@Suite(.serialized, .timeLimit(.minutes(1))) struct DescriptorStreamTests {
    static func listening() throws -> (listener: LoopbackPeer, port: UInt16) {
        let held = try HeldPort()
        guard let listener = held.take(.ipv4, SOCK_STREAM) else { throw POSIXError(.EADDRINUSE) }
        try listener.listen()
        return (listener, held.port)
    }

    // The accepted end is set up as LoopbackListeners sets up what it accepts.
    static func connect(to listener: LoopbackPeer, port: UInt16) async throws -> (client: LoopbackPeer, accepted: Int32)
    {
        let client = try LoopbackPeer(.ipv4, SOCK_STREAM)
        try await client.connect(port)
        let accepted = try await listener.accept().detach()
        Sockets.configure(accepted)
        Sockets.setNonBlocking(accepted)
        return (client, accepted)
    }

    @Test func aResetSurvivesAReleaseBeforeTheQueueRuns() async throws {
        let (listener, port) = try Self.listening()
        let (client, accepted) = try await Self.connect(to: listener, port: port)
        let queue = DispatchQueue(label: "com.osmates.OSMates.test.stream")
        weak var released: DescriptorStream?
        do {
            let stream = DescriptorStream(descriptor: accepted, peer: .local, queue: queue)
            released = stream
            queue.suspend()
            stream.close(reset: true)
        }
        #expect(released == nil)
        queue.resume()
        #expect(await client.readError() == ECONNRESET)
    }

    @Test func aResetSurvivesAnImmediateRelease() async throws {
        let (listener, port) = try Self.listening()
        var endings: [Int32] = []
        for _ in 0..<200 {
            let (client, accepted) = try await Self.connect(to: listener, port: port)
            DescriptorStream(descriptor: accepted, peer: .local).close(reset: true)
            endings.append(await client.readError())
        }
        let counts = Dictionary(endings.map { ($0, 1) }, uniquingKeysWith: +)
        #expect(endings.allSatisfy { $0 == ECONNRESET }, "reads that ended with each error, 0 the end: \(counts)")
    }

    // A stopped or removed forward closes with a reset, then its cancelled pump closes again without one.
    @Test(arguments: [true, false]) func theFirstCloseDecides(reset: Bool) async throws {
        let (listener, port) = try Self.listening()
        let (client, accepted) = try await Self.connect(to: listener, port: port)
        do {
            let stream = DescriptorStream(descriptor: accepted, peer: .local)
            stream.close(reset: reset)
            stream.close(reset: !reset)
        }
        #expect(await client.readError() == (reset ? ECONNRESET : 0))
    }

    @Test func aPlainCloseEndsAfterTheRelease() async throws {
        let (listener, port) = try Self.listening()
        var endings: [Int32] = []
        for _ in 0..<20 {
            let (client, accepted) = try await Self.connect(to: listener, port: port)
            DescriptorStream(descriptor: accepted, peer: .local).close(reset: false)
            endings.append(await client.readError())
        }
        #expect(endings.allSatisfy { $0 == 0 }, "\(endings)")
    }
}
