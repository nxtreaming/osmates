import AppKit
import Foundation
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout
import OSMatesTesting
@preconcurrency import ScreenCaptureKit
import Testing

@testable import OSMatesVirtualization

// The stream, captures, thumbnails and screenshots read the scanout from the GPU at their own sizes.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ScanoutStreamTests {
    typealias A = AcceleratedGPUTests

    static let timing = ScanoutStream.Timing(interval: .milliseconds(5), stillInterval: .milliseconds(20))
    // Patient, and done with the stream soon after the test.
    static let display = DisplayStream.Timing(
        startDeadline: .seconds(10), captureDeadline: .seconds(10), captureInterval: .milliseconds(20),
        screenshotWait: .seconds(10), drawnWithin: .seconds(10), retryEvery: .milliseconds(400),
        idleTimeout: .seconds(1), idleCheck: .milliseconds(50))
    // The fake renderer's pixel.
    static let pixel: [UInt8] = [0x40, 0x80, 0xC0, 0xFF]

    let renderer = FakeGPURenderer()
    let gpu: VirglGPU

    init() throws {
        gpu = VirglGPU(width: 64, height: 48, edid: nil)
        let renderer = renderer
        try gpu.start { renderer }
    }

    func send(_ bytes: [UInt8]) async throws {
        let request = try GPURequest(Data(bytes))
        await withCheckedContinuation { continuation in
            gpu.execute(request, on: .control) { _ in continuation.resume() }
        }
    }

    // A 64 by 48 resource on the scanout.
    func show() async throws {
        try await send(A.header(0x0101) + A.words(1, 2, 64, 48))
        try await send(A.header(0x0103) + A.words(0, 0, 64, 48, 0, 1))
    }

    func flush() async throws {
        try await send(A.header(0x0104) + A.words(0, 0, 64, 48, 1, 0))
    }

    func configuration(_ width: Int, _ height: Int) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        return configuration
    }

    func bytes(of image: CGImage) -> [UInt8] {
        image.dataProvider?.data.map { [UInt8]($0 as Data) } ?? []
    }

    func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }

    // B8G8R8X8, as `show` makes it.
    static let scanout = GPUScanout(
        resource: 1, rectangle: GPURectangle(x: 0, y: 0, width: 64, height: 48), format: 2)

    @Test func streamsTheScanoutAtTheStreamsSize() async throws {
        defer { gpu.stop() }
        try await show()
        let frames = FrameCounter(width: 64, height: 48)
        let stream = try await DisplayStream.Sources.scanout(gpu, timing: Self.timing)
            .startStream(0, configuration(32, 24), frames)
        defer { stream.stop() }
        try await eventually { frames.latest != nil }
        let image = try #require(frames.latest?.image)
        #expect(image.width == 32 && image.height == 24)
        #expect(Array(bytes(of: image).prefix(4)) == Self.pixel)
        let read = try #require(renderer.current.reads.first)
        #expect(read.frame.scanout == Self.scanout && read.width == 32 && read.height == 24)
    }

    // A still display is noted as drawn without a read; a new frame and a new size are read.
    @Test func readsOnlyWhatIsNew() async throws {
        defer { gpu.stop() }
        try await show()
        let frames = FrameCounter(width: 64, height: 48)
        let stream = try await DisplayStream.Sources.scanout(gpu, timing: Self.timing)
            .startStream(0, configuration(64, 48), frames)
        try await eventually { renderer.current.reads.count == 1 && frames.drawnAt != nil }
        let drawn = try #require(frames.drawnAt)
        try await Task.sleep(for: .milliseconds(100))
        #expect(renderer.current.reads.count == 1, "a still display is not read again")
        let later = try #require(frames.drawnAt)
        #expect(later > drawn, "but it is drawn")

        try await flush()
        try await eventually { renderer.current.reads.count == 2 }
        let updated = await withCheckedContinuation { continuation in
            stream.update(configuration(16, 12)) { continuation.resume(returning: $0) }
        }
        #expect(updated)
        try await eventually { renderer.current.reads.last?.width == 16 }
        #expect(renderer.current.reads.last?.height == 12)

        stream.stop()
        try await Task.sleep(for: .milliseconds(20))
        let reads = renderer.current.reads.count
        try await flush()
        try await Task.sleep(for: .milliseconds(50))
        #expect(renderer.current.reads.count == reads, "a stopped stream reads nothing")
    }

    @Test func aCaptureAndAThumbnailReadTheScanout() async throws {
        defer { gpu.stop() }
        try await show()
        let frames = FrameCounter(width: 64, height: 48, epoch: DisplayEpoch(rawValue: 3))
        let sources = DisplayStream.Sources.scanout(gpu)
        try await sources.capture(0, configuration(64, 48), DisplayEpoch(rawValue: 3), frames)
        let image = try #require(frames.latest?.image)
        #expect(image.width == 64 && image.height == 48 && Array(bytes(of: image).prefix(4)) == Self.pixel)
        try await sources.capture(0, configuration(64, 48), DisplayEpoch(rawValue: 2), frames)
        #expect(frames.latest?.frame.epoch == DisplayEpoch(rawValue: 3), "another epoch's capture does not count")
        let thumbnail = try await sources.thumbnail(0, configuration(32, 24))
        #expect(thumbnail.width == 32 && thumbnail.height == 24 && !thumbnail.png.isEmpty)
        #expect(renderer.current.reads.map(\.width) == [64, 64, 32])
    }

    @Test func withoutAScanoutTheDisplayIsBlack() async throws {
        defer { gpu.stop() }
        let frames = FrameCounter(width: 64, height: 48, epoch: DisplayEpoch(rawValue: 3))
        try await DisplayStream.Sources.scanout(gpu).capture(0, configuration(8, 6), DisplayEpoch(rawValue: 3), frames)
        let image = try #require(frames.latest?.image)
        #expect(bytes(of: image).allSatisfy { $0 == 0 } && renderer.current.reads.isEmpty)
    }

    @Test func aStoppedGPUFailsACapture() async throws {
        gpu.stop()
        let frames = FrameCounter(width: 64, height: 48)
        await #expect(throws: VirtualizationError.self) {
            try await DisplayStream.Sources.scanout(gpu).capture(
                0, configuration(8, 6), frames.shown().frame.epoch, frames)
        }
        await #expect(throws: VirtualizationError.self) {
            _ = try await DisplayStream.Sources.scanout(gpu).thumbnail(0, configuration(8, 6))
        }
    }

    // What an agent asks of the display: its state, a screenshot and a thumbnail, from the scanout.
    @Test func screenshotsComeFromTheScanout() async throws {
        defer { gpu.stop() }
        try await show()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 64, height: 48), styleMask: [.titled], backing: .buffered,
            defer: false)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 48))
        window.contentView?.addSubview(view)
        let stream = DisplayStream(
            view: view, width: 64, height: 48, machine: "omarchy", sources: .scanout(gpu, timing: Self.timing),
            timing: Self.display)
        let (image, _) = try await stream.latest()
        #expect(image.width == 64 && image.height == 48 && Array(bytes(of: image).prefix(4)) == Self.pixel)
        #expect(await stream.state().undrawn == nil)
        let thumbnail = try await stream.thumbnail(maxPixelSize: 32)
        #expect(thumbnail.width == 32 && thumbnail.height == 24)
    }
}
