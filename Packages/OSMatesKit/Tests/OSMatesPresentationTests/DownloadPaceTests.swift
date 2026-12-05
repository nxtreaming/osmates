import Foundation
import OSMatesPresentation
import Testing

// ADR-0236: the creation status line's time left and stall, from the bytes of the last 30 seconds.
@Suite struct DownloadPaceTests {
    static let megabyte: UInt64 = 1 << 20

    func pace(seconds: Int, bytesPerSecond: UInt64) -> DownloadPace {
        var pace = DownloadPace()
        for second in 0...seconds {
            pace.record(received: UInt64(second) * bytesPerSecond, at: .seconds(second))
        }
        return pace
    }

    @Test func noTimeBeforeTenSecondsOfData() {
        let pace = pace(seconds: 9, bytesPerSecond: Self.megabyte)

        #expect(pace.timeLeft(received: 9 * Self.megabyte, total: 100 * Self.megabyte) == nil)
    }

    @Test func aSteadyRateGivesTheTimeLeft() {
        let pace = pace(seconds: 12, bytesPerSecond: Self.megabyte)

        #expect(pace.timeLeft(received: 12 * Self.megabyte, total: 100 * Self.megabyte) == .seconds(88))
        #expect(pace.timeLeft(received: 12 * Self.megabyte, total: nil) == nil)
    }

    @Test func aRateThatSwingsByMoreThanHalfGivesNone() {
        var pace = pace(seconds: 12, bytesPerSecond: Self.megabyte)

        pace.record(received: 60 * Self.megabyte, at: .seconds(13))

        #expect(pace.timeLeft(received: 60 * Self.megabyte, total: 100 * Self.megabyte) == nil)
    }

    @Test func thirtySecondsWithoutAByteIsAStall() {
        var pace = pace(seconds: 5, bytesPerSecond: Self.megabyte)
        for second in 6...35 {
            pace.record(received: 5 * Self.megabyte, at: .seconds(second))
        }

        #expect(!pace.isStalled(at: .seconds(34)))
        #expect(pace.isStalled(at: .seconds(35)))
        #expect(pace.timeLeft(received: 5 * Self.megabyte, total: 100 * Self.megabyte) == nil)
    }
}
