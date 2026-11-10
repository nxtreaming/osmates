import CoreGraphics
import Foundation
import Testing

@testable import CaptureCore

// Fixtures/frames.bin is what this capture sends for a small display, byte for byte; the host's CaptureMessageTests
// read the same file through CaptureStream. OSMATES_CAPTURE_WRITE_FIXTURE=1 writes it again.
@Suite struct FixtureTests {
    static let file = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Fixtures/frames.bin")

    // A format, a full frame, a change, a full frame for token 1, a held display, then its format and full frame.
    static func frames() -> Data {
        let size = Size(width: 128, height: 64)
        let host = FakeHost()
        host.mode = size
        let start = ContinuousClock.now
        let capturer = started(host, credits: 2)
        capturer.take(complete(size), at: start)
        capturer.take(
            complete(size, dirty: [CGRect(x: 40, y: 8, width: 4, height: 4)], seed: 1), at: start + .seconds(1))
        capturer.take(.full(1), at: start + .seconds(1))
        capturer.take(.want(1), at: start + .seconds(2))
        capturer.take(Sample(status: .blank), at: start + .seconds(3))
        capturer.take(complete(size, seed: 2), at: start + .seconds(3))
        capturer.take(.want(1), at: start + .seconds(3))
        return host.bytes
    }

    @Test func theHostsFixtureIsWhatTheCaptureSends() throws {
        let frames = Self.frames()
        if ProcessInfo.processInfo.environment["OSMATES_CAPTURE_WRITE_FIXTURE"] == "1" {
            try frames.write(to: Self.file)
        }
        #expect(try Data(contentsOf: Self.file) == frames)
        let sent = Sent.parse(frames)
        #expect(
            sent.compactMap { message -> Sent? in
                if case .rect = message { nil } else { message }
            } == [
                .format(size: Size(width: 128, height: 64), mode: Size(width: 128, height: 64)),
                .end(sequence: 1, isFull: true, token: 0), .end(sequence: 2, isFull: false, token: 0),
                .end(sequence: 3, isFull: true, token: 1), .held(Held.displayAsleep.rawValue),
                .format(size: Size(width: 128, height: 64), mode: Size(width: 128, height: 64)),
                .end(sequence: 4, isFull: true, token: 1),
            ])
        #expect(breaksTheHostsRules(sent, newestFull: 1) == nil)
    }
}
