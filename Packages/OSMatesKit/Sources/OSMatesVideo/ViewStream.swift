import CoreVideo
import Foundation
import OSMatesDomain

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

// One view's encoding: admission by `ViewLedger`, the rate and size by `ViewRate`, a session of the encoder replaced at
// a new size or when it goes silent, and what goes out written in order through `write` (ADR-0174).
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
    private let outputs: AsyncStream<LowLatencyEncoder.Encoded>.Continuation

    public init(
        canvas: any ViewCanvas, interval: Duration = .milliseconds(33),
        now: @escaping @Sendable () -> Duration = { ContinuousClock.now - ViewStream.started },
        encoder makeEncoder: @escaping MakeEncoder = ViewStream.hardwareEncoder,
        write: @escaping @Sendable (ViewMessage) -> Void, freed: @escaping @Sendable () -> Void = {}
    ) {
        self.canvas = canvas
        self.interval = interval
        self.now = now
        self.makeEncoder = makeEncoder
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
        write(.held(reason))
    }

    public func resumed() {
        guard !ended else { return }
        write(.resumed)
        keyFrameDue = true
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

    // Every 500 ms: the rate's evaluation, a session gone silent, the size the rate asks for.
    public func tick() {
        guard !ended else { return }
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

    public var inFlight: Int { ledger.inFlight }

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

    private func session() -> (any ViewEncoder)? {
        guard let size = encodedSize() else { return nil }
        if let encoder, (encoder.width, encoder.height) == size { return encoder }
        if encoder != nil { replaceSession() }
        let outputs = outputs
        do {
            let settings = ViewEncoderSettings(
                width: size.width, height: size.height, bitRate: rate.target, interval: interval, generation: generation
            )
            let made = try makeEncoder(settings) { encoded in outputs.yield(encoded) }
            encoder = made
            return made
        } catch {
            return nil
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
