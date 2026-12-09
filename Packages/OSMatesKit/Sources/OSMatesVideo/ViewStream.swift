import CoreVideo
import Foundation
import OSMatesDomain
import os

// The machine's canvas as a view's encoder reads it: on the canvas's own queue, so a transfer never reads half a frame.
public protocol ViewCanvas: Sendable {
    // Nil before the canvas holds a frame.
    func withCanvas<Result>(_ body: (CVPixelBuffer) throws -> Result) rethrows -> Result?
}

// The canvas changed: what it shows, in which epoch and display, placed by which mode.
public struct CanvasChange: Hashable, Sendable {
    public var epoch: DisplayEpoch
    public var display: ViewPixels
    public var mode: ViewPixels
    // The canvas's own size, which the stream encodes at most at the encode cap.
    public var size: ViewPixels
    // The first frame of an epoch, after a format or a resume: it goes as a key frame.
    public var startsAnew: Bool

    public init(epoch: DisplayEpoch, display: ViewPixels, mode: ViewPixels, size: ViewPixels, startsAnew: Bool) {
        self.epoch = epoch
        self.display = display
        self.mode = mode
        self.size = size
        self.startsAnew = startsAnew
    }
}

// A view's encoder session, which hands each frame's result to the handler it was made with: `LowLatencyEncoder` on
// this Mac's hardware.
public protocol ViewEncoder: AnyObject, Sendable {
    var width: Int { get }
    var height: Int { get }
    func encode(_ canvas: CVPixelBuffer, reservation: UInt64, keyFrame: Bool) throws(LowLatencyEncoder.Failure)
    func setBitRate(_ bitRate: Double)
    func invalidate()
}

extension LowLatencyEncoder: ViewEncoder {}

// What a view's stream asks its next encoder session for.
public struct ViewEncoderSettings: Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var bitRate: Double
    public var interval: Duration
    public var generation: UInt64
}

// One view's encoding: admission by `ViewLedger`, the rate and size by `ViewRate`, a session of the encoder made off the
// cooperative pool and replaced at a new size or when it goes silent, and what goes out written in order through
// `write` (ADR-0174).
public actor ViewStream {
    public typealias MakeEncoder =
        @Sendable (ViewEncoderSettings, @escaping LowLatencyEncoder.Handler) throws -> any ViewEncoder

    public static let hardwareEncoder: MakeEncoder = { settings, handler in
        try LowLatencyEncoder(
            width: settings.width, height: settings.height, bitRate: settings.bitRate, interval: settings.interval,
            generation: settings.generation, handler: handler)
    }

    // The encode cap: 2880 x 1800.
    public static let maximumPixels = 5_184_000

    // How long a session may take to make before the view is held as `encoderUnavailable`.
    public static let encoderLimit = Duration.seconds(5)

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote-view")
    // Not .global(), which starts nothing while every cooperative thread is busy.
    private static let timers = DispatchQueue(label: "com.osmates.view-encoders", qos: .userInitiated)

    public enum Problem: Error, Hashable, Sendable {
        // An acknowledgment of anything but the oldest frame sent and not yet acknowledged.
        case acknowledgment
        case message
    }

    private let canvas: any ViewCanvas
    private let write: @Sendable (ViewMessage) -> Void
    private let freed: @Sendable () -> Void
    private let now: @Sendable () -> Duration
    private let interval: Duration
    private let makeEncoder: MakeEncoder
    private let encoderLimit: Duration
    private var ledger = ViewLedger()
    private var rate: ViewRate
    private var encoder: (any ViewEncoder)?
    private var generation: UInt64 = 0
    private var change: CanvasChange?
    private var pendingChange = false
    private var keyFrameDue = true
    private var streamDue = true
    // What each pending reservation encodes, until its output.
    private var pending: [UInt64: (reservation: ViewLedger.Reservation, change: CanvasChange, keyFrame: Bool)] = [:]
    private var lastTarget: Double
    private var ended = false
    // The session being made, by attempt, until its thread answers however late: one at a time, so a Mac whose
    // encoder never answers holds one thread a view.
    private var making: UInt64?
    private var attempts: UInt64 = 0
    // No session came, so the view is held as `encoderUnavailable`; after a failure the next try waits for a tick.
    private var encoderHeld = false
    private var waitsForTick = false
    // The source's own hold, which a session that comes doesn't end.
    private var sourceHeld = false
    private let outputs: AsyncStream<LowLatencyEncoder.Encoded>.Continuation

    public init(
        canvas: any ViewCanvas, interval: Duration = .milliseconds(33),
        now: @escaping @Sendable () -> Duration = { ContinuousClock.now - ViewStream.started },
        encoder makeEncoder: @escaping MakeEncoder = ViewStream.hardwareEncoder,
        encoderLimit: Duration = ViewStream.encoderLimit,
        write: @escaping @Sendable (ViewMessage) -> Void, freed: @escaping @Sendable () -> Void = {}
    ) {
        self.canvas = canvas
        self.interval = interval
        self.now = now
        self.makeEncoder = makeEncoder
        self.encoderLimit = encoderLimit
        self.write = write
        self.freed = freed
        rate = ViewRate(interval: interval, at: now())
        lastTarget = rate.target
        // The encoder's callbacks only queue their results, which this one reader takes in order.
        let (stream, continuation) = AsyncStream<LowLatencyEncoder.Encoded>.makeStream()
        outputs = continuation
        Task { [weak self] in
            for await encoded in stream {
                await self?.output(encoded)
            }
        }
    }

    public static let started = ContinuousClock.now

    // MARK: - From the source

    public func canvasChanged(_ change: CanvasChange) {
        guard !ended else { return }
        if change.startsAnew { keyFrameDue = true }
        self.change = change
        pendingChange = true
        encodeIfPossible()
    }

    public func held(_ reason: RemoteViewReason) {
        guard !ended else { return }
        sourceHeld = true
        write(.held(reason))
    }

    public func resumed() {
        guard !ended else { return }
        sourceHeld = false
        write(.resumed)
        keyFrameDue = true
        if encoderHeld {
            write(.held(.encoderUnavailable))
        }
    }

    // MARK: - From the viewer

    public func received(_ message: ViewMessage) throws(Problem) {
        guard !ended else { return }
        switch message {
        case .ack(let sequence, let dropped):
            let acknowledged: ViewLedger.Acknowledged
            do {
                acknowledged = try ledger.acknowledge(sequence, dropped: dropped, at: now())
            } catch {
                throw .acknowledgment
            }
            let sent = acknowledged.sent
            if acknowledged.isSample {
                rate.acknowledged(
                    bytes: sent.bytes, roundTrip: acknowledged.roundTrip, wasLone: sent.wasLone,
                    isKeyFrame: sent.isKeyFrame, isDrains: sent.isDrains, at: now())
            } else if sent.isDrains {
                rate.drainFrameLost(at: now())
            }
            rate.inFlight(ledger.inFlight, at: now())
            freed()
            encodeIfPossible()
        case .keyFrame:
            keyFrameDue = true
            pendingChange = pendingChange || change != nil
            encodeIfPossible()
        case .alive:
            break
        default:
            throw .message
        }
    }

    // Every 500 ms: the rate's evaluation, a session gone silent, the size the rate asks for, a failed session tried
    // again.
    public func tick() {
        guard !ended else { return }
        waitsForTick = false
        rate.evaluate(at: now())
        if ledger.hasSilentSession(at: now()) {
            replaceSession()
        }
        if let encoder, let size = encodedSize(), (size.width, size.height) != (encoder.width, encoder.height) {
            replaceSession()
        }
        if rate.target != lastTarget {
            lastTarget = rate.target
            encoder?.setBitRate(rate.target)
        }
        encodeIfPossible()
    }

    public func end() {
        guard !ended else { return }
        ended = true
        encoder?.invalidate()
        encoder = nil
        ledger.clear()
        outputs.finish()
    }

    // The frames the view takes no more of: those reserved and the change that waits for a session being made, or all
    // of them while the view is held for its encoder, so its source gives the guest no credit it can't use.
    public var inFlight: Int {
        if encoderHeld { return ViewLedger.maximumInFlight }
        return min(ViewLedger.maximumInFlight, ledger.inFlight + (making != nil && pendingChange ? 1 : 0))
    }

    // MARK: - Encoding

    // The canvas fitted into the encode cap with its aspect, then to the rate's size, even sides.
    private func encodedSize() -> (width: Int, height: Int)? {
        guard let change else { return nil }
        let pixels = Double(change.size.count)
        let scale = pixels > Double(Self.maximumPixels) ? (Double(Self.maximumPixels) / pixels).squareRoot() : 1
        let capped = (
            max(2, Int((Double(change.size.width) * scale / 2).rounded(.down)) * 2),
            max(2, Int((Double(change.size.height) * scale / 2).rounded(.down)) * 2)
        )
        return rate.encodedSize(of: capped)
    }

    private func replaceSession() {
        encoder?.invalidate()
        encoder = nil
        generation += 1
        ledger.replaceSession(below: generation)
        pending.removeAll()
        rate.inFlight(ledger.inFlight, at: now())
        keyFrameDue = true
        streamDue = true
        pendingChange = change != nil
    }

    // Nil while the session for the size is being made.
    private func session() -> (any ViewEncoder)? {
        guard let size = encodedSize() else { return nil }
        if let encoder, (encoder.width, encoder.height) == size { return encoder }
        if encoder != nil { replaceSession() }
        makeSession(
            ViewEncoderSettings(
                width: size.width, height: size.height, bitRate: rate.target, interval: interval, generation: generation
            ))
        return nil
    }

    // On a thread of its own: low-latency rate control has VideoToolbox list the Mac's cameras through CoreMediaIO,
    // whose answer a Mac may never send, and a wait on the cooperative pool would hold one of its few threads for good.
    private func makeSession(_ settings: ViewEncoderSettings) {
        guard making == nil, !waitsForTick else { return }
        attempts += 1
        let attempt = attempts
        making = attempt
        let (make, outputs) = (makeEncoder, outputs)
        let thread = Thread { [weak self] in
            let made = Result { try make(settings) { encoded in outputs.yield(encoded) } }
            guard let self else {
                (try? made.get())?.invalidate()
                return
            }
            Task { await self.made(made, settings, attempt: attempt) }
        }
        thread.qualityOfService = .userInitiated
        thread.start()
        let limit = DispatchTimeInterval.nanoseconds(Int(encoderLimit / .nanoseconds(1)))
        Self.timers.asyncAfter(deadline: .now() + limit) { [weak self] in
            guard let self else { return }
            Task { await self.late(attempt) }
        }
    }

    // A session made after its view ended, or for a size or generation gone meanwhile, goes at once.
    private func made(_ made: Result<any ViewEncoder, any Error>, _ settings: ViewEncoderSettings, attempt: UInt64) {
        guard making == attempt else { return }
        making = nil
        switch made {
        case .success(let session):
            guard !ended else {
                session.invalidate()
                return
            }
            guard settings.generation == generation, let size = encodedSize(), size == (settings.width, settings.height)
            else {
                session.invalidate()
                encodeIfPossible()
                return
            }
            encoder = session
            let wasHeld = encoderHeld
            if wasHeld {
                encoderHeld = false
                if !sourceHeld {
                    write(.resumed)
                }
            }
            encodeIfPossible()
            // The source gave no credit while the view was held.
            if wasHeld {
                freed()
            }
        case .failure(let error):
            guard !ended else { return }
            Self.logger.notice("A view's encoder session failed: \(String(describing: error), privacy: .public)")
            waitsForTick = true
            holdForEncoder()
        }
    }

    private func late(_ attempt: UInt64) {
        guard making == attempt, !ended else { return }
        let limit = String(describing: encoderLimit)
        Self.logger.notice("A view's encoder session didn't come within \(limit, privacy: .public)")
        holdForEncoder()
    }

    private func holdForEncoder() {
        guard !encoderHeld else { return }
        encoderHeld = true
        if !sourceHeld {
            write(.held(.encoderUnavailable))
        }
    }

    private func encodeIfPossible() {
        guard pendingChange, let change, let encoder = session(),
            let reservation = ledger.reserve(generation: generation, draining: rate.isDraining, at: now())
        else { return }
        pendingChange = false
        let keyFrame = keyFrameDue
        do {
            let encoded: Void? = try canvas.withCanvas { buffer in
                try encoder.encode(buffer, reservation: reservation.id, keyFrame: keyFrame)
            }
            guard encoded != nil else {
                ledger.release(reservation)
                return
            }
            keyFrameDue = false
            pending[reservation.id] = (reservation, change, keyFrame)
        } catch {
            // A full pool or a refused frame is skipped before anything is sent; the next reservation tries again.
            ledger.release(reservation)
            pendingChange = true
        }
        rate.inFlight(ledger.inFlight, at: now())
    }

    private func output(_ encoded: LowLatencyEncoder.Encoded) {
        guard !ended, let (reservation, change, keyFrame) = pending.removeValue(forKey: encoded.reservation) else {
            return
        }
        switch encoded.result {
        case .failure:
            // Dropped or refused: its reservation goes at once, and the canvas is encoded at the next one.
            ledger.release(reservation)
            pendingChange = true
            keyFrameDue = keyFrameDue || keyFrame
        case .success(let output):
            guard
                let sent = ledger.output(
                    of: reservation, current: generation, bytes: output.data.count, isKeyFrame: output.isKeyFrame,
                    at: now())
            else { return }
            rate.encoded(bytes: output.data.count, isKeyFrame: output.isKeyFrame, at: now())
            if streamDue, let parameterSets = output.parameterSets, let encoder {
                write(
                    .stream(
                        ViewStreamFormat(
                            size: ViewPixels(width: encoder.width, height: encoder.height),
                            parameterSets: parameterSets)))
                streamDue = false
            }
            write(
                .frame(
                    ViewFrame(
                        sequence: sent.sequence, epoch: change.epoch, display: change.display, mode: change.mode,
                        isKeyFrame: output.isKeyFrame, data: output.data)))
        }
        rate.inFlight(ledger.inFlight, at: now())
        freed()
        encodeIfPossible()
    }
}
