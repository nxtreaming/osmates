import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

// The PL031 keeps what the guest set it to in the machine's `clock`, written at most once an interval and once at the
// stop, and wraps as a 32-bit counter (ADR-0065).
@Suite(.timeLimit(.minutes(1))) final class RealTimeClockTests {
    let folder: URL
    let file: URL
    static let interval = DispatchTimeInterval.milliseconds(50)

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-rtc-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appending(path: "clock")
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    func clock(file: URL? = nil, interval: DispatchTimeInterval = interval) -> PL031 {
        PL031(base: 0, file: file, saveInterval: interval)
    }

    static var now: Int64 { Int64(Date.now.timeIntervalSince1970) }

    // The count a reading now should give for `offset`, as the 32-bit counter shows it.
    func expectReads(_ clock: PL031, offset: Int64, sourceLocation: SourceLocation = #_sourceLocation) {
        let read = Int64(clock.read(at: 0x000, width: 4))
        let expected = Int64(UInt32(truncatingIfNeeded: Self.now + offset))
        #expect(abs(read - expected) <= 1, "read \(read), expected \(expected)", sourceLocation: sourceLocation)
    }

    func load(_ clock: PL031, offset: Int64) {
        clock.write(UInt64(UInt32(truncatingIfNeeded: Self.now + offset)), at: 0x008, width: 4)
    }

    func kept() -> Int64? {
        (try? Data(contentsOf: file)).flatMap(RealTimeClockOffset.init)?.seconds
    }

    // Right after a second starts, so that a load and what it is compared with fall in the same second.
    func atTheStartOfASecond() async throws {
        let fraction = Date.now.timeIntervalSince1970.truncatingRemainder(dividingBy: 1)
        if fraction > 0.5 {
            try await Task.sleep(for: .seconds(1.02 - fraction))
        }
    }

    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test func countsTheMacsUTCWithoutAFile() async throws {
        let clock = clock()
        expectReads(clock, offset: 0)
        #expect(clock.read(at: 0x00C, width: 4) == 1, "started")
        load(clock, offset: 3600)
        expectReads(clock, offset: 3600)
        try await Task.sleep(for: .milliseconds(150))
        clock.flush()
        #expect(clock.saves == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func startsFromWhatItsFileKeeps() throws {
        try Data("25200\n".utf8).write(to: file)
        expectReads(clock(file: file), offset: 25200)
    }

    @Test func writesTheLastLoadOnceAnInterval() async throws {
        try Data("0\n".utf8).write(to: file)
        let clock = clock(file: file, interval: .milliseconds(300))
        for index in 0..<1000 {
            load(clock, offset: index.isMultiple(of: 2) ? 10 : 20)
        }
        #expect(kept() == 0, "nothing before the interval")
        try await eventually { clock.saves == 1 }
        #expect(kept().map { abs($0 - 20) <= 1 } == true, "\(String(describing: kept()))")
        try await Task.sleep(for: .milliseconds(700))
        #expect(clock.saves == 1)
    }

    @Test func writesAtOnceAtTheStop() throws {
        try Data("0\n".utf8).write(to: file)
        let clock = clock(file: file, interval: .seconds(30))
        load(clock, offset: 30)
        clock.flush()
        #expect(kept().map { abs($0 - 30) <= 1 } == true)
        #expect(clock.saves == 1)
    }

    // A save whose deadline comes after the stop writes nothing, so that it cannot undo a revert.
    @Test func writesNothingAfterTheStop() async throws {
        let clock = clock(file: file, interval: .milliseconds(200))
        load(clock, offset: 40)
        clock.flush()
        try Data("7\n".utf8).write(to: file)
        try await Task.sleep(for: .milliseconds(500))
        #expect(kept() == 7)
        load(clock, offset: 99)
        try await Task.sleep(for: .milliseconds(500))
        #expect(kept() == 7)
        #expect(clock.saves == 1)
    }

    @Test func writesNothingForTheSameOffset() async throws {
        try Data("25200\n".utf8).write(to: file)
        let clock = clock(file: file)
        try await atTheStartOfASecond()
        clock.write(clock.read(at: 0x000, width: 4), at: 0x008, width: 4)
        try await Task.sleep(for: .milliseconds(150))
        #expect(clock.saves == 0)
        clock.flush()
        #expect(clock.saves == 0)
        #expect(kept() == 25200)
    }

    @Test func writesAMissingFileAtTheStop() throws {
        let clock = clock(file: file)
        clock.flush()
        #expect(try Data(contentsOf: file) == Data("0\n".utf8))
        #expect(clock.saves == 1)
    }

    @Test func replacesAFileThatHoldsNoClock() throws {
        try Data("garbage".utf8).write(to: file)
        let clock = clock(file: file)
        expectReads(clock, offset: 0)
        clock.flush()
        #expect(try Data(contentsOf: file) == Data("0\n".utf8))
    }

    // Main trapped on both: a sum below 0, and a 64-bit store with bit 63 set.
    @Test func wrapsAsA32BitCounter() async throws {
        try Data("-4294967295\n".utf8).write(to: file)
        let clock = clock(file: file)
        expectReads(clock, offset: -4_294_967_295)

        try await atTheStartOfASecond()
        clock.write(0xFFFF_FFFF_FFFF_FFFF, at: 0x008, width: 8)
        #expect([0xFFFF_FFFF, 0].contains(clock.read(at: 0x000, width: 8)))
        clock.flush()
        #expect(kept().map { $0 > 0 } == true)
    }

    @Test func keepsCountingWhenItCannotWrite() async throws {
        let blocker = folder.appending(path: "blocker")
        try Data("a file, not a folder".utf8).write(to: blocker)
        let clock = clock(file: blocker.appending(path: "clock"))
        load(clock, offset: 500)
        expectReads(clock, offset: 500)
        try await Task.sleep(for: .milliseconds(150))
        clock.flush()
        #expect(clock.saves == 0)
        expectReads(clock, offset: 500)
    }

    // The worker sets the clock to Windows' zone, which the file keeps as a guest's load would be kept.
    @Test func keepsWhatTheHostSets() async throws {
        let clock = clock(file: file)
        clock.load(25200)
        expectReads(clock, offset: 25200)
        try await eventually { clock.saves == 1 }
        #expect(kept() == 25200)
        clock.load(25200)
        clock.flush()
        #expect(clock.saves == 1)
    }

    @Test func savesACopyForASnapshot() throws {
        try Data("25200\n".utf8).write(to: file)
        let clock = clock(file: file, interval: .seconds(30))
        load(clock, offset: -28800)
        let copy = folder.appending(path: "snapshot-clock")
        try clock.save(to: copy)
        #expect(try RealTimeClockOffset(Data(contentsOf: copy)).map { abs($0.seconds + 28800) <= 1 } == true)
        #expect(kept() == 25200, "the machine's own file waits for its interval")
        #expect(clock.saves == 0)
        clock.flush()
    }
}
