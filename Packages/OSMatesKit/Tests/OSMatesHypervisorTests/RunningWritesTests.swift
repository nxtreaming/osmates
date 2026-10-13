import Synchronization
import Testing

@testable import OSMatesHypervisor

@Suite(.timeLimit(.minutes(1))) struct RunningWritesTests {
    // What each parked command was resumed with, by name.
    final class Resumed: Sendable {
        let log = Mutex<[String]>([])

        func resume(_ name: String) -> RunningWrites.Resume {
            { [self] admission in
                let outcome: String
                switch admission {
                case .read: outcome = "go"
                case .write: outcome = "go with a token"
                case .parked: outcome = "parked"
                case .stale: outcome = "stale"
                }
                log.withLock { $0.append("\(name): \(outcome)") }
            }
        }

        var names: [String] { log.withLock { $0 } }
    }

    static let share = 4
    let writes = RunningWrites(share: Self.share)
    let resumed = Resumed()

    func token(_ admission: RunningWrites.Admission) -> RunningWrites.Token? {
        if case .write(let token) = admission { token } else { nil }
    }

    func isParked(_ admission: RunningWrites.Admission) -> Bool {
        if case .parked = admission { true } else { false }
    }

    func write(_ range: Range<UInt64>, generation: Int, _ name: String = "") -> RunningWrites.Admission {
        writes.admit(range, generation: generation, isWrite: true, resume: resumed.resume(name))
    }

    func read(_ range: Range<UInt64>, generation: Int, _ name: String = "") -> RunningWrites.Admission {
        writes.admit(range, generation: generation, isWrite: false, resume: resumed.resume(name))
    }

    func run(_ jobs: [@Sendable () -> Void]) {
        for job in jobs {
            job()
        }
    }

    @Test func letsWritesOfOneGenerationOverlap() {
        #expect(token(write(0..<4096, generation: 0)) != nil)
        #expect(token(write(512..<1024, generation: 0)) != nil)
        guard case .read = read(0..<512, generation: 0) else {
            Issue.record("a read waited for a write of its own generation")
            return
        }
        #expect(writes.leftRunning == 0)
    }

    @Test func parksAnOverlappingCommandOfALaterGeneration() {
        _ = write(0..<4096, generation: 0)
        run(writes.reset(to: 1))
        #expect(isParked(write(1024..<1536, generation: 1, "write")))
        #expect(isParked(read(4095..<4096, generation: 1, "read")))
        #expect(resumed.names.isEmpty)
    }

    @Test func letsADisjointCommandPass() {
        _ = write(0..<4096, generation: 0)
        run(writes.reset(to: 1))
        #expect(token(write(4096..<8192, generation: 1)) != nil)
        guard case .read = read(8192..<8704, generation: 1) else {
            Issue.record("a read of other blocks waited")
            return
        }
    }

    @Test func resumesAParkedCommandWhenTheWriteEnds() throws {
        let abandoned = try #require(token(write(0..<4096, generation: 0)))
        run(writes.reset(to: 1))
        _ = write(0..<512, generation: 1, "first")
        _ = read(512..<1024, generation: 1, "second")
        _ = write(8192..<8704, generation: 1, "past")
        run(writes.end(abandoned))
        #expect(resumed.names == ["first: go with a token", "second: go"], "in the order they came")
        #expect(writes.leftRunning == 0)
    }

    @Test func returnsEveryParkedCommandOnAReset() throws {
        _ = try #require(token(write(0..<4096, generation: 0)))
        run(writes.reset(to: 1))
        _ = write(0..<512, generation: 1, "write")
        _ = read(0..<512, generation: 1, "read")
        run(writes.reset(to: 2))
        #expect(resumed.names == ["write: stale", "read: stale"])
    }

    @Test func dropsAStaleWrite() {
        run(writes.reset(to: 1))
        guard case .stale = write(0..<512, generation: 0) else {
            Issue.record("a write of an earlier generation was admitted")
            return
        }
    }

    @Test func countsWritesLeftRunningByAReset() throws {
        let first = try #require(token(write(0..<512, generation: 0)))
        run(writes.reset(to: 1))
        #expect(writes.leftRunning == 1)
        let second = try #require(token(write(4096..<4608, generation: 1)))
        #expect(writes.leftRunning == 1, "a current write is not left running")
        run(writes.reset(to: 2))
        #expect(writes.leftRunning == 2, "the first write is counted once")
        run(writes.end(first))
        #expect(writes.leftRunning == 1)
        run(writes.end(second))
        #expect(writes.leftRunning == 0)
        guard case .read = read(0..<512, generation: 2) else {
            Issue.record("a read waited once every write had ended")
            return
        }
    }

    @Test func parksAWritePastItsShare() throws {
        let tokens = try (0..<Self.share).map { index in
            try #require(token(write(UInt64(index) * 512..<UInt64(index + 1) * 512, generation: 0)))
        }
        #expect(isParked(write(1 << 20..<(1 << 20) + 512, generation: 0, "past the share")))
        guard case .read = read(2 << 20..<(2 << 20) + 512, generation: 0) else {
            Issue.record("a read waited for the writes' share")
            return
        }
        #expect(resumed.names.isEmpty)
        run(writes.end(tokens[3]))
        #expect(resumed.names == ["past the share: go with a token"])
        #expect(isParked(write(3 << 20..<(3 << 20) + 512, generation: 0)), "the one resumed took the free place")
    }

    @Test func countsAbandonedWritesTowardTheShare() throws {
        let abandoned = try (0..<Self.share).map { index in
            try #require(token(write(UInt64(index) * 512..<UInt64(index + 1) * 512, generation: 0)))
        }
        run(writes.reset(to: 1))
        #expect(isParked(write(1 << 20..<(1 << 20) + 512, generation: 1, "past the share")))
        guard case .read = read(2 << 20..<(2 << 20) + 512, generation: 1) else {
            Issue.record("a read of other blocks waited for the writes' share")
            return
        }
        run(writes.end(abandoned[0]))
        #expect(resumed.names == ["past the share: go with a token"])
    }

    @Test func callsNoJob() throws {
        let abandoned = try #require(token(write(0..<512, generation: 0)))
        run(writes.reset(to: 1))
        _ = write(0..<512, generation: 1, "after the end")
        let ended = writes.end(abandoned)
        #expect(resumed.names.isEmpty && ended.count == 1)
        _ = write(512..<1024, generation: 1)
        run(writes.reset(to: 2))
        _ = write(512..<1024, generation: 2, "after the reset")
        let dropped = writes.reset(to: 3)
        #expect(resumed.names.isEmpty && dropped.count == 1)
        run(ended + dropped)
        #expect(resumed.names == ["after the end: go with a token", "after the reset: stale"])
    }
}
