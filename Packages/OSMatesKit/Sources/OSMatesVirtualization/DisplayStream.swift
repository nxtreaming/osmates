import AppKit
import CoreMedia
import OSMatesDomain
@preconcurrency import ScreenCaptureKit
import Synchronization

// Counts the frames of a machine's display, which Virtualization.framework does not report, with a ScreenCaptureKit
// stream of the worker's own window (ADR-0011, ADR-0035). The stream delivers a frame only when the window's
// contents change, and runs only while someone asks about the display, stopping after a minute without a request. It
// follows the view's place in the window and the size the display shows (ADR-0048).
@MainActor
final class DisplayStream {
    private let view: NSView
    private var size: (width: Int, height: Int)
    private let frames = FrameCounter()
    private var observers: [any NSObjectProtocol] = []
    private var stream: SCStream?
    // The start under way, which requests that come meanwhile wait for instead of starting another.
    private var starting: Task<Void, any Error>?
    private var lastRequest = ContinuousClock.now
    private var idleCheck: Task<Void, Never>?

    static let idleTimeout = Duration.seconds(60)
    static let pollInterval = Duration.milliseconds(10)

    init(view: NSView, width: Int, height: Int) {
        self.view = view
        size = (width, height)
        frames.onStop { [weak self] stopped in
            Task { @MainActor in self?.forget(stopped) }
        }
        view.postsFrameChangedNotifications = true
        observers.append(
            NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: view, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.reconfigure() }
            })
    }

    // The display shows another size, which frames are counted at from now on.
    func displayChanged(width: Int, height: Int) {
        size = (width, height)
        reconfigure()
    }

    // A running stream takes the view's new place and the display's size without starting over.
    private func reconfigure() {
        guard let stream, let configuration = configuration() else { return }
        frames.beginBaseline()
        stream.updateConfiguration(configuration) { _ in }
    }

    // The view's area in the window, at the display's size; nil while the view has no window.
    private func configuration() -> SCStreamConfiguration? {
        guard let configuration = DisplayCapture.configuration(of: view, width: size.width, height: size.height) else {
            return nil
        }
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        // The guest's pixels are sRGB; without this they arrive in the window's display's colour space.
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 3
        return configuration
    }

    // A stream that stopped by itself, as when its window went away, starts again with the next request.
    private func forget(_ stopped: ObjectIdentifier) {
        if let stream, ObjectIdentifier(stream) == stopped {
            self.stream = nil
        }
    }

    var frame: UInt64 {
        get async throws {
            try await ensureRunning()
            return frames.count
        }
    }

    // The newest frame and its number, or nil before the stream delivered one.
    func latest() async throws -> (image: CGImage, frame: UInt64)? {
        try await ensureRunning()
        return frames.latest
    }

    // The newest frame of a stream that runs for someone else, without starting it or keeping it running.
    var newestFrame: CGImage? {
        stream == nil ? nil : frames.latest?.image
    }

    func wait(for condition: DisplayCondition, timeout: Duration) async throws -> (frame: UInt64, isSatisfied: Bool) {
        try await ensureRunning()
        let deadline = ContinuousClock.now + timeout
        var last = frames.count
        var changed = ContinuousClock.now
        while true {
            let current = frames.count
            let time = ContinuousClock.now
            if current != last {
                last = current
                changed = time
            }
            switch condition {
            case .changed(let since) where current > since:
                return (current, true)
            case .stable(let quiet) where time - changed >= quiet:
                return (current, true)
            default:
                break
            }
            if time >= deadline {
                return (current, false)
            }
            lastRequest = .now
            try await Task.sleep(for: Self.pollInterval)
        }
    }

    private func ensureRunning() async throws {
        lastRequest = .now
        guard stream == nil else { return }
        if let starting {
            return try await starting.value
        }
        let start = Task { try await self.start() }
        starting = start
        defer { starting = nil }
        try await start.value
    }

    private func start() async throws {
        guard let window = view.window, let configuration = configuration() else {
            throw VirtualizationError.displayUnavailable
        }
        let content = try await SCShareableContent.currentProcess
        guard let shareable = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw VirtualizationError.captureFailed("the machine's window cannot be captured")
        }
        let stream = SCStream(
            filter: SCContentFilter(desktopIndependentWindow: shareable), configuration: configuration,
            delegate: frames)
        try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: frames.queue)
        frames.beginBaseline()
        try await stream.startCapture()
        self.stream = stream
        idleCheck?.cancel()
        idleCheck = Task { [weak self] in await self?.stopWhenIdle() }
    }

    private func stopWhenIdle() async {
        while let stream, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(5))
            if ContinuousClock.now - lastRequest >= Self.idleTimeout {
                self.stream = nil
                try? await stream.stopCapture()
                return
            }
        }
    }
}

// Receives the stream's frames on its own queue. ScreenCaptureKit calls a frame complete whenever the view redraws,
// which a VM's view does whether or not its pixels change, so a frame counts only when its pixels do. The first frame
// after a start is the baseline, not a change.
private final class FrameCounter: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    private struct State {
        var count: UInt64 = 0
        var change = FrameChange()
        var geometry: (width: Int, height: Int, bytesPerRow: Int)?
        var stopped: (@Sendable (ObjectIdentifier) -> Void)?
    }

    let queue = DispatchQueue(label: "com.osmates.OSMates.display-stream")
    private let state = Mutex(State())

    var count: UInt64 {
        state.withLock { $0.count }
    }

    var latest: (image: CGImage, frame: UInt64)? {
        state.withLock { state in
            guard let pixels = state.change.pixels, let geometry = state.geometry,
                let provider = CGDataProvider(data: pixels as CFData),
                let image = CGImage(
                    width: geometry.width, height: geometry.height, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: geometry.bytesPerRow,
                    space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(
                        rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { return nil }
            return (image, state.count)
        }
    }

    func onStop(_ handler: @escaping @Sendable (ObjectIdentifier) -> Void) {
        state.withLock { $0.stopped = handler }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        state.withLock { $0.stopped }?(ObjectIdentifier(stream))
    }

    // A stopped stream may have missed changes, so the next frame is a baseline again.
    func beginBaseline() {
        state.withLock { state in
            state.change = FrameChange()
            state.geometry = nil
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, Self.status(of: sampleBuffer) == .complete, let pixels = sampleBuffer.imageBuffer
        else { return }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        let frame = UnsafeRawBufferPointer(start: base, count: bytesPerRow * height)
        state.withLock { state in
            if state.change.update(frame) {
                state.count += 1
            }
            state.geometry = (CVPixelBufferGetWidth(pixels), height, bytesPerRow)
        }
    }

    private static func status(of sampleBuffer: CMSampleBuffer) -> SCFrameStatus? {
        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
            let raw = attachments.first?[.status] as? Int
        else { return nil }
        return SCFrameStatus(rawValue: raw)
    }
}
