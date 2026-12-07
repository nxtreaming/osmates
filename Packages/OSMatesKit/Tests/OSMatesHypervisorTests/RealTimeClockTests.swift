import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesHypervisor

// The PL031 keeps what the guest set it to in the machine's `clock`, written at most once an interval and once at the
// stop, and wraps as a 32-bit counter (ADR-0065). The Mac's UTC stands still and the interval counts on a clock the
// test moves, but for `startsFromWhatItsFileKeeps`, on the Mac's own.
@Suite(.timeLimit(.minutes(1))) final class RealTimeClockTests {
    let folder: URL
    let file: URL
    let timer = ManualClock()
    static let interval = Duration.seconds(1)
    static let now = Date(timeIntervalSince1970: 1_765_000_000)

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-rtc-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appending(path: "clock")
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    func clock(file: URL? = nil) -> PL031 {
        PL031(base: 0, file: file, saveInterval: Self.interval, clock: timer, now: { Self.now })
    }

    static var seconds: Int64 { Int64(now.timeIntervalSince1970) }

    // The count a reading gives for `offset`, as the 32-bit counter shows it.
    func expectReads(_ clock: PL031, offset: Int64, sourceLocation: SourceLocation = #_sourceLocation) {
        let read = Int64(clock.read(at: 0x000, width: 4))
        let expected = Int64(UInt32(truncatingIfNeeded: Self.seconds + offset))
        #expect(read == expected, sourceLocation: sourceLocation)
    }

    func load(_ clock: PL031, offset: Int64) {
        clock.write(UInt64(UInt32(truncatingIfNeeded: Self.seconds + offset)), at: 0x008, width: 4)
    }

    func kept() -> Int64? {
        (try? Data(contentsOf: file)).flatMap(RealTimeClockOffset.init)?.seconds
    }

    // A save waits out its interval on the test's clock.
    func saveWaits() async throws {
        try await eventually { self.timer.sleepers == 1 }
    }

    @Test func countsTheMacsUTCWithoutAFile() throws {
        let clock = clock()
        expectReads(clock, offset: 0)
        #expect(clock.read(at: 0x00C, width: 4) == 1, "started")
        load(clock, offset: 3600)
        expectReads(clock, offset: 3600)
        #expect(!clock.waitsToSave)
        clock.flush()
        #expect(clock.saves == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func startsFromWhatItsFileKeeps() throws {
        try Data("25200\n".utf8).write(to: file)
        let clock = PL031(base: 0, file: file)
        let read = Int64(clock.read(at: 0x000, width: 4))
        let expected = Int64(UInt32(truncatingIfNeeded: Int64(Date.now.timeIntervalSince1970) + 25200))
        #expect(abs(read - expected) <= 1, "read \(read), expected \(expected)")
    }

    @Test func writesTheLastLoadOnceAnInterval() async throws {
        try Data("0\n".utf8).write(to: file)
        let clock = clock(file: file)
        for index in 0..<1000 {
            load(clock, offset: index.isMultiple(of: 2) ? 10 : 20)
        }
        try await saveWaits()
        timer.advance(by: Self.interval - .milliseconds(1))
        #expect(kept() == 0, "nothing before the interval")
        #expect(timer.sleepers == 1)
        timer.advance(by: .milliseconds(1))
        try await eventually(timeout: .seconds(2)) { clock.saves == 1 }
        #expect(kept() == 20)
        #expect(!clock.waitsToSave && timer.sleepers == 0, "one save for every load of the interval")
        #expect(clock.saves == 1)
    }

    @Test func writesAtOnceAtTheStop() throws {
        try Data("0\n".utf8).write(to: file)
        let clock = clock(file: file)
        load(clock, offset: 30)
        clock.flush()
        #expect(kept() == 30)
        #expect(clock.saves == 1)
    }

    // A save whose deadline comes after the stop writes nothing, so that it cannot undo a revert.
    @Test func writesNothingAfterTheStop() async throws {
        let clock = clock(file: file)
        load(clock, offset: 40)
        try await saveWaits()
        clock.flush()
        #expect(!clock.waitsToSave && timer.sleepers == 0, "the stop ended the save's wait")
        try Data("7\n".utf8).write(to: file)
        timer.advance(by: Self.interval)
        #expect(kept() == 7)
        load(clock, offset: 99)
        #expect(!clock.waitsToSave, "a load after the stop saves nothing")
        #expect(kept() == 7)
        #expect(clock.saves == 1)
    }

    @Test func writesNothingForTheSameOffset() throws {
        try Data("25200\n".utf8).write(to: file)
        let clock = clock(file: file)
        clock.write(clock.read(at: 0x000, width: 4), at: 0x008, width: 4)
        #expect(!clock.waitsToSave)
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
    @Test func wrapsAsA32BitCounter() throws {
        try Data("-4294967295\n".utf8).write(to: file)
        let clock = clock(file: file)
        expectReads(clock, offset: -4_294_967_295)

        clock.write(0xFFFF_FFFF_FFFF_FFFF, at: 0x008, width: 8)
        #expect(clock.read(at: 0x000, width: 8) == 0xFFFF_FFFF)
        clock.flush()
        #expect(kept().map { $0 > 0 } == true)
    }

    @Test func keepsCountingWhenItCannotWrite() async throws {
        let blocker = folder.appending(path: "blocker")
        try Data("a file, not a folder".utf8).write(to: blocker)
        let clock = clock(file: blocker.appending(path: "clock"))
        load(clock, offset: 500)
        expectReads(clock, offset: 500)
        try await saveWaits()
        timer.advance(by: Self.interval)
        try await eventually { !clock.waitsToSave }
        clock.flush()
        #expect(clock.saves == 0)
        expectReads(clock, offset: 500)
    }

    // The worker sets the clock to Windows' zone, which the file keeps as a guest's load would be kept.
    @Test func keepsWhatTheHostSets() async throws {
        let clock = clock(file: file)
        clock.load(25200)
        expectReads(clock, offset: 25200)
        try await saveWaits()
        timer.advance(by: Self.interval)
        try await eventually(timeout: .seconds(2)) { clock.saves == 1 }
        #expect(kept() == 25200)
        clock.load(25200)
        clock.flush()
        #expect(clock.saves == 1)
    }

    @Test func savesACopyForASnapshot() throws {
        try Data("25200\n".utf8).write(to: file)
        let clock = clock(file: file)
        load(clock, offset: -28800)
        let copy = folder.appending(path: "snapshot-clock")
        try clock.save(to: copy)
        #expect(try RealTimeClockOffset(Data(contentsOf: copy)).map { $0.seconds == -28800 } == true)
        #expect(kept() == 25200, "the machine's own file waits for its interval")
        #expect(clock.saves == 0)
        clock.flush()
    }
}
