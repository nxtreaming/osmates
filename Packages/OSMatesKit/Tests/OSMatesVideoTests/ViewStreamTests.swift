import CoreVideo
import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesVideo

// One view's encoding against a canvas that holds still, an encoder that answers each frame as asked, a viewer that
// acknowledges when told and a clock that stands still, so the 1-second rule never refuses a frame (ADR-0174). The
// hardware encoder's own tests are LowLatencyEncoderTests.
@Suite(.timeLimit(.minutes(1))) struct ViewStreamTests {
    // @unchecked: the buffer is written once at creation and only read after.
    final class Canvas: ViewCanvas, @unchecked Sendable {
        let buffer: CVPixelBuffer

        init(width: Int, height: Int) throws {
            var made: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()] as CFDictionary
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &made)
            buffer = try #require(made)
        }

        func withCanvas<Result>(_ body: (CVPixelBuffer) throws -> Result) rethrows -> Result? {
            try body(buffer)
        }
    }

    final class Viewer: Sendable {
        private let messages = Mutex<[ViewMessage]>([])

        func take(_ message: ViewMessage) {
            messages.withLock { $0.append(message) }
        }

        var all: [ViewMessage] { messages.withLock { $0 } }

        var frames: [ViewFrame] {
            all.compactMap { if case .frame(let frame) = $0 { frame } else { nil } }
        }

        func waitForFrames(_ count: Int) async throws {
            try await eventually("fewer than \(count) frames", every: .milliseconds(5)) { frames.count >= count }
        }
    }

    let epoch = DisplayEpoch(rawValue: 9)
    let size = ViewPixels(width: 1280, height: 800)
    let clock = ManualClock()
    let sessions = EncoderSessions()

    func stream(
        _ canvas: Canvas, to viewer: Viewer, sessions: EncoderSessions? = nil, encoderLimit: Duration = .seconds(5)
    ) -> ViewStream {
        let (clock, sessions) = (clock, sessions ?? self.sessions)
        return ViewStream(
            canvas: canvas, now: { clock.now.offset }, encoder: sessions.make, encoderLimit: encoderLimit,
            write: viewer.take)
    }

    func change(anew: Bool = false) -> CanvasChange {
        CanvasChange(epoch: epoch, display: size, mode: size, size: size, startsAnew: anew)
    }

    @Test func atMostTwoFramesGoBeforeAnAcknowledgmentAndTheFirstIsAKeyFrameAfterItsStream() async throws {
        let viewer = Viewer()
        let stream = stream(try Canvas(width: 1280, height: 800), to: viewer)
        await stream.canvasChanged(change(anew: true))
        try await viewer.waitForFrames(1)
        await stream.canvasChanged(change())
        try await viewer.waitForFrames(2)
        // The change is refused or reserved before the call returns, and a frame goes only for a reservation.
        await stream.canvasChanged(change())
        #expect(await stream.inFlight == 2)
        #expect(viewer.frames.count == 2, "the third waits for an acknowledgment")
        guard case .stream(let format) = viewer.all.first else {
            Issue.record("the stream's format comes first")
            return
        }
        #expect(format.size == size && format.parameterSets.first == 1)
        #expect(viewer.frames.map(\.isKeyFrame) == [true, false])
        #expect(viewer.frames.map(\.sequence) == [1, 2])
        #expect(viewer.frames.allSatisfy { $0.epoch == epoch && $0.display == size && $0.mode == size })

        try await stream.received(.ack(sequence: 1, dropped: false))
        try await viewer.waitForFrames(3)
        #expect(viewer.frames.last?.sequence == 3)
        await #expect(throws: ViewStream.Problem.acknowledgment) {
            try await stream.received(.ack(sequence: 3, dropped: false))
        }
        await stream.end()
    }

    @Test func aKeyFrameRequestEncodesTheCanvasAgainAsOne() async throws {
        let viewer = Viewer()
        let stream = stream(try Canvas(width: 1280, height: 800), to: viewer)
        await stream.canvasChanged(change(anew: true))
        try await viewer.waitForFrames(1)
        try await stream.received(.ack(sequence: 1, dropped: false))
        try await stream.received(.keyFrame)
        try await viewer.waitForFrames(2)
        #expect(viewer.frames.map(\.isKeyFrame) == [true, true])
        try await stream.received(.alive)
        await #expect(throws: ViewStream.Problem.message) { try await stream.received(.resumed) }
        await stream.end()
    }

    @Test func aCanvasPastTheEncodeCapIsScaledWithItsAspect() async throws {
        let viewer = Viewer()
        let large = ViewPixels(width: 5120, height: 3200)
        let stream = stream(try Canvas(width: 5120, height: 3200), to: viewer)
        await stream.canvasChanged(
            CanvasChange(epoch: epoch, display: large, mode: large, size: large, startsAnew: true))
        try await viewer.waitForFrames(1)
        guard case .stream(let format) = viewer.all.first else {
            Issue.record("no stream")
            return
        }
        #expect(format.size == ViewPixels(width: 2880, height: 1800))
        #expect(sessions.settings.map { ViewPixels(width: $0.width, height: $0.height) } == [format.size])
        #expect(viewer.frames.first?.display == large, "points stay the display's")
        await stream.end()
    }

    // A session that never comes holds the view and leaves the stream answering, with one session made at a time; one
    // that comes after all resumes the view.
    @Test func aSessionThatDoesNotComeHoldsTheViewUntilItDoes() async throws {
        let viewer = Viewer()
        let release = DispatchSemaphore(value: 0)
        let sessions = EncoderSessions([.after(release)])
        let stream = stream(
            try Canvas(width: 1280, height: 800), to: viewer, sessions: sessions, encoderLimit: .milliseconds(50))
        await stream.canvasChanged(change(anew: true))
        try await eventually { viewer.all.contains(.held(.encoderUnavailable)) }
        await stream.tick()
        await stream.canvasChanged(change())
        #expect(await stream.inFlight == ViewLedger.maximumInFlight, "a held view takes no frames")
        #expect(sessions.settings.count == 1, "the first is still being made")
        #expect(viewer.frames.isEmpty)

        release.signal()
        try await viewer.waitForFrames(1)
        #expect(viewer.all.filter { $0 == .resumed }.count == 1)
        #expect(viewer.frames.first?.isKeyFrame == true)
        await stream.end()
    }

    // A session refused holds the view; the next tick makes another, which resumes it.
    @Test func aRefusedSessionHoldsTheViewAndTheNextTickTriesAgain() async throws {
        let viewer = Viewer()
        let sessions = EncoderSessions([.failure])
        let stream = stream(try Canvas(width: 1280, height: 800), to: viewer, sessions: sessions)
        await stream.canvasChanged(change(anew: true))
        try await eventually { viewer.all.contains(.held(.encoderUnavailable)) }
        await stream.canvasChanged(change())
        #expect(sessions.settings.count == 1, "no other before the tick")

        await stream.tick()
        try await viewer.waitForFrames(1)
        #expect(sessions.settings.count == 2)
        #expect(viewer.all.filter { $0 == .resumed }.count == 1)
        await stream.end()
    }

    // While the source holds the view, its reason stays; the encoder's shows again once the source resumes.
    @Test func theSourcesHoldKeepsItsReasonOverTheEncoders() async throws {
        let viewer = Viewer()
        let sessions = EncoderSessions([.failure])
        let stream = stream(try Canvas(width: 1280, height: 800), to: viewer, sessions: sessions)
        await stream.canvasChanged(change(anew: true))
        try await eventually { viewer.all.contains(.held(.encoderUnavailable)) }
        await stream.held(.displayAsleep)
        await stream.resumed()
        #expect(viewer.all.suffix(3) == [.held(.displayAsleep), .resumed, .held(.encoderUnavailable)])
        await stream.end()
    }

    // A session made after its view ended goes at once.
    @Test func aSessionMadeAfterTheViewEndedIsInvalidated() async throws {
        let viewer = Viewer()
        let release = DispatchSemaphore(value: 0)
        let sessions = EncoderSessions([.after(release)])
        let stream = stream(try Canvas(width: 1280, height: 800), to: viewer, sessions: sessions)
        await stream.canvasChanged(change(anew: true))
        try await eventually { sessions.settings.count == 1 }
        #expect(await stream.inFlight == 1, "the change that waits for its session")
        await stream.end()
        release.signal()
        try await eventually { sessions.made.first?.isInvalidated == true }
        #expect(viewer.frames.isEmpty)
    }
}
