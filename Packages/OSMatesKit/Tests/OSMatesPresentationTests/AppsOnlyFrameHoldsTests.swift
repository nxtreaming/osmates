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

    // A host that held an older frame for a second is hung or gone.
    @Test func aHostThatHoldsAFrameForASecondLetsGo() {
        var holds = AppsOnlyFrameHolds<String>()
        _ = holds.frame(slot: 0, number: 1, for: "worker", at: Self.at(0))
        _ = holds.frame(slot: 1, number: 2, for: "worker", at: Self.at(16))
        #expect(holds.frame(slot: 2, number: 3, for: "worker", at: Self.at(999)) == .skip)
        #expect(holds.frame(slot: 2, number: 4, for: "worker", at: Self.at(1_000)) == .reset)
        #expect(holds.holds("worker") == 0)
        #expect(holds.frame(slot: 0, number: 5, for: "worker", at: Self.at(1_016)) == .hand)
        holds.remove("worker")
        #expect(holds.holds("worker") == 0)
    }
}
