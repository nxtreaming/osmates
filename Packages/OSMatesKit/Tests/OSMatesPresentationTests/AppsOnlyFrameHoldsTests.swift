import Foundation
import OSMatesPresentation
import Testing

// A host holds one or two of the display's three surfaces, and one that stopped answering lets go of them (ADR-0249
// point 7).
@Suite struct AppsOnlyFrameHoldsTests {
    static let start = ContinuousClock.now

    static func at(_ milliseconds: Int) -> ContinuousClock.Instant {
        start + .milliseconds(milliseconds)
    }

    @Test func aHostGetsAFrameWhileItHoldsNoOlderOne() {
        var holds = AppsOnlyFrameHolds<String>()
        #expect(holds.frame(slot: 0, number: 1, for: "worker", at: Self.at(0)) == .hand)
        #expect(holds.frame(slot: 1, number: 2, for: "worker", at: Self.at(16)) == .hand)
        #expect(holds.frame(slot: 2, number: 3, for: "worker", at: Self.at(32)) == .skip, "frame 1 is still held")
        let released = holds.released(slot: 0, number: 1, by: "worker")
        #expect(released)
        #expect(holds.frame(slot: 2, number: 4, for: "worker", at: Self.at(48)) == .hand)
        #expect(holds.holds("worker") == 2)
    }

    @Test func aReleaseOfAFrameNotHeldChangesNothing() {
        var holds = AppsOnlyFrameHolds<String>()
        _ = holds.frame(slot: 0, number: 1, for: "worker", at: Self.at(0))
        let otherNumber = holds.released(slot: 0, number: 9, by: "worker")
        let otherReader = holds.released(slot: 0, number: 1, by: "launcher")
        #expect(!otherNumber && !otherReader)
        #expect(holds.holds("worker") == 1)
    }

    // Each host on its own: a slow one skips frames the others get.
    @Test func hostsHoldFramesApart() {
        var holds = AppsOnlyFrameHolds<String>()
        for number in 1...2 {
            _ = holds.frame(slot: number, number: UInt64(number), for: "slow", at: Self.at(number))
            _ = holds.frame(slot: number, number: UInt64(number), for: "quick", at: Self.at(number))
        }
        let released = holds.released(slot: 1, number: 1, by: "quick")
        #expect(released)
        #expect(holds.frame(slot: 0, number: 3, for: "slow", at: Self.at(20)) == .skip)
        #expect(holds.frame(slot: 0, number: 3, for: "quick", at: Self.at(20)) == .hand)
    }

    // A host that held a frame for a second after a newer one came is hung or gone.
    @Test func aHostThatHoldsAnOlderFrameForASecondLetsGo() {
        var holds = AppsOnlyFrameHolds<String>()
        _ = holds.frame(slot: 0, number: 1, for: "worker", at: Self.at(0))
        _ = holds.frame(slot: 1, number: 2, for: "worker", at: Self.at(16))
        #expect(holds.frame(slot: 2, number: 3, for: "worker", at: Self.at(1_015)) == .skip)
        #expect(holds.frame(slot: 2, number: 4, for: "worker", at: Self.at(1_016)) == .reset)
        #expect(holds.holds("worker") == 0)
        #expect(holds.frame(slot: 0, number: 5, for: "worker", at: Self.at(1_032)) == .hand)
        holds.remove("worker")
        #expect(holds.holds("worker") == 0)
    }

    // Every surface held makes no frame, so the clock finds the hung host, with no new frame to find it at.
    @Test func theClockFindsAHungHostWithoutAFrame() {
        var holds = AppsOnlyFrameHolds<String>()
        _ = holds.frame(slot: 0, number: 1, for: "hung", at: Self.at(0))
        _ = holds.frame(slot: 0, number: 1, for: "quick", at: Self.at(0))
        _ = holds.frame(slot: 1, number: 2, for: "quick", at: Self.at(16))
        _ = holds.frame(slot: 1, number: 2, for: "hung", at: Self.at(16))
        let quickReleased = holds.released(slot: 0, number: 1, by: "quick")
        #expect(quickReleased)
        let early = holds.hung(at: Self.at(1_015))
        #expect(early.isEmpty)
        let hung = holds.hung(at: Self.at(1_016))
        #expect(hung == ["hung"])
        #expect(holds.holds("hung") == 0 && holds.holds("quick") == 1)
        let later = holds.hung(at: Self.at(2_000))
        #expect(later.isEmpty)
    }

    // A still screen sends no newer frame, and the host keeps the one it shows.
    @Test func aHostKeepsTheNewestFrameAsLongAsTheScreenIsStill() {
        var holds = AppsOnlyFrameHolds<String>()
        _ = holds.frame(slot: 0, number: 1, for: "worker", at: Self.at(0))
        let hung = holds.hung(at: Self.at(60_000))
        #expect(hung.isEmpty)
        #expect(holds.holds("worker") == 1)
    }

    // A host that missed the newest frame gets it once it lets one go, and only once.
    @Test func aSkippedHostCatchesUp() {
        var holds = AppsOnlyFrameHolds<String>()
        _ = holds.frame(slot: 0, number: 1, for: "worker", at: Self.at(0))
        _ = holds.frame(slot: 1, number: 2, for: "worker", at: Self.at(16))
        #expect(holds.frame(slot: 2, number: 3, for: "worker", at: Self.at(32)) == .skip)
        let holdingTwo = holds.caughtUp("worker")
        #expect(!holdingTwo, "it holds two")
        let released = holds.released(slot: 0, number: 1, by: "worker")
        #expect(released)
        let first = holds.caughtUp("worker")
        let second = holds.caughtUp("worker")
        #expect(first && !second)
        #expect(holds.frame(slot: 0, number: 4, for: "worker", at: Self.at(48)) == .hand)
        let handed = holds.caughtUp("worker")
        #expect(!handed)
    }

    // One reset as hung that answers again gets the newest frame.
    @Test func aHostResetAsHungCatchesUpWhenItAnswers() {
        var holds = AppsOnlyFrameHolds<String>()
        _ = holds.frame(slot: 0, number: 1, for: "worker", at: Self.at(0))
        _ = holds.frame(slot: 1, number: 2, for: "worker", at: Self.at(16))
        let hung = holds.hung(at: Self.at(1_016))
        #expect(hung == ["worker"])
        let released = holds.released(slot: 0, number: 1, by: "worker")
        #expect(!released, "it holds nothing now")
        let caughtUp = holds.caughtUp("worker")
        #expect(caughtUp)
    }
}
