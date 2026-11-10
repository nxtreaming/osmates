import CoreGraphics
import Foundation

// An image a sample brought, read only while the capture keeps it.
public protocol CaptureImage {
    var size: Size { get }
    // The rects' pixels, 4:2:0 rows packed, each rect inside the image with even edges; nil when the image can't be
    // read.
    func pixels(of rects: [Rect]) -> [Data]?
}

public enum SampleStatus: Sendable {
    case complete, idle, blank, suspended, started, stopped
}

// What a sample of the stream says about its image.
public struct Sample<Image: CaptureImage> {
    public var status: SampleStatus
    public var image: Image?
    // In pixels; nil when the sample names none.
    public var dirtyRects: [CGRect]?
    // Where the content lies in the image, in its points, and the points' pixels; nil when the sample doesn't say.
    public var contentRect: CGRect?
    public var scaleFactor: Double?

    public init(
        status: SampleStatus, image: Image? = nil, dirtyRects: [CGRect]? = nil, contentRect: CGRect? = nil,
        scaleFactor: Double? = nil
    ) {
        self.status = status
        self.image = image
        self.dirtyRects = dirtyRects
        self.contentRect = contentRect
        self.scaleFactor = scaleFactor
    }

    // The content covers the image: a stream whose display changed shape puts it in bars instead.
    func fills(_ size: Size) -> Bool {
        guard let contentRect, let scaleFactor, scaleFactor > 0 else { return true }
        let pixels = CGRect(
            x: contentRect.minX * scaleFactor, y: contentRect.minY * scaleFactor,
            width: contentRect.width * scaleFactor, height: contentRect.height * scaleFactor)
        return pixels.minX <= 1 && pixels.minY <= 1 && pixels.maxX >= Double(size.width) - 2
            && pixels.maxY >= Double(size.height) - 2
    }
}

public enum CaptureEnd: Int32, Sendable {
    // The worker closed the connection.
    case closed = 0
    case failed = 1
}

// What the capture needs of the system: the connection, the stream, the display and a timer.
public protocol CaptureHost: AnyObject {
    // Whole messages, in order.
    func send(_ message: Data)
    // The stream's output size; the answer comes as `updated(generation:succeeded:)`.
    func update(to size: Size, generation: Int)
    // The stream started at the size, stopped first if it ran; the answer comes as `restarted(generation:succeeded:)`.
    func restart(at size: Size, generation: Int)
    func wake(after delay: Duration)
    func finish(_ end: CaptureEnd)
    // The display's mode in pixels.
    func displayMode() -> Size?
    func isLocked() -> Bool
}

// The capture's rules, driven on one queue by the stream's samples, the display's reconfigurations and the worker's
// credits (ADR-0174 point 6):
// - Complete adds its dirty rects to the pending grid and is kept, sent or not, until a newer one replaces it; Started
//   marks every cell; Idle adds nothing; Blank and Suspended hold the view; Stopped ends the capture.
// - A frame goes only against a credit, at most one an interval, when something changed or a full request waits,
//   read from the kept image.
// - A display reconfiguration stops the frames and drops what was pending; at its end the stream takes the new mode
//   fitted into `maximumPixels`, then `format` goes at once and the next frame is full. A sample of another size, or
//   whose content doesn't fill it, is retired.
// - Leaving held, `format` goes again at the same size and the next frame is full.
public final class Capturer<Image: CaptureImage> {
    private unowned let host: any CaptureHost
    private let maximumPixels: Int
    public private(set) var pacer: Pacer
    public private(set) var configured: Size?
    public private(set) var mode: Size?
    public private(set) var held: Held?
    private var grid: Grid?
    private var kept: Image?
    // From a reconfiguration's start until the stream runs at the new size, or while the mode can't be sent.
    private var resizing = false
    private var resize: (generation: Int, size: Size, mode: Size)?
    private var generation = 0
    private var waking = false
    private var ended = false

    public init(host: any CaptureHost, maximumPixels: Int, pacer: Pacer) {
        self.host = host
        self.maximumPixels = maximumPixels
        self.pacer = pacer
    }

    public var isEnded: Bool { ended }

    // Starts the stream at the display's mode fitted into `maximumPixels`.
    public func start() {
        guard !ended else { return }
        resizeToDisplay()
    }

    public func take(_ message: WorkerMessage, at now: ContinuousClock.Instant) {
        guard !ended else { return }
        guard pacer.take(message) else {
            ended = true
            return host.finish(.failed)
        }
        send(at: now)
    }

    public func take(_ sample: Sample<Image>, at now: ContinuousClock.Instant) {
        guard !ended, !resizing, let configured else { return }
        switch sample.status {
        case .idle:
            return
        case .blank:
            hold(host.isLocked() ? .locked : .displayAsleep)
        case .suspended:
            hold(host.isLocked() ? .locked : .captureSuspended)
        case .stopped:
            fail(.captureFailed)
        case .complete, .started:
            guard let image = sample.image, image.size == configured, sample.fills(configured) else {
                return retired()
            }
            if held != nil {
                sendFormat()
            } else if sample.status == .started {
                grid?.markAll()
            } else if let dirtyRects = sample.dirtyRects {
                mark(dirtyRects)
            } else {
                grid?.markAll()
            }
            kept = image
            send(at: now)
        }
    }

    // The stream's own end: the person took the permission back, or macOS stopped it.
    public func stopped(userDeclined: Bool) {
        fail(userDeclined ? .screenRecordingNotAllowed : .captureFailed)
    }

    public func workerClosed() {
        guard !ended else { return }
        ended = true
        host.finish(.closed)
    }

    public func failed() {
        fail(.captureFailed)
    }

    public func wake(at now: ContinuousClock.Instant) {
        waking = false
        send(at: now)
    }

    public func reconfigurationBegan() {
        guard !ended else { return }
        resizing = true
        grid?.clear()
    }

    public func reconfigurationEnded() {
        guard !ended else { return }
        resizeToDisplay()
    }

    public func updated(generation: Int, succeeded: Bool) {
        guard !ended, let resize, resize.generation == generation else { return }
        if succeeded {
            apply(size: resize.size, mode: resize.mode)
        } else {
            host.restart(at: resize.size, generation: generation)
        }
    }

    public func restarted(generation: Int, succeeded: Bool) {
        guard !ended, let resize, resize.generation == generation else { return }
        if succeeded {
            apply(size: resize.size, mode: resize.mode)
        } else {
            fail(.captureFailed)
        }
    }

    // MARK: - Rules

    private func resizeToDisplay() {
        resizing = true
        guard let mode = host.displayMode() else { return fail(.captureFailed) }
        guard let size = mode.fitted(into: maximumPixels) else {
            resize = nil
            return hold(.unsupportedFormat)
        }
        generation += 1
        resize = (generation, size, mode)
        if configured == nil {
            host.restart(at: size, generation: generation)
        } else if size == configured, mode == self.mode {
            apply(size: size, mode: mode)
        } else {
            host.update(to: size, generation: generation)
        }
    }

    // A sample of the old size still on its way, or the display changed with no reconfiguration said.
    private func retired() {
        guard let mode = host.displayMode(), mode != self.mode else { return }
        resizeToDisplay()
    }

    private func apply(size: Size, mode: Size) {
        configured = size
        self.mode = mode
        grid = Grid(size)
        kept = nil
        resize = nil
        resizing = false
        if held == nil {
            sendFormat()
        }
    }

    private func sendFormat() {
        guard let configured, let mode else { return }
        host.send(Wire.formatMessage(size: configured, mode: mode))
        held = nil
        grid?.markAll()
        pacer.needFull()
    }

    // Pixels, the header says, without saying whether the display's or the image's: a fitted stream marks both.
    private func mark(_ dirtyRects: [CGRect]) {
        guard let configured, let mode else { return }
        let scale = Double(configured.width) / Double(mode.width)
        for rect in dirtyRects where !rect.isNull && !rect.isInfinite {
            mark(rect)
            if configured != mode {
                mark(
                    CGRect(
                        x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale,
                        height: rect.height * scale))
            }
        }
    }

    private func mark(_ rect: CGRect) {
        let left = Int(rect.minX.rounded(.down))
        let top = Int(rect.minY.rounded(.down))
        grid?.mark(
            x: left, y: top, width: Int(rect.maxX.rounded(.up)) - left, height: Int(rect.maxY.rounded(.up)) - top)
    }

    private func hold(_ reason: Held) {
        guard held != reason else { return }
        held = reason
        host.send(Wire.heldMessage(reason))
    }

    private func fail(_ reason: Held) {
        guard !ended else { return }
        ended = true
        host.send(Wire.heldMessage(reason))
        host.finish(.failed)
    }

    private func send(at now: ContinuousClock.Instant) {
        guard !ended, !resizing, held == nil, let configured, var grid, let kept, kept.size == configured,
            let wait = pacer.wait(at: now), pacer.wantsFull || !grid.isEmpty
        else { return }
        if wait > .zero {
            if !waking {
                waking = true
                host.wake(after: wait)
            }
            return
        }
        let (isFull, token) = pacer.next
        let rects = isFull ? Grid.bands(configured) : grid.rects()
        guard let pixels = kept.pixels(of: rects), pixels.count == rects.count else { return fail(.captureFailed) }
        var message = Data(capacity: rects.reduce(17) { $0 + 13 + $1.bytes })
        for (rect, bytes) in zip(rects, pixels) {
            message.append(Wire.rectHeader(rect, bytes: bytes.count))
            message.append(bytes)
        }
        let sequence = pacer.sent(isFull: isFull, at: now)
        message.append(Wire.endMessage(sequence: sequence, isFull: isFull, token: token))
        grid.clear()
        self.grid = grid
        host.send(message)
    }
}
