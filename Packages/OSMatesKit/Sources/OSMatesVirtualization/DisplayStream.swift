import AppKit
import CoreMedia
import OSMatesApplication
import OSMatesDomain
@preconcurrency import ScreenCaptureKit
import Synchronization

// Counts the frames of a machine's display, which Virtualization.framework does not report (ADR-0011, ADR-0035), from
// a ScreenCaptureKit stream of the worker's own window, and from captures of the window while the stream gives none:
// macOS suspends the stream of a window that is not on screen, never shown, closed or minimised, and still captures it
// (ADR-0071). Both run only while someone asks about the display, stopping after a minute without a request; a
// recording's video keeps the stream and takes a capture a second of its own (ADR-0101 point 13). A start and a
// capture each have a deadline, and DrawWatch says whether macOS draws the window. It follows the view's place in the
// window and the size the display shows (ADR-0048).
@MainActor
final class DisplayStream {
    // What frames come from, which tests replace. A thumbnail's capture is its own, since a frame of another size
    // would make the counter's next frame a baseline.
    struct Sources {
        var startStream:
            @MainActor (_ window: CGWindowID, _ configuration: SCStreamConfiguration, _ frames: FrameCounter)
                async throws -> any FrameSource
        var capture:
            @Sendable (_ window: CGWindowID, _ configuration: SCStreamConfiguration, _ frames: FrameCounter)
                async throws -> Void
        var thumbnail:
            @Sendable (_ window: CGWindowID, _ configuration: SCStreamConfiguration) async throws -> Screenshot
        var isOnScreen: @MainActor (NSWindow) -> Bool
    }

    // How long a start and a capture may take, how often a window the stream does not draw is captured while someone
    // asks, and for a recording's video, how long a screenshot waits for a frame of one macOS does not draw, and how
    // long the stream and captures go on without a request or a video's look.
    struct Timing {
        var startDeadline = Duration.seconds(5)
        var captureDeadline = Duration.seconds(10)
        var captureInterval = Duration.milliseconds(200)
        var videoCaptureInterval = Duration.seconds(1)
        var screenshotWait = Duration.seconds(3)
        var drawnWithin = DrawWatch.drawnWithin
        var retryEvery = DrawWatch.retryEvery
        var idleTimeout = Duration.seconds(60)
        var idleCheck = Duration.seconds(5)
    }

    private let view: NSView
    private var size: (width: Int, height: Int)
    private let sources: Sources
    private let timing: Timing
    let frames = FrameCounter()
    let watch: DrawWatch
    private var observers: [any NSObjectProtocol] = []
    private var workspaceObservers: [any NSObjectProtocol] = []
    private var stream: (any FrameSource)?
    // The start under way, which outlives its deadline; no other starts meanwhile.
    private var starting: Task<Void, Never>?
    private var capturing: Task<Void, Never>?
    private var lastRequest = ContinuousClock.now
    // A recording's video keeps the stream, and takes captures of its own (ADR-0101 point 13).
    private var lastVideoLook: ContinuousClock.Instant?
    private var lastVideoCapture: ContinuousClock.Instant?
    private var idleCheck: Task<Void, Never>?

    static let pollInterval = Duration.milliseconds(10)

    init(
        view: NSView, width: Int, height: Int, machine: String, sources: Sources = .screenCaptureKit,
        timing: Timing = Timing(), readings: @escaping @MainActor () -> HostDisplays.Readings = HostDisplays.read
    ) {
        self.view = view
        size = (width, height)
        self.sources = sources
        self.timing = timing
        watch = DrawWatch(
            machine: machine, readings: readings, drawnWithin: timing.drawnWithin, retryEvery: timing.retryEvery)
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
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspaceObservers.append(
                workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.watch.wake() }
                })
        }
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
        stream.update(configuration)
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

    // MARK: - What the display shows

    // The first look at a display waits up to a start's deadline for a frame; once it is found undrawn, the state
    // comes at once while the stream's start and the captures try again behind it.
    func state() async -> (frame: UInt64, undrawn: String?) {
        let isFirstLook = watch.undrawnSince == nil
        request()
        let now = ContinuousClock.now
        if !isDrawn(at: now), isFirstLook, watch.mayTry(at: now) {
            await waitForFrame(upTo: timing.startDeadline)
        }
        return (frames.count, undrawn())
    }

    // The stream's newest frame, or a capture of a window the stream does not draw now, within the capture's
    // deadline; a window macOS draws nothing of fails at once, or after a moment's wait for a frame.
    func latest() async throws -> (image: CGImage, frame: UInt64) {
        request()
        let now = ContinuousClock.now
        let isStreamFresh = frames.streamDrawnAt.map { now - $0 < timing.captureInterval } ?? false
        if !isStreamFresh, isDrawn(at: now) || watch.mayTry(at: now), let window = windowID,
            let configuration = configuration()
        {
            do {
                try await capture(window: window, configuration: configuration)
            } catch {
                watch.failed(at: .now)
                throw ServiceError.displayNotDrawn(watch.reason(at: .now))
            }
        }
        if !isDrawn(at: .now) {
            await waitForFrame(upTo: timing.screenshotWait)
        }
        guard isDrawn(at: .now), let latest = frames.latest else {
            throw ServiceError.displayNotDrawn(watch.reason(at: .now))
        }
        return latest
    }

    // The newest frame of a stream or captures that run for someone else, without starting either, or one capture at
    // the thumbnail's size within the capture's deadline (ADR-0047).
    func thumbnail(maxPixelSize: Int) async throws -> Screenshot {
        let now = ContinuousClock.now
        if stream != nil || capturing != nil, isDrawn(at: now), let frame = frames.latest?.image,
            let image = DisplayCapture.scaled(frame, maxPixelSize: maxPixelSize)
        {
            return Screenshot(png: try DisplayCapture.png(image), width: image.width, height: image.height)
        }
        guard isDrawn(at: now) || watch.mayTry(at: now) else {
            throw ServiceError.displayNotDrawn(watch.reason(at: now))
        }
        let fitted = MachineThumbnail.fitted(width: size.width, height: size.height, maxPixelSize: maxPixelSize)
        guard let id = windowID,
            let configuration = DisplayCapture.configuration(of: view, width: fitted.width, height: fitted.height)
        else { throw VirtualizationError.displayUnavailable }
        let thumbnail = sources.thumbnail
        do {
            return try await withDeadline(timing.captureDeadline) { try await thumbnail(id, configuration) }
        } catch {
            watch.failed(at: .now)
            throw ServiceError.displayNotDrawn(watch.reason(at: .now))
        }
    }

    // A still screen is never one macOS does not draw.
    func wait(for condition: DisplayCondition, timeout: Duration) async -> (
        frame: UInt64, isSatisfied: Bool, undrawn: String?
    ) {
        request()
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
            let drawn = isDrawn(at: time)
            switch condition {
            case .changed(let since) where current > since:
                return (current, true, nil)
            case .stable(let quiet) where drawn && time - changed >= quiet:
                return (current, true, nil)
            default:
                break
            }
            if time >= deadline {
                return (current, false, undrawn())
            }
            lastRequest = .now
            try? await Task.sleep(for: Self.pollInterval)
            if Task.isCancelled { return (current, false, undrawn()) }
        }
    }

    private func isDrawn(at now: ContinuousClock.Instant) -> Bool {
        watch.isDrawn(drawnAt: frames.drawnAt, blankAt: frames.blankAt, at: now)
    }

    private func undrawn() -> String? {
        isDrawn(at: .now) ? nil : watch.reason(at: .now)
    }

    private func waitForFrame(upTo wait: Duration) async {
        let deadline = ContinuousClock.now + wait
        while !isDrawn(at: .now), ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: Self.pollInterval)
        }
        if !isDrawn(at: .now) {
            watch.failed(at: .now)
        }
    }

    // The stream's newest frame once its count is not `last`; while the stream draws nothing and nobody else asks, a
    // capture at most every `videoCaptureInterval`, which counts only when its pixels changed (ADR-0101 point 13).
    func videoFrame(after last: UInt64?) async -> (image: CGImage, frame: UInt64)? {
        let now = ContinuousClock.now
        lastVideoLook = now
        startStream()
        let streamDraws = frames.streamDrawnAt.map { now - $0 < timing.captureInterval * 5 } ?? false
        let due = lastVideoCapture.map { now - $0 >= timing.videoCaptureInterval } ?? true
        if !streamDraws, capturing == nil, due, isDrawn(at: now) || watch.mayTry(at: now), let window = windowID,
            let configuration = configuration()
        {
            lastVideoCapture = now
            do {
                try await capture(window: window, configuration: configuration)
            } catch {
                watch.failed(at: .now)
            }
        }
        guard isDrawn(at: .now), let latest = frames.latest, latest.frame != last else { return nil }
        return latest
    }

    // MARK: - Sources

    // Starts the stream while the window is on screen, and captures while the stream draws nothing.
    private func request() {
        lastRequest = .now
        startStream()
        if capturing == nil {
            capturing = Task { [weak self] in await self?.captureWhileAsked() }
        }
    }

    private func startStream() {
        if stream == nil, starting == nil, let window = view.window, let id = windowID, sources.isOnScreen(window),
            watch.mayTry(at: .now)
        {
            start(id)
        }
        if idleCheck == nil {
            idleCheck = Task { [weak self] in await self?.stopWhenIdle() }
        }
    }

    // A window without a window device yet has none.
    private var windowID: CGWindowID? {
        view.window.flatMap { CGWindowID(exactly: $0.windowNumber) }.flatMap { $0 > 0 ? $0 : nil }
    }

    private func start(_ id: CGWindowID) {
        guard let configuration = configuration() else { return }
        let started = ContinuousClock.now
        frames.beginBaseline()
        starting = Task { @MainActor [weak self, sources, frames] in
            do {
                let stream = try await sources.startStream(id, configuration, frames)
                self?.starting = nil
                self?.stream = stream
            } catch {
                self?.starting = nil
                self?.watch.failed(at: .now)
            }
        }
        let deadline = timing.startDeadline
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: deadline)
            if self?.starting != nil, ContinuousClock.now - started >= deadline {
                self?.watch.failed(at: .now)
            }
        }
    }

    // One capture at a time, each within its deadline, while the stream draws nothing and someone asks.
    private func captureWhileAsked() async {
        defer { capturing = nil }
        while !Task.isCancelled, ContinuousClock.now - lastRequest < timing.idleTimeout {
            let now = ContinuousClock.now
            let streamDraws = frames.streamDrawnAt.map { now - $0 < timing.captureInterval * 5 } ?? false
            if !streamDraws, watch.mayTry(at: now), let window = windowID, let configuration = configuration() {
                do {
                    try await capture(window: window, configuration: configuration)
                } catch {
                    watch.failed(at: .now)
                }
            }
            try? await Task.sleep(for: timing.captureInterval)
        }
    }

    private func capture(window: CGWindowID, configuration: SCStreamConfiguration) async throws {
        let (capture, frames) = (sources.capture, frames)
        try await withDeadline(timing.captureDeadline) { try await capture(window, configuration, frames) }
    }

    private func stopWhenIdle() async {
        defer { idleCheck = nil }
        while !Task.isCancelled {
            try? await Task.sleep(for: timing.idleCheck)
            let lastUse = max(lastRequest, lastVideoLook ?? lastRequest)
            if ContinuousClock.now - lastUse >= timing.idleTimeout {
                capturing?.cancel()
                stream?.stop()
                stream = nil
                return
            }
        }
    }
}

// A stream of the window's frames.
protocol FrameSource: AnyObject {
    func update(_ configuration: SCStreamConfiguration)
    func stop()
}

extension SCStream: FrameSource {
    func update(_ configuration: SCStreamConfiguration) {
        updateConfiguration(configuration) { _ in }
    }

    func stop() {
        stopCapture { _ in }
    }
}

extension DisplayStream.Sources {
    static let screenCaptureKit = DisplayStream.Sources(
        startStream: { window, configuration, frames in
            let content = try await SCShareableContent.currentProcess
            guard let shareable = content.windows.first(where: { $0.windowID == window }) else {
                throw VirtualizationError.captureFailed("the machine's window cannot be captured")
            }
            let stream = SCStream(
                filter: SCContentFilter(desktopIndependentWindow: shareable), configuration: configuration,
                delegate: frames)
            try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: frames.queue)
            try await stream.startCapture()
            return stream
        },
        capture: { window, configuration, frames in
            let content = try await SCShareableContent.currentProcess
            guard let shareable = content.windows.first(where: { $0.windowID == window }) else {
                throw VirtualizationError.captureFailed("the machine's window cannot be captured")
            }
            let sample = try await SCScreenshotManager.captureSampleBuffer(
                contentFilter: SCContentFilter(desktopIndependentWindow: shareable), configuration: configuration)
            frames.take(sample, captured: true)
        },
        thumbnail: { window, configuration in
            try await DisplayCapture.capture(window: window, configuration: configuration)
        },
        isOnScreen: { window in
            window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        })
}

// Receives the stream's frames on its own queue, and captures'. ScreenCaptureKit calls a frame complete whenever the
// view redraws, which a VM's view does whether or not its pixels change, so a frame counts only when its pixels do.
// The first frame after a start is the baseline, not a change, and so is a frame of another layout, as a capture's
// after the stream's. A shown window gives a sample at least once a second while macOS draws it.
final class FrameCounter: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    private struct State {
        var count: UInt64 = 0
        var change = FrameChange()
        var geometry: (width: Int, height: Int, bytesPerRow: Int)?
        var stopped: (@Sendable (ObjectIdentifier) -> Void)?
        // The last frame the stream or a capture gave, the stream's own, and the last blank one.
        var drawnAt: ContinuousClock.Instant?
        var streamDrawnAt: ContinuousClock.Instant?
        var blankAt: ContinuousClock.Instant?
    }

    let queue = DispatchQueue(label: "com.osmates.OSMates.display-stream")
    private let state = Mutex(State())

    var count: UInt64 {
        state.withLock { $0.count }
    }

    var drawnAt: ContinuousClock.Instant? {
        state.withLock { $0.drawnAt }
    }

    var streamDrawnAt: ContinuousClock.Instant? {
        state.withLock { $0.streamDrawnAt }
    }

    var blankAt: ContinuousClock.Instant? {
        state.withLock { $0.blankAt }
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
        guard type == .screen else { return }
        receive(sampleBuffer)
    }

    // Complete, started and idle samples say macOS draws the window; blank says it does not. Suspended comes while the
    // window is not on screen, which captures stand in for.
    func receive(_ sampleBuffer: CMSampleBuffer) {
        guard let status = Self.status(of: sampleBuffer) else { return }
        switch status {
        case .complete, .started:
            take(sampleBuffer, captured: false)
        case .idle:
            noteDrawn(captured: false)
        case .blank:
            noteBlank()
        default:
            break
        }
    }

    func take(_ sampleBuffer: CMSampleBuffer, captured: Bool) {
        guard let pixels = sampleBuffer.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return }
        let geometry = (
            width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels),
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixels)
        )
        take(UnsafeRawBufferPointer(start: base, count: geometry.bytesPerRow * geometry.height), geometry: geometry)
        noteDrawn(captured: captured)
    }

    func take(_ frame: UnsafeRawBufferPointer, geometry: (width: Int, height: Int, bytesPerRow: Int)) {
        state.withLock { state in
            if let known = state.geometry, known != geometry {
                state.change = FrameChange()
            }
            if state.change.update(frame) {
                state.count += 1
            }
            state.geometry = geometry
        }
    }

    func noteDrawn(captured: Bool, at now: ContinuousClock.Instant = .now) {
        state.withLock { state in
            state.drawnAt = now
            if !captured {
                state.streamDrawnAt = now
            }
        }
    }

    func noteBlank(at now: ContinuousClock.Instant = .now) {
        state.withLock { $0.blankAt = now }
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
