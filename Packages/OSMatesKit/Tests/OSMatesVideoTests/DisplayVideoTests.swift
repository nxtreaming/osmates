import CoreGraphics
import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesVideo

// A display's frames into a video: looks only while not held, a frame only on a new frame, and an end of its
// own at its budget (ADR-0101 point 13).
@Suite(.timeLimit(.minutes(1)), .enabled(if: hasHardwareEncoder, "This Mac has no hardware HEVC encoder."))
final class DisplayVideoTests {
    // A display whose frame moves each look, or stays.
    final class Display: Sendable {
        private let state = Mutex<(frame: FrameID, looks: Int, moves: Bool)>(
            (FrameID(epoch: DisplayEpoch(rawValue: 1), number: 1), 0, true))

        init(moves: Bool = true) {
            state.withLock { $0.moves = moves }
        }

        var looks: Int { state.withLock { $0.looks } }

        func frame(after last: FrameID?) -> (image: CGImage, frame: FrameID)? {
            let frame = state.withLock { state -> FrameID in
                state.looks += 1
                if state.moves { state.frame.number += 1 }
                return state.frame
            }
            guard frame != last else { return nil }
            return (HEVCVideoWriterTests.image(shade: Int(frame.number)), frame)
        }
    }

    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-display-video-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    func video(
        _ display: Display, maxBytes: UInt64 = 1 << 30, framesPerSecond: Int = 50,
        clock: some Clock<Duration> = ContinuousClock()
    ) throws -> DisplayVideo {
        try DisplayVideo(
            file: folder.appending(path: "video-1.mp4"), width: 320, height: 200,
            limits: VideoLimits(maxBytes: maxBytes, framesPerSecond: framesPerSecond),
            frames: { display.frame(after: $0) }, clock: clock)
    }

    // Each look waits its interval on the clock, which the test moves once it waits.
    static func look(_ clock: ManualClock, after interval: Duration) async throws {
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: interval)
    }

    @Test func looksOnlyWhileNotHeld() async throws {
        let display = Display()
        let clock = ManualClock()
        let video = try video(display, clock: clock)
        clock.advance(by: .milliseconds(150))
        #expect(display.looks == 0 && clock.sleepers == 0, "it starts held")
        await video.hold(false)
        for _ in 0..<3 {
            try await Self.look(clock, after: .milliseconds(20))
        }
        try await eventually { display.looks > 2 }
        await video.hold(true)
        let looks = display.looks
        try await eventually { clock.sleepers == 0 }
        clock.advance(by: .milliseconds(200))
        #expect(display.looks <= looks + 1, "held, it looks at nothing")
        let summary = await video.finish(.closed)
        #expect(summary.frames > 0 && summary.frames + summary.dropped <= display.looks, "\(summary)")
        #expect(summary.end == .closed && summary.bytes > 0)
    }

    @Test func takesAFrameOnlyOnANewFrameNumber() async throws {
        let display = Display(moves: false)
        let video = try video(display)
        await video.hold(false)
        // A look begins after the one before it took its frame.
        try await eventually(timeout: .seconds(10)) { display.looks > 3 }
        let summary = await video.finish(.closed)
        #expect(summary.frames == 1, "\(summary), \(display.looks) looks")
    }

    @Test func looksAtMostFiveTimesASecond() async throws {
        let display = Display()
        let clock = ManualClock()
        let video = try video(display, framesPerSecond: 5, clock: clock)
        await video.hold(false)
        for _ in 0..<5 {
            try await eventually { clock.sleepers == 1 }
            clock.advance(by: .milliseconds(199))
            #expect(clock.sleepers == 1, "not before a fifth of a second")
            clock.advance(by: .milliseconds(1))
        }
        try await eventually { clock.sleepers == 1 }
        await video.hold(true)
        let summary = await video.finish(.closed)
        #expect((3...6).contains(display.looks), "\(display.looks) looks in a second")
        #expect(summary.frames <= display.looks, "\(summary)")
    }

    // What the display shows at a resume goes in, though its frame number is the one before the hold, as a display
    // stream that stopped while held starts with.
    @Test func takesTheScreenAtEachResume() async throws {
        let display = Display(moves: false)
        let video = try video(display)
        await video.hold(false)
        try await eventually(timeout: .seconds(10)) { display.looks > 1 }
        await video.hold(true)
        let looks = display.looks
        await video.hold(false)
        // The look the hold cut can still count once.
        try await eventually(timeout: .seconds(10)) { display.looks > looks + 2 }
        let summary = await video.finish(.closed)
        #expect(summary.frames == 2, "\(summary)")
    }

    @Test func endsByItselfAtItsBudget() async throws {
        let display = Display()
        let video = try video(display, maxBytes: 1000)
        await video.hold(false)
        try await eventually(timeout: .seconds(10)) { display.looks > 0 }
        try await Task.sleep(for: .milliseconds(200))
        let looks = display.looks
        try await Task.sleep(for: .milliseconds(200))
        #expect(display.looks == looks, "it stopped looking")
        let summary = await video.finish(.closed)
        #expect(summary.end == .capped && summary.frames == 0, "\(summary)")
    }

    @Test func finishesOnce() async throws {
        let display = Display()
        let video = try video(display)
        await video.hold(false)
        try await eventually(timeout: .seconds(10)) { display.looks > 1 }
        async let first = video.finish(.closed)
        async let second = video.finish(.machineStopped)
        let (one, two) = await (first, second)
        #expect(one == two)
        await video.hold(false)
        #expect(await video.finish(.osmatesdLost) == one, "a finished video takes no more frames")
    }
}
