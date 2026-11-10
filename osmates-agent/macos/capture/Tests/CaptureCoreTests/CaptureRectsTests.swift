import CoreGraphics
import Foundation
import Testing

@testable import CaptureCore

// What a frame carries: the cells the samples marked since the last, from the newest image kept, against the worker's
// credits (ADR-0174 point 6).
@Suite struct CaptureRectsTests {
    let size = Size(width: 1280, height: 800)
    let start = ContinuousClock.now

    func frames(_ sent: [Sent]) -> [[Rect]] {
        var frames: [[Rect]] = []
        var rects: [Rect] = []
        for message in sent {
            switch message {
            case .rect(let rect, _): rects.append(rect)
            case .end:
                frames.append(rects)
                rects = []
            default: break
            }
        }
        return frames
    }

    @Test func aStreamStartsAtTheDisplaysModeWithItsFormatThenAFullFrame() {
        let host = FakeHost()
        let capturer = started(host)
        #expect(host.restarts.map { $0.0 } == [size])
        #expect(host.sent == [.format(size: size, mode: size)])
        capturer.take(complete(size), at: start)
        capturer.take(.want(1), at: start)
        #expect(frames(host.sent).first == Grid.bands(size))
        #expect(host.sent.last == .end(sequence: 1, isFull: true, token: 0))
        #expect(breaksTheHostsRules(host.sent, newestFull: 0) == nil)
    }

    @Test func dirtyRectsUnionUntilACredit() {
        let host = FakeHost()
        let capturer = started(host, credits: 1)
        capturer.take(complete(size), at: start)
        host.clear()
        capturer.take(complete(size, dirty: [CGRect(x: 0, y: 0, width: 10, height: 10)]), at: start + .seconds(1))
        capturer.take(complete(size, dirty: [CGRect(x: 100, y: 40, width: 5, height: 5)]), at: start + .seconds(1))
        #expect(host.bytes.isEmpty)
        capturer.take(.want(1), at: start + .seconds(1))
        #expect(
            frames(host.sent) == [[Rect(x: 0, y: 0, width: 32, height: 32), Rect(x: 96, y: 32, width: 32, height: 32)]])
        #expect(host.sent.last == .end(sequence: 2, isFull: false, token: 0))
    }

    @Test func rectsSnapToTheGridAndAreEven() {
        let host = FakeHost()
        host.mode = Size(width: 1000, height: 600)
        let size = Size(width: 1000, height: 600)
        let capturer = started(host, credits: 2)
        capturer.take(complete(size), at: start)
        capturer.take(
            complete(
                size,
                dirty: [
                    CGRect(x: 33.5, y: 1.2, width: 0.6, height: 40), CGRect(x: 995, y: 590, width: 20, height: 20),
                ]), at: start + .seconds(1))
        #expect(
            frames(host.sent).last == [
                Rect(x: 32, y: 0, width: 32, height: 32), Rect(x: 32, y: 32, width: 32, height: 32),
                Rect(x: 992, y: 576, width: 8, height: 24),
            ])
        #expect(breaksTheHostsRules(host.sent, newestFull: 0) == nil)
    }

    @Test func blankIsHeldAsDisplayAsleep() {
        let host = FakeHost()
        let capturer = started(host, credits: 1)
        capturer.take(complete(size), at: start)
        host.clear()
        capturer.take(Sample(status: .blank), at: start + .seconds(1))
        capturer.take(Sample(status: .blank), at: start + .seconds(2))
        capturer.take(.want(1), at: start + .seconds(2))
        #expect(host.sent == [.held(Held.displayAsleep.rawValue)])
        #expect(capturer.held == .displayAsleep)
    }

    @Test func aLockedScreenIsHeldAsLocked() {
        let host = FakeHost()
        let capturer = started(host)
        host.locked = true
        capturer.take(Sample(status: .suspended), at: start)
        #expect(host.sent.last == .held(Held.locked.rawValue))
        host.locked = false
        capturer.take(Sample(status: .suspended), at: start)
        #expect(host.sent.last == .held(Held.captureSuspended.rawValue))
    }

    @Test func blankThenCompleteAtTheSameSizeSendsFormatAndAFullFrame() {
        let host = FakeHost()
        let capturer = started(host, credits: 2)
        capturer.take(complete(size), at: start)
        capturer.take(Sample(status: .blank), at: start + .seconds(1))
        host.clear()
        capturer.take(complete(size, dirty: [CGRect(x: 0, y: 0, width: 4, height: 4)]), at: start + .seconds(2))
        #expect(host.sent.first == .format(size: size, mode: size))
        #expect(frames(host.sent) == [Grid.bands(size)])
        #expect(host.sent.last == .end(sequence: 2, isFull: true, token: 0))
        #expect(capturer.held == nil)
    }

    @Test func suspendedThenStartedSendsFormatAndAFullFrame() {
        let host = FakeHost()
        let capturer = started(host, credits: 2)
        capturer.take(complete(size), at: start)
        capturer.take(Sample(status: .suspended), at: start + .seconds(1))
        host.clear()
        capturer.take(Sample(status: .started, image: FakeImage(size: size)), at: start + .seconds(2))
        #expect(host.sent.first == .format(size: size, mode: size))
        #expect(host.sent.last == .end(sequence: 2, isFull: true, token: 0))
    }

    @Test func startedMarksEveryCell() {
        let host = FakeHost()
        let capturer = started(host, credits: 2)
        capturer.take(complete(size), at: start)
        host.clear()
        capturer.take(Sample(status: .started, image: FakeImage(size: size)), at: start + .seconds(1))
        let rects = frames(host.sent).first ?? []
        #expect(rects.count == 25)
        #expect(rects.allSatisfy { $0.x == 0 && $0.width == 1280 && $0.height == 32 })
        #expect(host.sent.last == .end(sequence: 2, isFull: false, token: 0))
    }

    @Test func aStoppedStreamIsHeldAndTheProcessEnds() {
        for (stop, reason): ((Capturer<FakeImage>) -> Void, Held) in [
            ({ $0.stopped(userDeclined: true) }, .screenRecordingNotAllowed),
            ({ $0.stopped(userDeclined: false) }, .captureFailed),
            ({ $0.take(Sample(status: .stopped), at: .now) }, .captureFailed),
        ] {
            let host = FakeHost()
            let capturer = started(host, credits: 2)
            stop(capturer)
            #expect(host.sent.last == .held(reason.rawValue))
            #expect(host.finished == .failed)
            host.clear()
            capturer.take(complete(size), at: start)
            #expect(host.bytes.isEmpty)
        }
    }

    @Test func fullAfterIdleSamplesIsReadFromTheKeptSurface() {
        let host = FakeHost()
        let capturer = started(host, credits: 1)
        capturer.take(complete(size, seed: 7), at: start)
        capturer.take(Sample(status: .idle), at: start + .seconds(1))
        capturer.take(Sample(status: .idle, image: FakeImage(size: size, seed: 9)), at: start + .seconds(1))
        host.clear()
        capturer.take(.full(1), at: start + .seconds(1))
        capturer.take(.want(1), at: start + .seconds(1))
        let kept = FakeImage(size: size, seed: 7).pixels(of: Grid.bands(size)) ?? []
        let sentPixels = host.sent.compactMap { message -> Data? in
            if case .rect(_, let pixels) = message { pixels } else { nil }
        }
        #expect(sentPixels == kept)
        #expect(host.sent.last == .end(sequence: 2, isFull: true, token: 1))
    }

    @Test func aFrameWaitsForACreditAndTheInterval() {
        let host = FakeHost()
        let capturer = started(host)
        capturer.take(complete(size), at: start)
        #expect(frames(host.sent).isEmpty)
        capturer.take(.want(2), at: start)
        #expect(frames(host.sent).count == 1)
        capturer.take(complete(size, dirty: [CGRect(x: 0, y: 0, width: 1, height: 1)]), at: start + .milliseconds(10))
        #expect(frames(host.sent).count == 1)
        #expect(host.wakes == [.milliseconds(23)])
        capturer.take(complete(size, dirty: [CGRect(x: 64, y: 0, width: 1, height: 1)]), at: start + .milliseconds(20))
        #expect(host.wakes.count == 1)
        capturer.wake(at: start + .milliseconds(33))
        #expect(
            frames(host.sent).last == [
                Rect(x: 0, y: 0, width: 32, height: 32), Rect(x: 64, y: 0, width: 32, height: 32),
            ])
    }

    @Test func moreThanTwoCreditsOrATokenGoingBackEndTheCapture() {
        let host = FakeHost()
        let capturer = started(host)
        capturer.take(.want(2), at: start)
        capturer.take(.want(1), at: start)
        #expect(host.finished == .failed)
        let other = FakeHost()
        let second = started(other, newestFull: 4)
        second.take(.full(4), at: start)
        #expect(other.finished == .failed)
        #expect(second.isEnded)
    }

    @Test func aCaptureStartedOnAHeldConnectionKeepsItsCreditsAndToken() {
        let host = FakeHost()
        let capturer = started(host, credits: 2, newestFull: 3)
        capturer.take(complete(size), at: start)
        #expect(host.sent.last == .end(sequence: 1, isFull: true, token: 3))
        #expect(capturer.pacer.credits == 1)
        #expect(breaksTheHostsRules(host.sent, newestFull: 3) == nil)
    }

    // A 5120 x 3200 display goes as 2880 x 1800: its dirty rects mark where they lie as given and as scaled.
    @Test func aFittedStreamMarksBothReadingsOfADirtyRect() {
        let host = FakeHost()
        host.mode = Size(width: 5120, height: 3200)
        let size = Size(width: 2880, height: 1800)
        let capturer = started(host, credits: 2)
        #expect(host.sent.first == .format(size: size, mode: Size(width: 5120, height: 3200)))
        capturer.take(complete(size), at: start)
        capturer.take(
            complete(
                size,
                dirty: [
                    CGRect(x: 100, y: 100, width: 10, height: 10), CGRect(x: 4000, y: 3000, width: 10, height: 10),
                ]), at: start + .seconds(1))
        #expect(
            frames(host.sent).last == [
                Rect(x: 32, y: 32, width: 32, height: 32), Rect(x: 96, y: 96, width: 32, height: 32),
                Rect(x: 2240, y: 1664, width: 32, height: 32),
            ])
    }

    @Test func past512RunsEachGridRowGoesAsOneSpan() {
        var grid = Grid(Size(width: 1920, height: 1200))
        for row in 0..<38 {
            for column in stride(from: row % 2, to: 60, by: 2) {
                grid.mark(x: column * 32, y: row * 32, width: 1, height: 1)
            }
        }
        let rects = grid.rects()
        #expect(rects.count == 38)
        #expect(rects.allSatisfy { $0.height <= 32 && $0.width <= 1920 })
    }

    @Test func aFullFrameGoesInEvenBandsOfAtMost4MiB() {
        for size in [Size(width: 2880, height: 1800), Size(width: 64, height: 64), Size(width: 8192, height: 2048)] {
            let bands = Grid.bands(size)
            #expect(
                bands.allSatisfy {
                    $0.bytes <= Wire.maximumBand && $0.height.isMultiple(of: 2) && $0.y.isMultiple(of: 2)
                })
            #expect(bands.map(\.height).reduce(0, +) == size.height)
        }
        #expect(Grid.bands(Size(width: 2880, height: 1800)).count == 2)
    }
}
