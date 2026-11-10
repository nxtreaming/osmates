import Foundation
import Testing

@testable import OSMatesVideo

// A view's rate on a fake first-in first-out link, with the ledger's admission: frames a thirtieth of a second of the
// target, key frames 3 times that, 5 ms encodes, the viewer's decoder taking each frame as it arrives (ADR-0174).
struct FakeLink {
    enum Event: Hashable {
        case change
        case output(ViewLedger.Reservation, bytes: Int, key: Bool)
        case ack(UInt64)
        case evaluate
    }

    var bandwidth: Double
    var delay: Duration
    var moving: Bool
    var rate = ViewRate()
    var ledger = ViewLedger()
    var now = Duration.zero
    var events: [(at: Duration, event: Event)] = []
    var linkFree = Duration.zero
    var pendingChange = false
    var keyFrameDue = true
    var verdicts: [(at: Duration, verdict: ViewRate.Verdict)] = []
    var history: [(at: Duration, target: Double, isScaled: Bool)] = []
    var drained: [Duration] = []
    var frames = 0

    init(megabits: Double, delay: Duration, moving: Bool = true) {
        bandwidth = megabits * 1_000_000
        self.delay = delay
        self.moving = moving
        schedule(.change, at: .zero)
        schedule(.evaluate, at: ViewRate.evaluation)
    }

    mutating func schedule(_ event: Event, at time: Duration) {
        let index = events.firstIndex { $0.at > time } ?? events.count
        events.insert((time, event), at: index)
    }

    mutating func run(until end: Duration) {
        while let first = events.first, first.at <= end {
            events.removeFirst()
            now = first.at
            handle(first.event)
        }
        now = end
    }

    mutating func handle(_ event: Event) {
        switch event {
        case .change:
            if moving { pendingChange = true }
            schedule(.change, at: now + .seconds(1) / 30)
            encodeIfPossible()
        case .output(let reservation, let bytes, let key):
            guard let sent = ledger.output(of: reservation, current: 1, bytes: bytes, isKeyFrame: key, at: now) else {
                return
            }
            rate.encoded(bytes: bytes, isKeyFrame: key, at: now)
            let depart = max(now, linkFree) + .seconds(Double(bytes * 8) / bandwidth)
            linkFree = depart
            schedule(.ack(sent.sequence), at: depart + delay * 2)
        case .ack(let sequence):
            guard let acknowledged = try? ledger.acknowledge(sequence, dropped: false, at: now) else { return }
            if acknowledged.isSample {
                rate.acknowledged(
                    bytes: acknowledged.sent.bytes, roundTrip: acknowledged.roundTrip,
                    wasLone: acknowledged.sent.wasLone, isKeyFrame: acknowledged.sent.isKeyFrame,
                    isDrains: acknowledged.sent.isDrains, at: now)
            } else if acknowledged.sent.isDrains {
                rate.drainFrameLost(at: now)
            }
            rate.inFlight(ledger.inFlight, at: now)
            encodeIfPossible()
        case .evaluate:
            let wasDraining = rate.isDraining
            verdicts.append((now, rate.evaluate(at: now)))
            history.append((now, rate.target, rate.isScaled))
            if rate.isDraining, !wasDraining { drained.append(now) }
            schedule(.evaluate, at: now + ViewRate.evaluation)
            encodeIfPossible()
        }
    }

    mutating func encodeIfPossible() {
        guard pendingChange, let reservation = ledger.reserve(generation: 1, draining: rate.isDraining, at: now) else {
            return
        }
        pendingChange = false
        rate.inFlight(ledger.inFlight, at: now)
        let share = rate.target / 8 / 30
        let bytes = Int(keyFrameDue ? share * 3 : share)
        schedule(.output(reservation, bytes: bytes, key: keyFrameDue), at: now + .milliseconds(5))
        keyFrameDue = false
        frames += 1
    }

    var overUses: [Duration] { verdicts.filter { $0.verdict == .overUse }.map(\.at) }
}

@Suite struct ViewRateTests {
    @Test func sustainedMotionOnAFastLinkRisesToTheTopWithoutADrain() {
        var link = FakeLink(megabits: 100, delay: .microseconds(1500))
        link.run(until: .seconds(3))
        #expect(link.rate.target > ViewRate.start && link.rate.target < ViewRate.maximum)
        link.run(until: .seconds(6))
        #expect(link.rate.target == ViewRate.maximum)
        #expect(link.drained.isEmpty, "frames come back before the next is made, so they are lone already")
        #expect(link.overUses.isEmpty)
    }

    @Test func aViewOpenedOnASlowLinkDrainsThenFallsToTheLinkAndSettles() {
        var link = FakeLink(megabits: 1, delay: .microseconds(1500))
        link.run(until: .seconds(3))
        #expect(link.drained.first.map { $0 <= .seconds(1) } == true, "a full window from the start has no base")
        #expect(link.overUses.first.map { $0 <= .seconds(3) } == true)
        #expect(link.rate.isScaled, "under 1.5 Mbit/s the stream goes to a 1280-pixel edge")
        link.run(until: .seconds(30))
        #expect(link.rate.target > 0.6e6 && link.rate.target < 1.4e6, "\(link.rate.target)")
        #expect(link.rate.encodedSize(of: (2880, 1800)) == (1280, 800))
    }

    @Test func anIdleScreenKeepsItsTarget() {
        var link = FakeLink(megabits: 100, delay: .microseconds(1500), moving: false)
        link.run(until: .seconds(60))
        #expect(link.rate.target == ViewRate.start)
        #expect(link.frames == 0)
    }

    @Test func aLongPathWithNoQueueNeverDecreases() {
        var link = FakeLink(megabits: 100, delay: .milliseconds(150))
        link.run(until: .seconds(20))
        #expect(link.overUses.isEmpty)
        #expect(link.rate.target == ViewRate.maximum)
    }

    @Test func overUseLowersToTheAcknowledgedRateAndTheNextEvaluationHolds() {
        var link = FakeLink(megabits: 100, delay: .microseconds(1500))
        link.run(until: .seconds(10))
        link.bandwidth = 1_000_000
        link.run(until: .seconds(13))
        let first = link.overUses.first { $0 > .seconds(10) }
        #expect(first.map { $0 <= .seconds(12) } == true)
        if let first, let index = link.verdicts.firstIndex(where: { $0.at == first }) {
            #expect(link.verdicts[index + 1].verdict == .hold)
        }
        #expect(link.rate.target <= 1.3e6)
    }

    @Test func aSamplesUnloadedRoundTripScalesTheBaseByBytes() {
        var rate = ViewRate()
        rate.acknowledged(
            bytes: 10_000, roundTrip: .milliseconds(10), wasLone: true, isKeyFrame: false, isDrains: false, at: .zero)
        rate.acknowledged(
            bytes: 40_000, roundTrip: .milliseconds(30), wasLone: true, isKeyFrame: false, isDrains: false, at: .zero)
        let small = ViewRate.Sample(at: .zero, bytes: 5_000, roundTrip: .milliseconds(12), isDrains: false)
        let large = ViewRate.Sample(at: .zero, bytes: 80_000, roundTrip: .milliseconds(90), isDrains: false)
        #expect(rate.unloaded(small) == .milliseconds(10))
        #expect(rate.unloaded(large) == .milliseconds(60))
        // A key frame acknowledged alone gives no base sample.
        var keyOnly = ViewRate()
        keyOnly.acknowledged(
            bytes: 10_000, roundTrip: .milliseconds(10), wasLone: true, isKeyFrame: true, isDrains: false, at: .zero)
        #expect(keyOnly.unloaded(small) == nil)
    }

    @Test func aCutLinkComesBackToTheTopAndTheFullSizeOnlyAfter5SecondsAt2Megabits() throws {
        var link = FakeLink(megabits: 100, delay: .microseconds(1500))
        link.bandwidth = 1_000_000
        link.run(until: .seconds(10))
        #expect(link.rate.isScaled)
        link.bandwidth = 100_000_000
        link.run(until: .seconds(30))
        #expect(link.rate.target == ViewRate.maximum)
        #expect(!link.rate.isScaled)
        let back = try #require(link.history.first { $0.at > .seconds(10) && $0.target >= 2e6 })
        let soon = link.history.filter { $0.at > back.at && $0.at < back.at + .seconds(4) }
        #expect(!soon.isEmpty && soon.allSatisfy(\.isScaled))
        #expect(link.rate.encodedSize(of: (2880, 1800)) == (2880, 1800))
        #expect(link.rate.encodedSize(of: (1024, 768)) == (1024, 768))
    }
}

@Suite struct ViewLedgerTests {
    @Test func atMostTwoInFlightAndNoneOlderThanASecond() {
        var ledger = ViewLedger()
        let first = ledger.reserve(generation: 1, draining: false, at: .zero)
        let second = ledger.reserve(generation: 1, draining: false, at: .milliseconds(10))
        #expect(first != nil && second != nil)
        let third = ledger.reserve(generation: 1, draining: false, at: .milliseconds(20))
        #expect(third == nil)
        if let first { ledger.release(first) }
        let late = ledger.reserve(generation: 1, draining: false, at: .seconds(1) + .milliseconds(10))
        #expect(late == nil, "the oldest entry is a second old")
    }

    @Test func sequencesGoWithOutputAndOnlyTheOldestSentIsAcknowledged() throws {
        var ledger = ViewLedger()
        let oneValue = ledger.reserve(generation: 1, draining: false, at: .zero)
        let one = try #require(oneValue)
        let twoValue = ledger.reserve(generation: 1, draining: false, at: .milliseconds(1))
        let two = try #require(twoValue)
        let sentOneValue = ledger.output(of: one, current: 1, bytes: 100, isKeyFrame: true, at: .milliseconds(5))
        let sentOne = try #require(sentOneValue)
        let sentTwoValue = ledger.output(of: two, current: 1, bytes: 50, isKeyFrame: false, at: .milliseconds(6))
        let sentTwo = try #require(sentTwoValue)
        #expect(sentOne.sequence == 1 && sentOne.wasLone)
        #expect(sentTwo.sequence == 2 && !sentTwo.wasLone)
        var copy = ledger
        #expect(throws: ViewLedger.Problem.notTheOldest) { try copy.acknowledge(2, dropped: false, at: .zero) }
        let acknowledged = try ledger.acknowledge(1, dropped: false, at: .milliseconds(25))
        #expect(acknowledged.roundTrip == .milliseconds(20) && acknowledged.isSample)
        let dropped = try ledger.acknowledge(2, dropped: true, at: .milliseconds(30))
        #expect(!dropped.isSample)
        #expect(ledger.isEmpty)
    }

    @Test func aReplacedSessionsPendingFramesGoAndItsSentOnesStayCounted() throws {
        var ledger = ViewLedger()
        let sentFirstValue = ledger.reserve(generation: 1, draining: false, at: .zero)
        let sentFirst = try #require(sentFirstValue)
        _ = ledger.output(of: sentFirst, current: 1, bytes: 10, isKeyFrame: true, at: .milliseconds(1))
        let pendingValue = ledger.reserve(generation: 1, draining: false, at: .milliseconds(2))
        let pending = try #require(pendingValue)
        ledger.replaceSession(below: 2)
        #expect(ledger.inFlight == 1)
        let stale = ledger.output(of: pending, current: 2, bytes: 10, isKeyFrame: false, at: .milliseconds(3))
        #expect(stale == nil)
        let nextValue = ledger.reserve(generation: 2, draining: false, at: .milliseconds(4))
        let next = try #require(nextValue)
        let full = ledger.reserve(generation: 2, draining: false, at: .milliseconds(5))
        #expect(full == nil)
        let sentValue = ledger.output(of: next, current: 2, bytes: 10, isKeyFrame: true, at: .milliseconds(6))
        let sent = try #require(sentValue)
        #expect(sent.sequence == 2, "the old session's frame still holds sequence 1")
    }

    @Test func aDrainTakesOneFrameAtATimeWithNothingAhead() throws {
        var ledger = ViewLedger()
        let busyValue = ledger.reserve(generation: 1, draining: false, at: .zero)
        let busy = try #require(busyValue)
        let behind = ledger.reserve(generation: 1, draining: true, at: .milliseconds(1))
        #expect(behind == nil)
        ledger.release(busy)
        let drainsValue = ledger.reserve(generation: 1, draining: true, at: .milliseconds(2))
        let drains = try #require(drainsValue)
        #expect(drains.isDrains)
        let second = ledger.reserve(generation: 1, draining: true, at: .milliseconds(3))
        #expect(second == nil)
        #expect(ledger.hasSilentSession(at: .seconds(2) + .milliseconds(2)))
    }
}
