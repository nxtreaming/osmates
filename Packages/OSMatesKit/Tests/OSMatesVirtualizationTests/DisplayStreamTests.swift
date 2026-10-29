import AppKit
import CoreMedia
import OSMatesApplication
import OSMatesDomain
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
    }

    private let state = Mutex<(start: Outcome, capture: Outcome, starts: Int, captures: Int)>((.hangs, .hangs, 0, 0))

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

    static func draw(_ byte: UInt8, into frames: FrameCounter, captured: Bool) {
        let pixels = [UInt8](repeating: byte, count: 2 * 2 * 4)
        pixels.withUnsafeBytes { frames.take($0, geometry: (width: 2, height: 2, bytesPerRow: 8)) }
        frames.noteDrawn(captured: captured)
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
                    Self.draw(byte, into: frames, captured: false)
                    return Stream()
                }
            },
            capture: { _, _, frames in
                let outcome = self.state.withLock { state in
                    state.captures += 1
                    return state.capture
                }
                switch outcome {
                case .hangs:
                    try await Task.sleep(for: .seconds(3600))
                case .fails:
                    throw VirtualizationError.captureFailed("no capture")
                case .draws(let byte):
                    Self.draw(byte, into: frames, captured: true)
                }
            },
            thumbnail: { _, _ in
                switch self.capture {
                case .hangs:
                    try await Task.sleep(for: .seconds(3600))
                    throw CancellationError()
                case .fails:
                    throw VirtualizationError.captureFailed("no capture")
                case .draws:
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

    final class Stream: FrameSource {
        func update(_ configuration: SCStreamConfiguration) {}
        func stop() {}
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

    func stream(onScreen: Bool = true, timing: DisplayStream.Timing = Self.timing) -> DisplayStream {
        DisplayStream(
            view: view, width: 2, height: 2, machine: "dev", sources: scripted.sources { onScreen }, timing: timing,
            readings: { HostDisplays.Readings(displaysAsleep: true, isOnConsole: true, load: 1) })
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
        for _ in 0..<100 where !(await condition()) {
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
            stream.frames.noteDrawn(captured: false)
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
        let changed = await stream.wait(for: .changed(since: first.frame), timeout: .seconds(10))

        #expect(changed.isSatisfied)
        #expect(scripted.starts == 0)
        #expect(try await stream.latest().frame == changed.frame)
    }

    // A recording's video of a window not on screen takes a capture an interval of its own, which counts only when its
    // pixels changed, and starts no capture loop (ADR-0101 point 13).
    @Test func aVideoCapturesAWindowNotOnScreenAtItsOwnPace() async throws {
        scripted.capture = .draws(1)
        let stream = stream(onScreen: false, timing: Self.video)
        let first = try #require(await stream.videoFrame(after: nil))
        #expect(await stream.videoFrame(after: first.frame) == nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(scripted.captures == 1, "one capture within the interval, and no loop of captures")
        try await Task.sleep(for: .milliseconds(250))
        #expect(await stream.videoFrame(after: first.frame) == nil, "an unchanged capture")
        #expect(scripted.captures == 2)
        scripted.capture = .draws(2)
        try await Task.sleep(for: .milliseconds(350))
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
            stream.frames.noteDrawn(captured: false)
            _ = await stream.videoFrame(after: nil)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(scripted.captures == captures, "the stream's frames for longer than the video's capture interval")
    }

    // A video's looks keep the stream past the idle time, which stops it once they end.
    @Test func aVideoKeepsTheStream() async throws {
        scripted.start = .draws(1)
        scripted.capture = .draws(1)
        let stream = stream(timing: Self.video)
        _ = await stream.videoFrame(after: nil)
        try await eventually { scripted.starts == 1 }
        for _ in 0..<20 {
            _ = await stream.videoFrame(after: nil)
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(scripted.starts == 1, "kept for 800 ms, past an idle time of 300")
        try await Task.sleep(for: .milliseconds(500))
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

    // Complete, started and idle samples say macOS draws the window, a blank one says it does not, and a suspended
    // one says nothing.
    @Test func samplesSayWhetherMacOSDrawsTheWindow() async throws {
        let frames = FrameCounter()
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
        #expect(frames.count == 1)

        try await Task.sleep(for: .milliseconds(5))
        frames.receive(try ScriptedFrames.sample(.idle))
        #expect(try #require(frames.drawnAt) > drawn)
        #expect(frames.count == 1)

        try await Task.sleep(for: .milliseconds(5))
        frames.receive(try ScriptedFrames.sample(.blank))
        #expect(!watch.isDrawn(drawnAt: frames.drawnAt, blankAt: frames.blankAt, at: .now))

        try await Task.sleep(for: .milliseconds(5))
        frames.receive(try ScriptedFrames.sample(.started, byte: 3))
        #expect(watch.isDrawn(drawnAt: frames.drawnAt, blankAt: frames.blankAt, at: .now))
        #expect(frames.count == 2)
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
