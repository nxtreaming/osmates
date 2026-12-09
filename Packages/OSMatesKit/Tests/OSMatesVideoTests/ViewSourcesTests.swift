import CoreGraphics
import CoreVideo
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesVideo

// A machine's picture for its views: the guest's capture paced by the views' reservations and restarted by token at a
// span's end, and the engine's framebuffer on its frame ids (ADR-0174 points 3, 4 and 8), on an encoder that answers
// each frame.
@Suite(.timeLimit(.minutes(1))) struct ViewSourcesTests {
    static let size = ViewPixels(width: 64, height: 64)
    let sessions = EncoderSessions()

    static func frame(_ sequence: UInt64, full: Bool, token: UInt64 = 0, shade: UInt8 = 0x40) -> [CaptureEvent] {
        [
            .rect(CaptureRect(x: 0, y: 0, width: 64, height: 64, pixels: Data(repeating: shade, count: 64 * 64 * 4))),
            .frame(CaptureFrameEnd(sequence: sequence, isFull: full, token: token)),
        ]
    }

    static let format = CaptureEvent.format(CaptureFormat(size: size, mode: size, pixelFormat: .bgra, source: .x11))

    static func send(_ events: [CaptureEvent], on channel: FakeCaptureChannel) {
        for event in events {
            channel.send(event)
        }
    }

    final class Display: Sendable {
        let state = Mutex(
            DisplayState(frame: FrameID(epoch: DisplayEpoch(rawValue: 7), number: 1), width: 1280, height: 800))

        func read() -> DisplayState { state.withLock { $0 } }
    }

    final class Written: Sendable {
        let messages = Mutex<[ViewMessage]>([])

        func add(_ message: ViewMessage) { messages.withLock { $0.append(message) } }
        var all: [ViewMessage] { messages.withLock { $0 } }
        var frames: [ViewFrame] { all.compactMap { if case .frame(let frame) = $0 { frame } else { nil } } }
    }

    @Test func aGuestsFramesReachAViewOnlyAgainstItsReservationsAndASpanAsksForAFullFrame() async throws {
        let channel = FakeCaptureChannel()
        let display = Display()
        let opens = Mutex(0)
        let source = GuestScreenSource(
            open: {
                opens.withLock { $0 += 1 }
                return channel
            }, display: { display.read() },
            timing: GuestScreenSource.Timing(linger: .milliseconds(100), display: .milliseconds(10)),
            encoder: sessions.make)
        let written = Written()

        let picture = try await source.open(UUID()) { written.add($0) }

        #expect(written.all.first == .held(.agentNotUp), "nothing yet from the guest")
        try await eventually(timeout: .seconds(20)) { channel.given == [2] }
        Self.send([Self.format] + Self.frame(1, full: true), on: channel)
        try await eventually(timeout: .seconds(20)) { written.frames.count == 1 }
        #expect(written.all.contains(.resumed))
        let first = try #require(written.frames.first)
        #expect(first.isKeyFrame && first.epoch == DisplayEpoch(rawValue: 7))
        #expect(first.display == ViewPixels(width: 1280, height: 800) && first.mode == Self.size)

        // One frame out, one reservation free: the second frame needs no new credit, and none comes before an ack.
        Self.send(Self.frame(2, full: false, shade: 0x80), on: channel)
        try await eventually(timeout: .seconds(20)) { written.frames.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(channel.given == [2] && channel.credits == 0, "both reservations taken")
        try await picture.received(.ack(sequence: first.sequence, dropped: false))
        try await eventually(timeout: .seconds(20)) { channel.given == [2, 1] }

        // A span's end asks for a full frame by token, with a credit whatever the reservations, and a frame read
        // before the guest read the request encodes nothing.
        display.state.withLock { $0.isResizing = true }
        try await Task.sleep(for: .milliseconds(50))
        display.state.withLock { state in
            state = DisplayState(frame: FrameID(epoch: DisplayEpoch(rawValue: 8), number: 1), width: 1280, height: 800)
        }
        try await eventually(timeout: .seconds(20)) { channel.fullsAsked == 1 }
        let before = written.frames.count
        Self.send(Self.frame(3, full: true, token: 0), on: channel)
        try await Task.sleep(for: .milliseconds(200))
        #expect(written.frames.count == before, "read before the guest read the request")
        // The viewer's acknowledgment keeps the view's frames younger than a second, as ViewLedger needs.
        try await picture.received(.ack(sequence: written.frames[1].sequence, dropped: false))
        try await eventually(timeout: .seconds(20)) { channel.credits >= 1 }
        Self.send(Self.frame(4, full: true, token: 1), on: channel)
        try await eventually(timeout: .seconds(20)) { written.frames.last?.epoch == DisplayEpoch(rawValue: 8) }
        #expect(written.frames.last?.isKeyFrame == true)
        #expect(opens.withLock { $0 } == 1, "one connection throughout")

        await picture.end()
        try await eventually(timeout: .seconds(20)) { channel.isClosed }
    }

    // A connection that closes holds the view on its last frame; the next one's full frame resumes it.
    @Test func aClosedConnectionHoldsTheViewUntilTheNextOnesFullFrame() async throws {
        let opened = Mutex<[FakeCaptureChannel]>([])
        let display = Display()
        let source = GuestScreenSource(
            open: {
                let channel = FakeCaptureChannel()
                opened.withLock { $0.append(channel) }
                return channel
            }, display: { display.read() },
            timing: GuestScreenSource.Timing(reconnect: .milliseconds(10), display: .milliseconds(10)),
            encoder: sessions.make)
        let written = Written()
        let picture = try await source.open(UUID()) { written.add($0) }
        try await eventually(timeout: .seconds(20)) { opened.withLock { $0.first?.given } == [2] }
        let first = try #require(opened.withLock { $0.first })
        Self.send([Self.format] + Self.frame(1, full: true), on: first)
        try await eventually(timeout: .seconds(20)) { written.frames.count == 1 }

        first.fail()

        try await eventually(timeout: .seconds(20)) { written.all.contains(.held(.captureFailed)) }
        // One reservation is the first frame's, unacknowledged, so the new connection gets one credit.
        try await eventually(timeout: .seconds(20)) { opened.withLock { $0.count == 2 ? $0[1].given : [] } == [1] }
        let second = try #require(opened.withLock { $0.last })
        Self.send([Self.format] + Self.frame(1, full: true), on: second)
        try await eventually(timeout: .seconds(20)) { written.all.filter { $0 == .resumed }.count == 2 }
        #expect(written.frames.last?.isKeyFrame == true)
        await picture.end()
    }

    @Test func anAgentTooOldHoldsTheViewAndIsAskedAgain() async throws {
        let opens = Mutex(0)
        let source = GuestScreenSource(
            open: {
                opens.withLock { $0 += 1 }
                throw CaptureOpenFailure.agentTooOld
            }, display: { Display().read() },
            timing: GuestScreenSource.Timing(reconnect: .milliseconds(10), retry: .milliseconds(50)),
            encoder: sessions.make)
        let written = Written()

        let picture = try await source.open(UUID()) { written.add($0) }

        try await eventually(timeout: .seconds(20)) { written.all.contains(.held(.agentTooOld)) }
        try await eventually(timeout: .seconds(20)) { opens.withLock { $0 } >= 2 }
        await picture.end()
    }

    @Test func anEngineViewIsTheFramebufferOnItsFrameIdsWithAKeyFrameAtANewEpoch() async throws {
        let frame = Mutex(FrameID(epoch: DisplayEpoch(rawValue: 3), number: 1))
        let image = try #require(Self.image(width: 800, height: 600))
        let source = EngineViewSource(
            frames: { last in
                let current = frame.withLock { $0 }
                return current == last ? nil : (image, current)
            },
            display: {
                DisplayState(frame: frame.withLock { $0 }, width: 800, height: 600)
            }, encoder: sessions.make)
        let written = Written()

        let picture = try await source.open(UUID()) { written.add($0) }

        try await eventually(timeout: .seconds(20)) { written.frames.count == 1 }
        let first = try #require(written.frames.first)
        #expect(first.isKeyFrame && first.epoch == DisplayEpoch(rawValue: 3))
        #expect(first.mode == ViewPixels(width: 800, height: 600) && first.display == first.mode)
        #expect(written.all.first.map { if case .stream = $0 { true } else { false } } == true)
        try await picture.received(.ack(sequence: first.sequence, dropped: false))
        frame.withLock { $0 = FrameID(epoch: DisplayEpoch(rawValue: 4), number: 1) }
        try await eventually(timeout: .seconds(20)) { written.frames.last?.epoch == DisplayEpoch(rawValue: 4) }
        #expect(written.frames.last?.isKeyFrame == true)
        await picture.end()
    }

    @Test func aCanvasTakesARectsRowsWhereTheFormatPutsThem() throws {
        let canvas = ViewCanvasBuffer()
        #expect(canvas.reset(to: ViewPixels(width: 64, height: 64), format: .yuv420v))
        let luma = Data(repeating: 0x10, count: 4 * 2)
        let chroma = Data(repeating: 0x80, count: 4 * 1)
        canvas.apply([CaptureRect(x: 2, y: 2, width: 4, height: 2, pixels: luma + chroma)], format: .yuv420v)
        let read = canvas.withCanvas { buffer -> (UInt8, UInt8, UInt8) in
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
            let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            return (y[3 * yStride + 5], y[1 * yStride + 5], c[1 * cStride + 2])
        }
        #expect(read?.0 == 0x10 && read?.1 != 0x10 && read?.2 == 0x80)
        #expect(!canvas.reset(to: ViewPixels(width: 8192, height: 8192), format: .bgra), "past the canvas cap")
    }

    static func image(width: Int, height: Int) -> CGImage? {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context?.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context?.makeImage()
    }
}
