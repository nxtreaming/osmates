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
// window and the size the display shows (ADR-0048). Samples count only under the configuration made for the size the
// display shows, its epoch (ADR-0108).
@MainActor
final class DisplayStream {
    // What frames come from, which tests replace. A thumbnail's capture is its own, since a frame of another size
    // would make the counter's next frame a baseline. A capture counts in the epoch its configuration was made for.
    struct Sources {
        var startStream:
            @MainActor (_ window: CGWindowID, _ configuration: SCStreamConfiguration, _ frames: FrameCounter)
                async throws -> any FrameSource
        var capture:
            @Sendable (
                _ window: CGWindowID, _ configuration: SCStreamConfiguration, _ epoch: DisplayEpoch,
                _ frames: FrameCounter
            ) async throws -> Void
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
        // The clock the idle time and a video's captures are paced on, which tests move.
        var useClock: @Sendable () -> ContinuousClock.Instant = { .now }
    }

    private let view: NSView
    private let machine: String
    private let sources: Sources
    private let timing: Timing
    let frames: FrameCounter
    let watch: DrawWatch
    private var observers: [any NSObjectProtocol] = []
    private var workspaceObservers: [any NSObjectProtocol] = []
    private var stream: (any FrameSource)?
    // The start under way, which outlives its deadline; no other starts meanwhile.
    private var starting: Task<Void, Never>?
    private var capturing: Task<Void, Never>?
    private var lastRequest: ContinuousClock.Instant
    // A recording's video keeps the stream, and takes captures of its own (ADR-0101 point 13).
    private var lastVideoLook: ContinuousClock.Instant?
    private var lastVideoCapture: ContinuousClock.Instant?
    private var idleCheck: Task<Void, Never>?

    static let pollInterval = Duration.milliseconds(10)

    init(
        view: NSView, width: Int, height: Int, machine: String, sources: Sources = .screenCaptureKit,
        timing: Timing = Timing(), readings: @escaping @MainActor () -> HostDisplays.Readings = HostDisplays.read,
        epoch: DisplayEpoch = .random()
    ) {
        self.view = view
        self.machine = machine
        frames = FrameCounter(width: width, height: height, epoch: epoch)
        self.sources = sources
        self.timing = timing
        lastRequest = timing.useClock()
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

    // A reconfiguration of the display began: no frame is good for pointer input until it ends.
    func reconfigurationBegan() {
        frames.beginResize()
    }

    // Every reconfiguration's end; at another width or height, frames are counted at it from now on, in a new epoch.
    func reconfigurationEnded(width: Int, height: Int) {
        if frames.endResize(width: width, height: height) {
            reconfigure()
        }
    }

    // A Linux guest step, from the agent's request to its answer; a mode the guest applied is another picture at the
    // same size, in a new epoch (ADR-0136).
    func guestStepBegan(within limit: Duration) {
        frames.beginGuestStep(within: limit)
    }

    func guestStepEnded(answered: Bool) {
        if frames.endGuestStep(answered: answered) {
            reconfigure()
        }
    }

    // The handler runs on the samples' queue, so samples of the size before are counted out before it (ADR-0108).
    private func reconfigure() {
        guard let stream, let (configuration, epoch) = configuration() else { return }
        frames.beginBaseline()
        let (frames, id) = (frames, ObjectIdentifier(stream))
        stream.update(configuration) { [weak self] isInPlace in
            guard isInPlace else {
                Task { @MainActor in self?.stopStream(id) }
                return
            }
            frames.queue.async { frames.configured(stream: epoch) }
        }
    }

    // The view's area in the window, at the display's size, and the epoch of that size; nil while the view has no
    // window.
    private func configuration() -> (SCStreamConfiguration, DisplayEpoch)? {
        let shown = frames.shown()
        guard let configuration = DisplayCapture.configuration(of: view, width: shown.width, height: shown.height)
        else {
            return nil
        }
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        // The guest's pixels are sRGB; without this they arrive in the window's display's colour space.
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 3
        return (configuration, shown.frame.epoch)
    }

    // A stream that stopped by itself, as when its window went away, starts again with the next request.
    private func forget(_ stopped: ObjectIdentifier) {
        if let stream, ObjectIdentifier(stream) == stopped {
            self.stream = nil
        }
    }

    private func stopStream(_ failed: ObjectIdentifier) {
        if let stream, ObjectIdentifier(stream) == failed {
            stream.stop()
            self.stream = nil
        }
    }

    // MARK: - What the display shows

    // The first look at a display waits up to a start's deadline for a frame; once it is found undrawn, the state
    // comes at once while the stream's start and the captures try again behind it.
    func state() async -> (shown: FrameCounter.Shown, undrawn: String?) {
        let isFirstLook = watch.undrawnSince == nil
        request()
        let now = ContinuousClock.now
        if !isDrawn(at: now), isFirstLook, watch.mayTry(at: now) {
            await waitForFrame(upTo: timing.startDeadline)
        }
        return (frames.shown(), undrawn())
    }

    // Waits out a resize so the frame names the image's epoch; a window macOS draws nothing of fails (ADR-0108).
    func latest() async throws -> (image: CGImage, frame: FrameID) {
        request()
        let deadline = ContinuousClock.now + timing.screenshotWait
        var captured: ContinuousClock.Instant?
        while true {
            let now = ContinuousClock.now
            let isResizing = frames.shown(at: now).isResizing
            let isStreamFresh = frames.streamDrawnAt.map { now - $0 < timing.captureInterval } ?? false
            let isDue = captured.map { now - $0 >= timing.captureInterval } ?? true
            if !isResizing, !isStreamFresh, isDue, isDrawn(at: now) || watch.mayTry(at: now), let window = windowID,
                let (configuration, epoch) = configuration()
            {
                captured = now
                do {
                    try await capture(window: window, configuration: configuration, epoch: epoch)
                } catch {
                    watch.failed(at: .now)
                    throw ServiceError.displayNotDrawn(watch.reason(at: .now))
                }
            }
            if !frames.shown().isResizing, isDrawn(at: .now), let latest = frames.latest {
                return latest
            }
            guard ContinuousClock.now < deadline, !Task.isCancelled else { break }
            try? await Task.sleep(for: Self.pollInterval)
        }
        guard isDrawn(at: .now) else {
            watch.failed(at: .now)
            throw ServiceError.displayNotDrawn(watch.reason(at: .now))
        }
        // Still between two sizes: the newest frame of the epoch it has not left yet.
        guard let latest = frames.latest else {
            throw ServiceError.displayNotDrawn(
                "No frame of \(machine)'s display at its size came within "
                    + "\(timing.screenshotWait.components.seconds) seconds.")
        }
        return latest
    }

    // The frame a thumbnail would scale, while the stream or captures count frames for someone else (ADR-0009).
    func countedFrame() -> FrameID? {
        guard stream != nil || capturing != nil, isDrawn(at: .now) else { return nil }
        return frames.latest?.frame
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
        let size = frames.shown()
        let fitted = MachineThumbnail.fitted(width: size.width, height: size.height, maxPixelSize: maxPixelSize)
        guard let id = windowID,
            let configuration = DisplayCapture.configuration(of: view, width: fitted.width, height: fitted.height)
        else { throw VirtualizationError.displayUnavailable }
        let thumbnail = sources.thumbnail
        do {
            return try await withDeadline(timing.captureDeadline) { try await thumbnail(id, configuration) }
        } catch {
            // A caller that left says nothing of whether macOS draws the window.
            if Task.isCancelled { throw CancellationError() }
            watch.failed(at: .now)
            throw ServiceError.displayNotDrawn(watch.reason(at: .now))
        }
    }

    // A still screen is never one macOS does not draw. A frame of another epoch is a change.
    func wait(for condition: DisplayCondition, timeout: Duration) async -> (
        shown: FrameCounter.Shown, isSatisfied: Bool, undrawn: String?
    ) {
        request()
        let deadline = ContinuousClock.now + timeout
        var last = frames.shown().frame
        var changed = ContinuousClock.now
        while true {
            let shown = frames.shown()
            let time = ContinuousClock.now
            if shown.frame != last {
                last = shown.frame
                changed = time
            }
            let drawn = isDrawn(at: time)
            switch condition {
            case .changed(let since) where shown.frame.changed(since: since):
                return (shown, true, nil)
            case .stable(let quiet) where drawn && time - changed >= quiet:
                return (shown, true, nil)
            default:
                break
            }
            if time >= deadline {
                return (shown, false, undrawn())
            }
            lastRequest = timing.useClock()
            try? await Task.sleep(for: Self.pollInterval)
            if Task.isCancelled { return (shown, false, undrawn()) }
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

    // The stream's newest frame once it is not `last`; while the stream draws nothing and nobody else asks, a capture
    // at most every `videoCaptureInterval`, which counts only when its pixels changed (ADR-0101 point 13).
    func videoFrame(after last: FrameID?) async -> (image: CGImage, frame: FrameID)? {
        let now = ContinuousClock.now
        let used = timing.useClock()
        lastVideoLook = used
        startStream()
        let streamDraws = frames.streamDrawnAt.map { now - $0 < timing.captureInterval * 5 } ?? false
        let due = lastVideoCapture.map { used - $0 >= timing.videoCaptureInterval } ?? true
        if !streamDraws, capturing == nil, due, isDrawn(at: now) || watch.mayTry(at: now), let window = windowID,
            let (configuration, epoch) = configuration()
        {
            lastVideoCapture = used
            do {
                try await capture(window: window, configuration: configuration, epoch: epoch)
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
        lastRequest = timing.useClock()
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

    // Its samples count once it started, so that a stopped stream's late ones do not; a resize that ended meanwhile
    // leaves it with an earlier epoch's configuration, which it updates.
    private func start(_ id: CGWindowID) {
        guard let (configuration, epoch) = configuration() else { return }
        let started = ContinuousClock.now
        frames.beginBaseline()
        starting = Task { @MainActor [weak self, sources, frames] in
            do {
                let stream = try await sources.startStream(id, configuration, frames)
                self?.starting = nil
                self?.stream = stream
                frames.queue.async { frames.configured(stream: epoch) }
                if frames.shown().frame.epoch != epoch {
                    self?.reconfigure()
                }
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
        while !Task.isCancelled, timing.useClock() - lastRequest < timing.idleTimeout {
            let now = ContinuousClock.now
            let streamDraws = frames.streamDrawnAt.map { now - $0 < timing.captureInterval * 5 } ?? false
            if !streamDraws, watch.mayTry(at: now), let window = windowID, let (configuration, epoch) = configuration()
            {
                do {
                    try await capture(window: window, configuration: configuration, epoch: epoch)
                } catch {
                    watch.failed(at: .now)
                }
            }
            try? await Task.sleep(for: timing.captureInterval)
        }
    }

    private func capture(window: CGWindowID, configuration: SCStreamConfiguration, epoch: DisplayEpoch) async throws {
        let (capture, frames) = (sources.capture, frames)
        try await withDeadline(timing.captureDeadline) { try await capture(window, configuration, epoch, frames) }
    }

    private func stopWhenIdle() async {
        defer { idleCheck = nil }
        while !Task.isCancelled {
            try? await Task.sleep(for: timing.idleCheck)
            let lastUse = max(lastRequest, lastVideoLook ?? lastRequest)
            if timing.useClock() - lastUse >= timing.idleTimeout {
                capturing?.cancel()
                stream?.stop()
                stream = nil
                return
            }
        }
    }
}

// A stream of the window's frames. An update's completion says whether its configuration is in place.
protocol FrameSource: AnyObject {
    func update(_ configuration: SCStreamConfiguration, completion: @escaping @Sendable (Bool) -> Void)
    func stop()
}

extension SCStream: FrameSource {
    func update(_ configuration: SCStreamConfiguration, completion: @escaping @Sendable (Bool) -> Void) {
        updateConfiguration(configuration) { error in completion(error == nil) }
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
        capture: { window, configuration, epoch, frames in
            let content = try await SCShareableContent.currentProcess
            guard let shareable = content.windows.first(where: { $0.windowID == window }) else {
                throw VirtualizationError.captureFailed("the machine's window cannot be captured")
            }
            let sample = try await SCScreenshotManager.captureSampleBuffer(
                contentFilter: SCContentFilter(desktopIndependentWindow: shareable), configuration: configuration)
            frames.take(sample, from: .capture(epoch))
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
// after the stream's. A shown window gives a sample at least once a second while macOS draws it. It keeps the
// display's epoch and size: another width or height starts an epoch, whose start is a frame, and a sample counts only
// in the epoch its configuration was made for (ADR-0108).
final class FrameCounter: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    // The stream's samples count once the configuration made for the current epoch is in place; a capture's in the
    // epoch its configuration was made for.
    enum Origin: Sendable {
        case stream
        case capture(DisplayEpoch)
    }

    struct Shown: Sendable {
        var frame: FrameID
        var width: Int
        var height: Int
        var isResizing: Bool
    }

    private struct State {
        var count: UInt64 = 0
        var change = FrameChange()
        var geometry: (width: Int, height: Int, bytesPerRow: Int)?
        var stopped: (@Sendable (ObjectIdentifier) -> Void)?
        // The last frame the stream or a capture gave, the stream's own, and the last blank one.
        var drawnAt: ContinuousClock.Instant?
        var streamDrawnAt: ContinuousClock.Instant?
        var blankAt: ContinuousClock.Instant?
        var epoch: DisplayEpoch
        var size: (width: Int, height: Int)
        // The size of the epoch before, whose stream samples may still come after the update for this one.
        var sizeBefore: (width: Int, height: Int)?
        // The epoch the stream's configuration was made for, and since when a reconfiguration goes on.
        var streamEpoch: DisplayEpoch?
        var resizingSince: ContinuousClock.Instant?
        // A Linux guest step under way and the host's bound on it, apart from the device's reconfiguration, which may
        // end first (ADR-0136).
        var guestStep: (since: ContinuousClock.Instant, limit: Duration)?

        func isResizing(at now: ContinuousClock.Instant) -> Bool {
            (resizingSince.map { now - $0 < FrameCounter.resizeLimit } ?? false)
                || (guestStep.map { now - $0.since < $0.limit } ?? false)
        }

        // The pixels of the epoch before are dropped.
        mutating func startEpoch() {
            epoch = epoch.next()
            count += 1
            change = FrameChange()
            geometry = nil
        }
    }

    // A reconfiguration without an end holds no longer than a resize waits for the display to show it (ADR-0048).
    static let resizeLimit = Duration.seconds(5)

    let queue = DispatchQueue(label: "com.osmates.OSMates.display-stream")
    private let state: Mutex<State>

    init(width: Int, height: Int, epoch: DisplayEpoch = .random()) {
        state = Mutex(State(epoch: epoch, size: (width, height), streamEpoch: epoch))
    }

    func shown(at now: ContinuousClock.Instant = .now) -> Shown {
        state.withLock { state in
            Shown(
                frame: FrameID(epoch: state.epoch, number: state.count), width: state.size.width,
                height: state.size.height, isResizing: state.isResizing(at: now))
        }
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

    // The newest frame, which is of the current epoch: an epoch's start drops the pixels of the one before.
    var latest: (image: CGImage, frame: FrameID)? {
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
            return (image, FrameID(epoch: state.epoch, number: state.count))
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

    func beginResize(at now: ContinuousClock.Instant = .now) {
        state.withLock { $0.resizingSince = now }
    }

    // Ends a reconfiguration; another width or height starts an epoch. Returns whether it did.
    @discardableResult
    func endResize(width: Int, height: Int) -> Bool {
        state.withLock { state in
            state.resizingSince = nil
            guard width >= 1, height >= 1, state.size != (width, height) else { return false }
            state.sizeBefore = state.size
            state.size = (width, height)
            state.startEpoch()
            return true
        }
    }

    // A guest step without an answer holds no longer than the host waits for the agent.
    func beginGuestStep(within limit: Duration, at now: ContinuousClock.Instant = .now) {
        state.withLock { $0.guestStep = (now, limit) }
    }

    // Ends a guest step; an answer starts an epoch at the same size, whose stream samples count once the stream is
    // configured for it. Returns whether it did.
    @discardableResult
    func endGuestStep(answered: Bool) -> Bool {
        state.withLock { state in
            state.guestStep = nil
            guard answered else { return false }
            state.startEpoch()
            return true
        }
    }

    // On `queue`, after the samples of the configuration before.
    func configured(stream epoch: DisplayEpoch) {
        state.withLock { $0.streamEpoch = epoch }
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
            take(sampleBuffer, from: .stream)
        case .idle:
            noteDrawn(from: .stream)
        case .blank:
            noteBlank()
        default:
            break
        }
    }

    func take(_ sampleBuffer: CMSampleBuffer, from origin: Origin) {
        guard let pixels = sampleBuffer.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return }
        let geometry = (
            width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels),
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixels)
        )
        take(
            UnsafeRawBufferPointer(start: base, count: geometry.bytesPerRow * geometry.height), geometry: geometry,
            from: origin)
    }

    // A sample of another epoch's configuration neither counts nor says the window is drawn, and nor does a stream's of
    // the size before, which ScreenCaptureKit does not order behind an update's handler.
    func take(
        _ frame: UnsafeRawBufferPointer, geometry: (width: Int, height: Int, bytesPerRow: Int), from origin: Origin,
        at now: ContinuousClock.Instant = .now
    ) {
        state.withLock { state in
            guard Self.counts(origin, in: state) else { return }
            if case .stream = origin, let before = state.sizeBefore, before == (geometry.width, geometry.height) {
                return
            }
            if let known = state.geometry, known != geometry {
                state.change = FrameChange()
            }
            if state.change.update(frame) {
                state.count += 1
            }
            state.geometry = geometry
            Self.noteDrawn(&state, from: origin, at: now)
        }
    }

    func noteDrawn(from origin: Origin, at now: ContinuousClock.Instant = .now) {
        state.withLock { state in
            guard Self.counts(origin, in: state) else { return }
            Self.noteDrawn(&state, from: origin, at: now)
        }
    }

    private static func noteDrawn(_ state: inout State, from origin: Origin, at now: ContinuousClock.Instant) {
        state.drawnAt = now
        if case .stream = origin {
            state.streamDrawnAt = now
        }
    }

    private static func counts(_ origin: Origin, in state: State) -> Bool {
        switch origin {
        case .stream: state.streamEpoch == state.epoch
        case .capture(let epoch): epoch == state.epoch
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
