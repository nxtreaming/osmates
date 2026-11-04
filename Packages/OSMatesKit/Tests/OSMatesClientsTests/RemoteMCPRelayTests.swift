import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// ADR-0151 point 6.
@Suite(.timeLimit(.minutes(1))) struct RemoteMCPRelayTests {
    final class Host: Sendable {
        let channels = Mutex<[FakeLineChannel]>([])
        let asked = Mutex<[RemoteSessionID?]>([])
        let refusing = Mutex<ServiceError?>(nil)
        let session = RemoteSessionID()

        func connect(_ resuming: RemoteSessionID?) async throws -> (RemoteSessionID?, any LineChannel) {
            asked.withLock { $0.append(resuming) }
            if let refusal = refusing.withLock({ $0 }) { throw refusal }
            let channel = FakeLineChannel()
            channels.withLock { $0.append(channel) }
            return (session, channel)
        }

        var last: FakeLineChannel? { channels.withLock { $0.last } }
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    @Test func linesGoBothWaysAndTheInputsEndEndsTheSession() async throws {
        let host = Host()
        let relay = RemoteMCPRelay(connect: host.connect)
        let (input, typing) = AsyncStream.makeStream(of: Data.self)
        let output = Mutex<[Data]>([])
        let running = Task { try await relay.run(input: input) { line in output.withLock { $0.append(line) } } }
        typing.yield(Data(#"{"id":1}"#.utf8))
        try await eventually { host.last?.sent == [Data(#"{"id":1}"#.utf8)] }
        host.last?.deliver(Data(#"{"id":1,"result":{}}"#.utf8))
        try await eventually { output.withLock { $0 }.count == 1 }
        typing.finish()
        try await eventually { host.last?.finished == true }
        host.last?.end()
        try await running.value
        #expect(host.asked.withLock { $0 } == [nil])
    }

    @Test func aCutConnectionTakesTheSessionBackAndSendsWhatWaited() async throws {
        let host = Host()
        let relay = RemoteMCPRelay(connect: host.connect, retry: .milliseconds(10))
        let (input, typing) = AsyncStream.makeStream(of: Data.self)
        let running = Task { try await relay.run(input: input) { _ in } }
        try await eventually { host.channels.withLock { $0.count } == 1 }
        let first = try #require(host.last)
        first.refuse()
        first.end()
        typing.yield(Data(#"{"id":2}"#.utf8))
        try await eventually { host.channels.withLock { $0.count } == 2 }
        #expect(host.asked.withLock { $0 } == [nil, host.session])
        try await eventually { host.last?.sent == [Data(#"{"id":2}"#.utf8)] }
        typing.finish()
        try await eventually { host.last?.finished == true }
        host.last?.end()
        try await running.value
    }

    @Test func aMacThatRefusesTheSessionEndsTheCommandWithWhy() async throws {
        let host = Host()
        host.refusing.withLock { $0 = .deviceNotAllowed("this Mac isn't paired with it") }
        let relay = RemoteMCPRelay(connect: host.connect)
        let (input, _) = AsyncStream.makeStream(of: Data.self)
        await #expect(throws: ServiceError.deviceNotAllowed("this Mac isn't paired with it")) {
            try await relay.run(input: input) { _ in }
        }

        // Past a cut, only remoteUnavailable is tried again, and only for 2 minutes.
        let cutting = Host()
        let short = RemoteMCPRelay(connect: cutting.connect, resumeWithin: .milliseconds(80), retry: .milliseconds(20))
        let (more, _) = AsyncStream.makeStream(of: Data.self)
        let running = Task { try await short.run(input: more) { _ in } }
        try await eventually { cutting.channels.withLock { $0.count } == 1 }
        cutting.refusing.withLock { $0 = .remoteUnavailable("the session ended") }
        cutting.last?.end()
        await #expect(throws: ServiceError.remoteUnavailable("the session ended")) { try await running.value }
        #expect(cutting.asked.withLock { $0 }.count >= 2)
    }
}
