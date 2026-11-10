import CoreGraphics
import Foundation
import Testing

@testable import CaptureCore

// The stream's size never follows the display by itself: each reconfiguration's end updates it, then `format` and a
// full frame start the new size, and samples of the old one are retired (ADR-0174 point 6).
@Suite struct CaptureResizeTests {
    let old = Size(width: 1280, height: 800)
    let new = Size(width: 1920, height: 1200)
    let start = ContinuousClock.now

    // A capture that sent its first full frame, with a credit left.
    func running(_ host: FakeHost) -> Capturer<FakeImage> {
        let capturer = started(host, credits: 2)
        capturer.take(complete(old), at: start)
        host.clear()
        return capturer
    }

    @Test func aReconfigurationUpdatesTheStreamThenSendsFormatAndAFullFrame() throws {
        let host = FakeHost()
        let capturer = running(host)
        capturer.take(complete(old, dirty: [CGRect(x: 0, y: 0, width: 8, height: 8)]), at: start)
        host.clear()
        capturer.reconfigurationBegan()
        capturer.take(complete(old, dirty: [CGRect(x: 0, y: 0, width: 8, height: 8)]), at: start + .seconds(1))
        #expect(host.bytes.isEmpty)
        host.mode = new
        capturer.reconfigurationEnded()
        let (size, generation) = try #require(host.updates.last)
        #expect(size == new)
        capturer.updated(generation: generation, succeeded: true)
        #expect(host.sent == [.format(size: new, mode: new)])
        capturer.take(.want(1), at: start + .seconds(1))
        capturer.take(complete(new), at: start + .seconds(1))
        #expect(host.sent.last == .end(sequence: 2, isFull: true, token: 0))
        #expect(breaksTheHostsRules(host.sent, newestFull: 0, after: 1) == nil)
    }

    @Test func aSampleOfTheOldSizeIsRetired() throws {
        let host = FakeHost()
        let capturer = running(host)
        host.mode = new
        capturer.reconfigurationBegan()
        capturer.reconfigurationEnded()
        let (_, generation) = try #require(host.updates.last)
        capturer.updated(generation: generation, succeeded: true)
        host.clear()
        capturer.take(complete(old, dirty: [CGRect(x: 0, y: 0, width: 8, height: 8)]), at: start + .seconds(1))
        #expect(host.bytes.isEmpty)
        #expect(host.updates.count == 1)
        capturer.take(complete(new), at: start + .seconds(1))
        #expect(host.sent.last == .end(sequence: 2, isFull: true, token: 0))
    }

    @Test func aChangeWithNoReconfigurationSaidStartsAResize() {
        let host = FakeHost()
        let capturer = running(host)
        host.mode = Size(width: 1440, height: 900)
        capturer.take(complete(Size(width: 1440, height: 900)), at: start + .seconds(1))
        #expect(host.updates.map { $0.0 } == [Size(width: 1440, height: 900)])
        let bars = Sample(
            status: .complete, image: FakeImage(size: old), dirtyRects: [],
            contentRect: CGRect(x: 0, y: 25, width: 640, height: 350), scaleFactor: 2)
        let other = FakeHost()
        let second = running(other)
        other.mode = Size(width: 1280, height: 720)
        second.take(bars, at: start + .seconds(1))
        #expect(other.bytes.isEmpty)
        #expect(other.updates.map { $0.0 } == [Size(width: 1280, height: 720)])
    }

    @Test func aFailedUpdateRestartsTheStream() throws {
        let host = FakeHost()
        let capturer = running(host)
        host.mode = new
        capturer.reconfigurationBegan()
        capturer.reconfigurationEnded()
        let (_, generation) = try #require(host.updates.last)
        capturer.updated(generation: generation, succeeded: false)
        #expect(host.restarts.last.map { $0.0 } == new)
        capturer.restarted(generation: generation, succeeded: true)
        #expect(host.sent == [.format(size: new, mode: new)])

        let failing = FakeHost()
        let second = running(failing)
        failing.mode = new
        second.reconfigurationBegan()
        second.reconfigurationEnded()
        let (_, other) = try #require(failing.updates.last)
        second.updated(generation: other, succeeded: false)
        second.restarted(generation: other, succeeded: false)
        #expect(failing.sent == [.held(Held.captureFailed.rawValue)])
        #expect(failing.finished == .failed)
    }

    @Test func onlyTheNewestUpdatesAnswerCounts() throws {
        let host = FakeHost()
        let capturer = running(host)
        host.mode = new
        capturer.reconfigurationBegan()
        capturer.reconfigurationEnded()
        host.mode = Size(width: 2560, height: 1600)
        capturer.reconfigurationBegan()
        capturer.reconfigurationEnded()
        let generations = host.updates.map { $0.1 }
        #expect(generations.count == 2)
        capturer.updated(generation: generations[0], succeeded: true)
        #expect(host.bytes.isEmpty)
        capturer.updated(generation: generations[1], succeeded: true)
        #expect(host.sent == [.format(size: Size(width: 2560, height: 1600), mode: Size(width: 2560, height: 1600))])
    }

    @Test func theSameModeAfterAReconfigurationSendsFormatAndAFullFrameWithNoUpdate() {
        let host = FakeHost()
        let capturer = running(host)
        capturer.reconfigurationBegan()
        capturer.reconfigurationEnded()
        #expect(host.updates.isEmpty)
        #expect(host.sent == [.format(size: old, mode: old)])
        capturer.take(complete(old), at: start + .seconds(1))
        #expect(host.sent.last == .end(sequence: 2, isFull: true, token: 0))
    }

    @Test func aModeTheHostTakesAtNoSizeIsHeldUntilTheNext() throws {
        let host = FakeHost()
        let capturer = running(host)
        host.mode = Size(width: 8200, height: 600)
        capturer.reconfigurationBegan()
        capturer.reconfigurationEnded()
        #expect(host.sent == [.held(Held.unsupportedFormat.rawValue)])
        capturer.take(complete(old), at: start + .seconds(1))
        #expect(host.sent.count == 1)
        host.mode = new
        capturer.reconfigurationBegan()
        capturer.reconfigurationEnded()
        let (_, generation) = try #require(host.updates.last)
        capturer.updated(generation: generation, succeeded: true)
        #expect(host.sent.count == 1)
        capturer.take(complete(new), at: start + .seconds(1))
        #expect(host.sent[1] == .format(size: new, mode: new))
        #expect(host.sent.last == .end(sequence: 2, isFull: true, token: 0))
    }

    @Test func fitsTheDisplayIntoMaxPixelsWithEvenSides() throws {
        let cap = 5_184_000
        #expect(Size(width: 2880, height: 1800).fitted(into: cap) == Size(width: 2880, height: 1800))
        #expect(Size(width: 5120, height: 3200).fitted(into: cap) == Size(width: 2880, height: 1800))
        #expect(Size(width: 1281, height: 800).fitted(into: cap) == Size(width: 1280, height: 798))
        #expect(Size(width: 1281, height: 801).fitted(into: cap) == Size(width: 1280, height: 800))
        #expect(Size(width: 63, height: 800).fitted(into: cap) == nil)
        #expect(Size(width: 8193, height: 800).fitted(into: cap) == nil)
        for mode in [
            Size(width: 6016, height: 3384), Size(width: 8192, height: 8192), Size(width: 3456, height: 2234),
            Size(width: 5119, height: 2879),
        ] {
            let fitted = try #require(mode.fitted(into: cap))
            #expect(fitted.width.isMultiple(of: 2) && fitted.height.isMultiple(of: 2), "\(mode)")
            #expect(fitted.width < mode.width && fitted.height < mode.height, "\(mode)")
            #expect(fitted.pixels <= cap, "\(mode)")
            // The host's own test of a fit's aspect.
            #expect(
                abs(fitted.width * mode.height - fitted.height * mode.width) <= 2 * max(mode.width, mode.height),
                "\(mode)")
        }
        #expect(Size(width: 8192, height: 64).fitted(into: 4096) == nil)
    }
}
