import AppKit
import CoreMedia
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
@preconcurrency import ScreenCaptureKit
import Synchronization
import Testing

@testable import OSMatesVirtualization

// What the stream and the captures feed, as the test scripts them.
final class ScriptedFrames: Sendable {
    enum Outcome: Sendable {
        case hangs
        case fails
        // Hands a frame of these bytes to the counter.
        case draws(UInt8)
        // A start that takes this long, then draws.
        case drawsAfter(Duration, UInt8)
    }

    private let state = Mutex<(start: Outcome, capture: Outcome, starts: Int, captures: Int)>((.hangs, .hangs, 0, 0))
    private let thumbnailCount = Mutex(0)
    // The streams made, newest last.
    private let made = Mutex<[Stream]>([])

    var start: Outcome {
        get { state.withLock { $0.start } }
        set { state.withLock { $0.start = newValue } }
    }

    var capture: Outcome {
        get { state.withLock { $0.capture } }
        set { state.withLock { $0.capture = newValue } }
    }

    var starts: Int {
        state.withLock { $0.starts }
    }

    var captures: Int {
        state.withLock { $0.captures }
    }

    var thumbnails: Int {
        thumbnailCount.withLock { $0 }
    }

    var streams: [Stream] {
        made.withLock { $0 }
    }

    static func draw(_ byte: UInt8, into frames: FrameCounter, from origin: FrameCounter.Origin, width: Int = 2) {
        let pixels = [UInt8](repeating: byte, count: width * 2 * 4)
        pixels.withUnsafeBytes {
            frames.take($0, geometry: (width: width, height: 2, bytesPerRow: width * 4), from: origin)
        }
    }

    func sources(onScreen: @escaping @MainActor () -> Bool) -> DisplayStream.Sources {
        DisplayStream.Sources(
            startStream: { _, _, frames in
                let outcome = self.state.withLock { state in
                    state.starts += 1
                    return state.start
                }
                switch outcome {
                case .hangs:
                    try await Task.sleep(for: .seconds(3600))
                    throw CancellationError()
                case .fails:
                    throw VirtualizationError.captureFailed("no stream")
                case .draws(let byte):
                    Self.draw(byte, into: frames, from: .stream)
                    return self.made.withLock { made in
                        made.append(Stream())
                        return made[made.count - 1]
                    }
                case .drawsAfter(let delay, let byte):
                    try await Task.sleep(for: delay)
                    Self.draw(byte, into: frames, from: .stream)
                    return self.made.withLock { made in
                        made.append(Stream())
                        return made[made.count - 1]
                    }
                }
            },
            capture: { _, _, epoch, frames in
                let outcome = self.state.withLock { state in
                    state.captures += 1
                    return state.capture
                }
                switch outcome {
                case .hangs:
                    try await Task.sleep(for: .seconds(3600))
                case .fails:
                    throw VirtualizationError.captureFailed("no capture")
                case .draws(let byte), .drawsAfter(_, let byte):
                    Self.draw(byte, into: frames, from: .capture(epoch))
                }
            },
            thumbnail: { _, _ in
                self.thumbnailCount.withLock { $0 += 1 }
                switch self.capture {
                case .hangs:
                    try await Task.sleep(for: .seconds(3600))
                    throw CancellationError()
                case .fails:
                    throw VirtualizationError.captureFailed("no capture")
                case .draws, .drawsAfter:
                    return Screenshot(png: Data(), width: 2, height: 2)
                }
            },
            isOnScreen: { _ in onScreen() })
    }

    // A sample as the stream hands it over, with its status and 2 by 2 pixels of `byte`.
    static func sample(_ status: SCFrameStatus, byte: UInt8 = 0) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &pixels)
        let buffer = try #require(pixels)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), Int32(byte), CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescription: try #require(format), sampleTiming: &timing,
            sampleBufferOut: &sample)
        let made = try #require(sample)
        let attachments = try #require(CMSampleBufferGetSampleAttachmentsArray(made, createIfNecessary: true))
        let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(
            first, Unmanaged.passUnretained(SCStreamFrameInfo.status.rawValue as CFString).toOpaque(),
            Unmanaged.passUnretained(status.rawValue as NSNumber).toOpaque())
        return made
    }

    // Its updates complete when the test says.
    final class Stream: FrameSource, Sendable {
        private let state = Mutex<(pending: [@Sendable (Bool) -> Void], updates: Int, stops: Int)>(([], 0, 0))

        var updates: Int {
            state.withLock { $0.updates }
        }

        var stops: Int {
            state.withLock { $0.stops }
        }

        func update(_ configuration: SCStreamConfiguration, completion: @escaping @Sendable (Bool) -> Void) {
            state.withLock { state in
                state.updates += 1
                state.pending.append(completion)
            }
        }

        func completeUpdates(inPlace: Bool = true) {
            let pending = state.withLock { state in
                defer { state.pending = [] }
                return state.pending
            }
            for completion in pending {
                completion(inPlace)
            }
        }

        func stop() {
            state.withLock { $0.stops += 1 }
        }
    }
}

// A display macOS does not draw is not waited on; a window not on screen is read by captures (ADR-0071).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct DisplayStreamTests {
    static let timing = DisplayStream.Timing(
        startDeadline: .milliseconds(300), captureDeadline: .milliseconds(300), captureInterval: .milliseconds(20),
        screenshotWait: .milliseconds(200), drawnWithin: .milliseconds(200), retryEvery: .milliseconds(400))
    // For a test about where frames come from, not how soon: on a loaded host the main actor runs the captures late.
    static let patient = DisplayStream.Timing(
        startDeadline: .seconds(10), captureDeadline: .seconds(10), captureInterval: .milliseconds(20),
        screenshotWait: .seconds(10), drawnWithin: .seconds(10), retryEvery: .milliseconds(400))

    // For a recording's video: its own captures, and a stream it keeps past an idle time.
    static let video = DisplayStream.Timing(
        startDeadline: .milliseconds(300), captureDeadline: .seconds(10), captureInterval: .milliseconds(20),
        videoCaptureInterval: .milliseconds(300), screenshotWait: .milliseconds(200), drawnWithin: .seconds(10),
        retryEvery: .milliseconds(400), idleTimeout: .milliseconds(300), idleCheck: .milliseconds(20))

    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 64, height: 64), styleMask: [.titled], backing: .buffered,
        defer: false)
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
    let scripted = ScriptedFrames()

    init() {
        window.contentView?.addSubview(view)
    }

    static let epoch = DisplayEpoch(rawValue: 0x10)

    func stream(onScreen: Bool = true, timing: DisplayStream.Timing = Self.timing) -> DisplayStream {
        DisplayStream(
            view: view, width: 2, height: 2, machine: "dev", sources: scripted.sources { onScreen }, timing: timing,
            readings: { HostDisplays.Readings(displaysAsleep: true, isOnConsole: true, load: 1) }, epoch: Self.epoch)
    }

    @Test func aStartThatNeverReturnsLeavesTheDisplayUndrawnAtOnce() async throws {
        let stream = stream()

        // The first waits out the 300 ms start deadline; the second waits for nothing.
        var started = ContinuousClock.now
        let first = await stream.state()
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(first.undrawn?.contains("the Mac's displays are asleep") == true)

        started = ContinuousClock.now
        let second = await stream.state()
        #expect(ContinuousClock.now - started < .milliseconds(100))
        #expect(second.undrawn != nil)
        #expect(scripted.starts == 1)

        // Past the pause after a failure the captures try again behind it, and the state still comes at once.
        try await Task.sleep(for: .milliseconds(450))
        started = ContinuousClock.now
        #expect(await stream.state().undrawn != nil)
        #expect(ContinuousClock.now - started < .milliseconds(100))
    }

    // Starts and captures share one pause after a failure; once a capture finds the window drawn, the stream starts
    // again.
    @Test func aFailedStartIsTriedAgainOnceTheWindowDraws() async throws {
        scripted.start = .fails
        scripted.capture = .fails
        let stream = stream()

        _ = await stream.state()
        _ = await stream.state()
        #expect(scripted.starts == 1)
        scripted.start = .draws(1)
        scripted.capture = .draws(1)
        try await Task.sleep(for: .milliseconds(450))
        try await eventually { await stream.state().undrawn == nil }
        try await eventually { scripted.starts == 2 }
    }

    func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }

    @Test func idleSamplesKeepItDrawn() async throws {
        scripted.start = .draws(1)
        scripted.capture = .fails
        let stream = stream()
        #expect(await stream.state().undrawn == nil)

        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(100))
            stream.frames.noteDrawn(from: .stream)
        }

        #expect(await stream.state().undrawn == nil)
        #expect(try await stream.latest().image.width == 2)
    }

    @Test func samplesThatStopLeaveItUndrawn() async throws {
        scripted.start = .draws(1)
        scripted.capture = .fails
        let stream = stream()
        #expect(await stream.state().undrawn == nil)

        try await Task.sleep(for: .milliseconds(250))

        #expect(await stream.state().undrawn != nil)
        await #expect {
            _ = try await stream.latest()
        } throws: { error in
            if case .displayNotDrawn = error as? ServiceError { true } else { false }
        }
    }

    @Test func aBlankSampleMakesItUndrawnAtOnce() async throws {
        scripted.start = .draws(1)
        scripted.capture = .fails
        let stream = stream()
        #expect(await stream.state().undrawn == nil)

        stream.frames.noteBlank()

        let started = ContinuousClock.now
        #expect(await stream.state().undrawn != nil)
        #expect(ContinuousClock.now - started < .seconds(1))
    }

    @Test func aStillScreenIsNeverStableWhileUndrawn() async throws {
        let stream = stream()

        let wait = await stream.wait(for: .stable(quiet: .milliseconds(50)), timeout: .milliseconds(300))

        #expect(!wait.isSatisfied)
        #expect(wait.undrawn != nil)
    }

    @Test func aWakeTriesAgainAtOnce() async throws {
        scripted.start = .fails
        let stream = stream()
        _ = await stream.state()
        #expect(scripted.starts == 1)

        scripted.start = .draws(1)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(10))
        _ = await stream.state()

        try await eventually { scripted.starts == 2 }
        try await eventually { await stream.state().undrawn == nil }
    }

    // macOS suspends the stream of a window that is not on screen, and still captures it.
    @Test func aWindowNotOnScreenIsReadByCaptures() async throws {
        scripted.capture = .draws(1)
        let stream = stream(onScreen: false, timing: Self.patient)

        let first = await stream.state()
        #expect(first.undrawn == nil)
        scripted.capture = .draws(2)
        let changed = await stream.wait(for: .changed(since: first.shown.frame), timeout: .seconds(10))

        #expect(changed.isSatisfied)
        #expect(scripted.starts == 0)
        #expect(try await stream.latest().frame == changed.shown.frame)
    }

    // A recording's video of a window not on screen takes a capture an interval of its own, which counts only when its
    // pixels changed, and starts no capture loop (ADR-0101 point 13). The interval passes on the test's clock.
    @Test func aVideoCapturesAWindowNotOnScreenAtItsOwnPace() async throws {
        let paced = Locked(ContinuousClock.now)
        var timing = Self.video
        timing.useClock = { paced.value }
        scripted.capture = .draws(1)
        let stream = stream(onScreen: false, timing: timing)
        let first = try #require(await stream.videoFrame(after: nil))
        #expect(await stream.videoFrame(after: first.frame) == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(scripted.captures == 1, "one capture within the interval, and no loop of captures")
        paced.withLock { $0 += timing.videoCaptureInterval }
        #expect(await stream.videoFrame(after: first.frame) == nil, "an unchanged capture")
        #expect(scripted.captures == 2)
        scripted.capture = .draws(2)
        paced.withLock { $0 += timing.videoCaptureInterval }
        let next = await stream.videoFrame(after: first.frame)
        #expect(next != nil && next?.frame != first.frame && scripted.captures == 3)
        #expect(scripted.starts == 0)
    }

    @Test func aVideoTakesNoCaptureWhileTheStreamDraws() async throws {
        scripted.start = .draws(1)
        scripted.capture = .draws(2)
        let stream = stream(timing: Self.video)
        _ = await stream.videoFrame(after: nil)
        try await eventually { scripted.starts == 1 && stream.frames.streamDrawnAt != nil }
        let captures = scripted.captures
        for _ in 0..<25 {
            stream.frames.noteDrawn(from: .stream)
            _ = await stream.videoFrame(after: nil)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(scripted.captures == captures, "the stream's frames for longer than the video's capture interval")
    }

    // A video's looks keep the stream past the idle time, which stops it once they end. The time passes on the test's
    // clock.
    @Test func aVideoKeepsTheStream() async throws {
        let used = Locked(ContinuousClock.now)
        var timing = Self.video
        timing.useClock = { used.value }
        scripted.start = .draws(1)
        scripted.capture = .draws(1)
        let stream = stream(timing: timing)
        _ = await stream.videoFrame(after: nil)
        try await eventually { scripted.starts == 1 }
        for _ in 0..<20 {
            used.withLock { $0 += .milliseconds(40) }
            _ = await stream.videoFrame(after: nil)
            try await Task.sleep(for: timing.idleCheck)
        }
        #expect(scripted.starts == 1, "kept for 800 ms, past an idle time of 300")
        used.withLock { $0 += .milliseconds(500) }
        try await eventually { scripted.streams.first?.stops == 1 }
        _ = await stream.videoFrame(after: nil)
        try await eventually { scripted.starts == 2 }
    }

    // A capture that never returns: a screenshot fails at its deadline with the reason.
    @Test func aScreenshotEndsAtTheCapturesDeadline() async throws {
        let stream = stream(onScreen: false)

        let started = ContinuousClock.now
        await #expect {
            _ = try await stream.latest()
        } throws: { error in
            guard case .displayNotDrawn(let reason) = error as? ServiceError else { return false }
            return reason.contains("the Mac's displays are asleep")
        }
        let took = ContinuousClock.now - started
        #expect(took >= Self.timing.captureDeadline && took < .seconds(2), "\(took)")
    }

    @Test func aThumbnailEndsAtTheCapturesDeadline() async throws {
        let stream = stream(onScreen: false)

        let started = ContinuousClock.now
        await #expect {
            _ = try await stream.thumbnail(maxPixelSize: 64)
        } throws: { error in
            guard case .displayNotDrawn(let reason) = error as? ServiceError else { return false }
            return reason.contains("the Mac's displays are asleep")
        }
        let took = ContinuousClock.now - started
        #expect(took >= Self.timing.captureDeadline && took < .seconds(2), "\(took)")
    }

    // A Dock tile's look takes a picture only once this moved; with nothing counting, at every look (ADR-0009).
    @Test func theCountedFrameIsTheStreamsWhileItRuns() async throws {
        let used = Locked(ContinuousClock.now)
        var timing = Self.video
        timing.useClock = { used.value }
        scripted.start = .draws(1)
        scripted.capture = .draws(1)
        let stream = stream(timing: timing)
        #expect(stream.countedFrame() == nil)

        #expect(await stream.state().undrawn == nil)
        let counted = try #require(stream.countedFrame())
        #expect(counted == stream.frames.latest?.frame)

        used.withLock { $0 += .milliseconds(500) }
        try await eventually { scripted.streams.first?.stops == 1 }
        #expect(stream.countedFrame() == nil)
    }

    // A Dock tile's look cancelled at a pause: the next read tries at once, not after the pause that follows a failure.
    @Test func aCancelledThumbnailLeavesTheNextReadToTry() async throws {
        let stream = stream(timing: DisplayStream.Timing(captureDeadline: .seconds(10), retryEvery: .seconds(30)))
        let thumbnail = Task { try await stream.thumbnail(maxPixelSize: 64) }
        try await eventually { scripted.thumbnails == 1 }

        thumbnail.cancel()
        await #expect(throws: CancellationError.self) { try await thumbnail.value }
        scripted.capture = .draws(1)

        #expect(try await stream.thumbnail(maxPixelSize: 64).width == 2)
        #expect(scripted.thumbnails == 2)
    }

    // Complete, started and idle samples say macOS draws the window, a blank one says it does not, and a suspended
    // one says nothing.
    @Test func samplesSayWhetherMacOSDrawsTheWindow() async throws {
        let frames = FrameCounter(width: 2, height: 2, epoch: Self.epoch)
        frames.configured(stream: Self.epoch)
        let watch = DrawWatch(
            machine: "dev", readings: { HostDisplays.Readings(displaysAsleep: false, isOnConsole: true) },
            drawnWithin: .seconds(2))

        frames.receive(try ScriptedFrames.sample(.suspended))
        #expect(frames.drawnAt == nil && frames.blankAt == nil)
        frames.receive(try ScriptedFrames.sample(.complete, byte: 1))
        let drawn = try #require(frames.drawnAt)
        #expect(frames.streamDrawnAt == drawn)
        #expect(watch.isDrawn(drawnAt: frames.drawnAt, blankAt: frames.blankAt, at: .now))
        frames.receive(try ScriptedFrames.sample(.complete, byte: 2))
        #expect(frames.shown().frame.number == 1)

        try await Task.sleep(for: .milliseconds(5))
        frames.receive(try ScriptedFrames.sample(.idle))
        #expect(try #require(frames.drawnAt) > drawn)
        #expect(frames.shown().frame.number == 1)

        try await Task.sleep(for: .milliseconds(5))
        frames.receive(try ScriptedFrames.sample(.blank))
        #expect(!watch.isDrawn(drawnAt: frames.drawnAt, blankAt: frames.blankAt, at: .now))

        try await Task.sleep(for: .milliseconds(5))
        frames.receive(try ScriptedFrames.sample(.started, byte: 3))
        #expect(watch.isDrawn(drawnAt: frames.drawnAt, blankAt: frames.blankAt, at: .now))
        #expect(frames.shown().frame.number == 2)
    }
}

// The display's epoch is one size; a sample counts only under the configuration made for it (ADR-0108).
extension DisplayStreamTests {
    // Captures and their freshness wait long enough that only the stream's samples count while a test looks.
    static let streamOnly = DisplayStream.Timing(
        startDeadline: .seconds(10), captureDeadline: .seconds(10), captureInterval: .seconds(10),
        screenshotWait: .seconds(10), drawnWithin: .seconds(30), retryEvery: .milliseconds(400))

    func epochStream() -> DisplayStream {
        stream(timing: Self.streamOnly)
    }

    func eventually(within tries: Int, _ condition: () async -> Bool) async throws {
        for _ in 0..<tries where !(await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }

    // A stream that started and drew its first frame.
    func started(_ stream: DisplayStream) async throws -> ScriptedFrames.Stream {
        scripted.start = .draws(1)
        _ = await stream.state()
        try await eventually(within: 500) { !scripted.streams.isEmpty }
        return try #require(scripted.streams.last)
    }

    // Samples are handed over on the counter's queue; a completed update's handler goes there too.
    func settle(_ frames: FrameCounter) {
        frames.queue.sync {}
    }

    @Test func aResizeStartsAnEpoch() {
        let frames = FrameCounter(width: 2, height: 2, epoch: Self.epoch)

        #expect(frames.endResize(width: 3, height: 2))
        #expect(frames.shown().frame == FrameID(epoch: Self.epoch.next(), number: 1))
        #expect(!frames.endResize(width: 3, height: 2))
        #expect(frames.shown().frame == FrameID(epoch: Self.epoch.next(), number: 1))
        #expect(frames.shown().width == 3)
    }

    // A Linux desktop that applied a mode inside the device's size shows another picture: a frame before the agent's
    // answer is of the epoch before, and the device's own end does not end the guest step (ADR-0136).
    @Test func aGuestModeInsideTheSameSizeStartsAnEpoch() throws {
        let frames = FrameCounter(width: 2, height: 2, epoch: Self.epoch)
        frames.configured(stream: Self.epoch)
        ScriptedFrames.draw(1, into: frames, from: .stream)
        frames.beginGuestStep(within: .seconds(10))
        frames.beginResize()
        frames.endResize(width: 2, height: 2)
        #expect(frames.shown().isResizing, "between two sizes until the agent answers")

        #expect(frames.endGuestStep(answered: true))

        #expect(frames.shown().frame == FrameID(epoch: Self.epoch.next(), number: 1) && !frames.shown().isResizing)
        #expect(frames.shown().width == 2 && frames.latest == nil)
        ScriptedFrames.draw(2, into: frames, from: .stream)
        #expect(frames.latest == nil, "a sample before the stream's update for the new epoch")
        frames.configured(stream: Self.epoch.next())
        ScriptedFrames.draw(3, into: frames, from: .stream)
        let latest = try #require(frames.latest)
        #expect(latest.frame.epoch == Self.epoch.next())
    }

    @Test func aGuestStepWithoutAnAnswerKeepsTheEpoch() {
        let frames = FrameCounter(width: 2, height: 2, epoch: Self.epoch)
        let now = ContinuousClock.now
        frames.beginGuestStep(within: .seconds(10), at: now)
        #expect(frames.shown(at: now + .seconds(9)).isResizing)
        #expect(!frames.shown(at: now + .seconds(10)).isResizing, "no answer holds longer than the host's bound")

        #expect(!frames.endGuestStep(answered: false))
        #expect(frames.shown().frame == FrameID(epoch: Self.epoch, number: 0) && !frames.shown().isResizing)
    }

    // A Mac display's new density at the same pixels ends the reconfiguration and keeps the frames.
    @Test func aDensityOnlyChangeKeepsTheEpoch() {
        let frames = FrameCounter(width: 2, height: 2, epoch: Self.epoch)
        frames.configured(stream: Self.epoch)
        ScriptedFrames.draw(1, into: frames, from: .stream)
        frames.beginResize()

        #expect(!frames.endResize(width: 2, height: 2))
        #expect(frames.shown().frame == FrameID(epoch: Self.epoch, number: 0) && !frames.shown().isResizing)
        #expect(frames.latest != nil)
    }

    @Test func aSampleBeforeTheNewConfigurationIsDropped() throws {
        let frames = FrameCounter(width: 2, height: 2, epoch: Self.epoch)
        frames.configured(stream: Self.epoch)
        ScriptedFrames.draw(1, into: frames, from: .stream)
        let drawn = try #require(frames.drawnAt)
        frames.endResize(width: 3, height: 2)

        ScriptedFrames.draw(2, into: frames, from: .stream)
        ScriptedFrames.draw(3, into: frames, from: .stream, width: 3)

        #expect(frames.latest == nil && frames.shown().frame.number == 1 && frames.drawnAt == drawn)
        frames.configured(stream: Self.epoch.next())
        ScriptedFrames.draw(4, into: frames, from: .stream, width: 3)
        let latest = try #require(frames.latest)
        #expect(latest.image.width == 3 && latest.frame == FrameID(epoch: Self.epoch.next(), number: 1))
        #expect(try #require(frames.drawnAt) > drawn)
    }

    // ScreenCaptureKit does not say that no sample of the configuration before comes after an update's handler.
    @Test func aStreamSampleOfTheSizeBeforeIsDroppedAfterTheUpdate() throws {
        let frames = FrameCounter(width: 2, height: 2, epoch: Self.epoch)
        ScriptedFrames.draw(1, into: frames, from: .stream)
        let drawn = try #require(frames.drawnAt)
        frames.endResize(width: 3, height: 2)
        frames.configured(stream: Self.epoch.next())

        ScriptedFrames.draw(2, into: frames, from: .stream)
        #expect(frames.latest == nil && frames.drawnAt == drawn)
        ScriptedFrames.draw(3, into: frames, from: .stream, width: 3)
        let latest = try #require(frames.latest)
        #expect(latest.image.width == 3 && latest.frame == FrameID(epoch: Self.epoch.next(), number: 1))
    }

    // A stream stopped after a failed update may still hand over samples of a size older than the last one.
    @Test func aStreamCountsOnceItStarted() async throws {
        let stream = epochStream()
        let source = try await started(stream)
        stream.reconfigurationEnded(width: 3, height: 2)
        stream.reconfigurationEnded(width: 4, height: 2)
        source.completeUpdates(inPlace: false)
        try await eventually(within: 500) { source.stops == 1 }

        scripted.start = .drawsAfter(.milliseconds(100), 2)
        _ = await stream.state()
        ScriptedFrames.draw(3, into: stream.frames, from: .stream)
        #expect(stream.frames.latest == nil, "a sample of the stopped stream")

        try await eventually(within: 500) {
            settle(stream.frames)
            ScriptedFrames.draw(4, into: stream.frames, from: .stream, width: 4)
            return stream.frames.latest?.image.width == 4
        }
        #expect(scripted.streams.count == 2)
    }

    @Test func aCaptureOfAnEndedEpochIsDropped() throws {
        let frames = FrameCounter(width: 2, height: 2, epoch: Self.epoch)
        frames.endResize(width: 3, height: 2)

        ScriptedFrames.draw(1, into: frames, from: .capture(Self.epoch))
        #expect(frames.latest == nil && frames.drawnAt == nil)

        ScriptedFrames.draw(2, into: frames, from: .capture(Self.epoch.next()), width: 3)
        #expect(try #require(frames.latest).frame.epoch == Self.epoch.next())
    }

    // A screenshot right after a resize, while the stream runs, waits for the first sample of the new size instead of
    // failing or showing the old one.
    @Test func aScreenshotRightAfterAResizeWaitsForTheNewSize() async throws {
        let stream = epochStream()
        let source = try await started(stream)
        stream.reconfigurationEnded(width: 3, height: 2)
        #expect(source.updates == 1)

        let screenshot = Task { try await stream.latest() }
        try await Task.sleep(for: .milliseconds(50))
        ScriptedFrames.draw(5, into: stream.frames, from: .stream)
        #expect(stream.frames.latest == nil, "a sample of the configuration before")
        source.completeUpdates()
        settle(stream.frames)
        ScriptedFrames.draw(6, into: stream.frames, from: .stream, width: 3)

        let shot = try await screenshot.value
        #expect(shot.image.width == 3 && shot.frame == FrameID(epoch: Self.epoch.next(), number: 1))
        #expect(scripted.captures == 0)
    }

    // The stream's samples only, and a screenshot's wait of 200 ms.
    static let shortWait = DisplayStream.Timing(
        startDeadline: .seconds(10), captureDeadline: .seconds(10), captureInterval: .seconds(10),
        screenshotWait: .milliseconds(200), drawnWithin: .seconds(30), retryEvery: .milliseconds(400))

    @Test func aChangeWithNoEndWithinTheWaitGivesTheEpochItHasNotLeft() async throws {
        let stream = stream(timing: Self.shortWait)
        _ = try await started(stream)
        stream.reconfigurationBegan()

        let asked = ContinuousClock.now
        let shot = try await stream.latest()

        #expect(ContinuousClock.now - asked >= Self.shortWait.screenshotWait)
        #expect(shot.frame.epoch == Self.epoch && shot.image.width == 2)
    }

    @Test func noFrameOfTheNewSizeWithinTheWaitFails() async throws {
        let stream = stream(timing: Self.shortWait)
        _ = try await started(stream)
        stream.reconfigurationEnded(width: 3, height: 2)

        await #expect {
            _ = try await stream.latest()
        } throws: { error in
            guard case .displayNotDrawn(let reason) = error as? ServiceError else { return false }
            return reason.hasPrefix("No frame of dev's display at its size came within")
        }
    }

    // Once the stream has not drawn for a capture's interval, a capture made for the new size serves.
    @Test func aCaptureServesWhileTheUpdateHasNotCompleted() async throws {
        let stream = stream(timing: Self.patient)
        _ = try await started(stream)
        stream.reconfigurationEnded(width: 3, height: 2)
        scripted.capture = .draws(7)

        let shot = try await stream.latest()

        #expect(shot.frame == FrameID(epoch: Self.epoch.next(), number: 1))
        #expect(scripted.captures >= 1)
    }

    @Test func aStreamStartedAcrossAResizeIsReconfigured() async throws {
        let stream = epochStream()
        scripted.start = .drawsAfter(.milliseconds(200), 1)
        let look = Task { await stream.state() }
        defer { look.cancel() }
        try await Task.sleep(for: .milliseconds(50))
        stream.reconfigurationEnded(width: 3, height: 2)

        try await eventually(within: 500) { scripted.streams.first?.updates == 1 }
        #expect(stream.frames.latest == nil, "its first sample was of the size before")
    }

    @Test func aFailedUpdateStopsTheStream() async throws {
        let stream = epochStream()
        let source = try await started(stream)
        stream.reconfigurationEnded(width: 3, height: 2)

        source.completeUpdates(inPlace: false)

        try await eventually(within: 500) { source.stops == 1 }
        _ = await stream.state()
        try await eventually(within: 500) { scripted.streams.count == 2 }
    }

    @Test func aReconfigurationRefusesFramesUntilItEnds() async throws {
        let stream = epochStream()
        _ = try await started(stream)

        stream.reconfigurationBegan()
        #expect(await stream.state().shown.isResizing)
        stream.reconfigurationEnded(width: 2, height: 2)
        var shown = await stream.state().shown
        #expect(!shown.isResizing && shown.frame.epoch == Self.epoch)

        stream.reconfigurationBegan()
        stream.reconfigurationEnded(width: 3, height: 2)
        shown = await stream.state().shown
        #expect(!shown.isResizing && shown.frame.epoch == Self.epoch.next() && shown.width == 3)
    }

    @Test func aReconfigurationWithNoEndEndsAfterFiveSeconds() {
        let frames = FrameCounter(width: 2, height: 2, epoch: Self.epoch)
        let began = ContinuousClock.now
        frames.beginResize(at: began)

        #expect(frames.shown(at: began + .milliseconds(4999)).isResizing)
        #expect(!frames.shown(at: began + .seconds(5)).isResizing)
        #expect(frames.shown(at: began + .seconds(5)).frame.epoch == Self.epoch)
    }
}

@MainActor
@Suite struct DrawWatchTests {
    @Test func aCaptureGoesAgainOnlyAfterItsPauseOrAWake() {
        let watch = DrawWatch(
            machine: "dev", readings: { HostDisplays.Readings(displaysAsleep: false, isOnConsole: true, load: 2.5) },
            drawnWithin: .seconds(2), retryEvery: .seconds(5))
        let start = ContinuousClock.now

        #expect(watch.mayTry(at: start))
        watch.failed(at: start)
        #expect(!watch.mayTry(at: start + .seconds(4)))
        #expect(watch.mayTry(at: start + .seconds(5)))
        watch.wake()
        #expect(watch.mayTry(at: start + .seconds(1)))

        #expect(!watch.isDrawn(drawnAt: nil, blankAt: nil, at: start + .seconds(9)))
        #expect(watch.reason(at: start + .seconds(9)).hasPrefix("macOS drew no frame of dev's window for 9 seconds"))
        #expect(watch.isDrawn(drawnAt: start + .seconds(9), blankAt: nil, at: start + .seconds(10)))
        #expect(!watch.isDrawn(drawnAt: start + .seconds(9), blankAt: start + .seconds(10), at: start + .seconds(10)))
    }
}

@Suite struct HostDisplaysTests {
    @Test func namesWhatMacOSTells() {
        let asleep = HostDisplays.whyUndrawn(
            "dev", for: .seconds(12), readings: HostDisplays.Readings(displaysAsleep: true, isOnConsole: true, load: 3))
        #expect(asleep.hasPrefix("macOS drew no frame of dev's window for 12 seconds: the Mac's displays are asleep."))
        #expect(asleep.hasSuffix("the guest, its agent and exec keep working."))

        let away = HostDisplays.whyUndrawn(
            "dev", for: .seconds(3), readings: HostDisplays.Readings(displaysAsleep: false, isOnConsole: false))
        #expect(away.contains(": another user's session is on the Mac's screen."))

        let neither = HostDisplays.whyUndrawn(
            "dev", for: .seconds(3),
            readings: HostDisplays.Readings(displaysAsleep: false, isOnConsole: true, load: 41.26))
        #expect(
            neither.contains(
                ": the Mac's screen may be locked, which macOS does not tell apps, or the Mac may be too busy to draw "
                    + "(load 41.3)."))
    }
}

@Suite struct VirtualizationDiskWritesTests {
    @Test func aChangeOfAnImagesSizeOrTimeCountsAndNothingElse() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-disk-writes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = folder.appending(path: "disk.img")
        let other = folder.appending(path: "nvram.bin")
        try Data(count: 16).write(to: disk)
        try Data(count: 16).write(to: other)
        var changes = DiskImageChanges(files: [disk])
        let start = ContinuousClock.now

        #expect(changes.read(at: start) == 0)
        try Data(count: 32).write(to: other)
        #expect(changes.read(at: start + .seconds(1)) == 0)

        let handle = try FileHandle(forWritingTo: disk)
        try handle.seek(toOffset: 4)
        try handle.write(contentsOf: Data([1]))
        try handle.close()
        try FileManager.default.setAttributes(
            [.modificationDate: Date.now.addingTimeInterval(5)], ofItemAtPath: disk.path)
        #expect(changes.read(at: start + .milliseconds(1500)) == 0, "at most one look a second")
        #expect(changes.read(at: start + .seconds(2)) == 1)
        #expect(changes.read(at: start + .seconds(3)) == 1)

        try Data(count: 64).write(to: disk)
        #expect(changes.read(at: start + .seconds(4)) == 2)
    }
}
