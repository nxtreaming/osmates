import Foundation

// A view's bit rate and size, on the worker's clock. It reads congestion from queueing, a round trip past the path's
// unloaded one while both frames are in flight, holds while the screen sends less, and probes up. The increase,
// decrease and hold follow draft-ietf-rmcat-gcc-02 section 5.5; the base comes from frames sent with nothing of the
// view ahead, and a drain makes one when a full window sends none, as BBR's ProbeRTT does (ADR-0174).
public struct ViewRate: Sendable {
    public static let start = 4_000_000.0
    public static let minimum = 500_000.0
    public static let maximum = 8_000_000.0
    public static let evaluation = Duration.milliseconds(500)
    static let window = Duration.seconds(1)
    static let baseWindow = Duration.seconds(10)
    static let drainEvery = Duration.seconds(5)
    static let drainIdle = Duration.seconds(1)
    static let overUse = Duration.milliseconds(50)
    static let standing = Duration.milliseconds(10)
    static let decrease = 0.85
    // Per evaluation: x1.25 and x1.08 a second.
    static let promptGain = 1.118
    static let gain = 1.039
    // A long edge past this goes down to it under 1.5 Mbit/s, and back once 2 Mbit/s held for 5 seconds.
    public static let scaledEdge = 1280
    static let scaleBelow = 1_500_000.0
    static let fullAbove = 2_000_000.0
    static let fullAfter = Duration.seconds(5)

    public enum Verdict: Hashable, Sendable {
        case overUse, hold, increase
    }

    struct Frame: Hashable, Sendable {
        var at: Duration
        var bytes: Int
    }

    struct Sample: Hashable, Sendable {
        var at: Duration
        var bytes: Int
        var roundTrip: Duration
        var isDrains: Bool
    }

    // The frame interval the encoder's timeline advances by.
    public let interval: Duration
    public private(set) var target = start
    public private(set) var isScaled = false
    public private(set) var isDraining = false
    public private(set) var lastVerdict: Verdict?

    private var frames: [Frame] = []
    private var samples: [Sample] = []
    private var base: [Sample] = []
    private var holdsNext = false
    private var lastDrain: Duration?
    private var drainIdleSince: Duration?
    private var atFullRateSince: Duration?
    // Time with both reservations held, and time outside drains, in the last two half-seconds.
    private var full: [Duration] = [.zero, .zero]
    private var outside: [Duration] = [.zero, .zero]
    private var held = 0
    private var lastChange: Duration

    public init(interval: Duration = .milliseconds(33), at now: Duration = .zero) {
        self.interval = interval
        lastChange = now
    }

    // MARK: - What happened

    // The encoder made a frame; key frames are left out of what it makes at the full frame rate.
    public mutating func encoded(bytes: Int, isKeyFrame: Bool, at now: Duration) {
        guard !isKeyFrame else { return }
        frames.append(Frame(at: now, bytes: bytes))
    }

    // The frames in flight changed: pending in the encoder or sent and not yet acknowledged.
    public mutating func inFlight(_ count: Int, at now: Duration) {
        account(until: now)
        held = count
        if isDraining {
            drainIdleSince = count == 0 ? (drainIdleSince ?? now) : nil
        }
    }

    // A frame acknowledged as admitted by the viewer's decoder, within the 1-second rule: its bytes and round trip,
    // whether nothing of the view was ahead of it when it was sent, and whether it was the drain's own.
    public mutating func acknowledged(
        bytes: Int, roundTrip: Duration, wasLone: Bool, isKeyFrame: Bool, isDrains: Bool, at now: Duration
    ) {
        samples.append(Sample(at: now, bytes: bytes, roundTrip: roundTrip, isDrains: isDrains))
        if wasLone, !isKeyFrame {
            base.append(Sample(at: now, bytes: bytes, roundTrip: roundTrip, isDrains: isDrains))
        }
        if isDrains { endDrain(at: now) }
    }

    // The drain's frame gave no sample: dropped, or past 1 second.
    public mutating func drainFrameLost(at now: Duration) {
        if isDraining { endDrain(at: now) }
    }

    // MARK: - Every 500 ms

    @discardableResult
    public mutating func evaluate(at now: Duration) -> Verdict {
        account(until: now)
        trim(at: now)
        if isDraining, let idle = drainIdleSince, now - idle >= Self.drainIdle {
            endDrain(at: now)
        }
        let span = outside.reduce(.zero, +)
        let fullShare = span > .zero ? full.reduce(.zero, +) / span : 0
        let promptly = (full.reduce(.zero, +) / Self.window) < 0.25
        let queue = queueing()
        let verdict: Verdict
        if holdsNext {
            holdsNext = false
            verdict = .hold
        } else if samples.isEmpty || base.isEmpty || isDraining {
            verdict = .hold
        } else if samples.count >= 3, fullShare >= 0.75, let queue, queue > Self.overUse {
            let rate = Double(samples.reduce(0) { $0 + $1.bytes }) * 8 / (Self.window / .seconds(1))
            target = min(target, max(Self.minimum, Self.decrease * rate))
            holdsNext = true
            verdict = .overUse
        } else if fullShare >= 0.75, let queue, queue >= Self.standing {
            verdict = .hold
        } else {
            let prompt = (queue ?? .zero) < Self.standing && promptly
            let grown = target * (prompt ? Self.promptGain : Self.gain)
            target = min(Self.maximum, max(target, min(grown, 1.5 * fullRate())))
            verdict = .increase
        }
        startDrainIfNeeded(at: now, fullShare: fullShare)
        rotate(at: now)
        resize(at: now)
        lastVerdict = verdict
        return verdict
    }

    // MARK: - Pieces

    // The smallest base round trip, scaled up to the sample's bytes: never below the sample's own unloaded one.
    func unloaded(_ sample: Sample) -> Duration? {
        base.map { $0.roundTrip * max(1, Double(sample.bytes) / Double(max($0.bytes, 1))) }.min()
    }

    // The median of the second's round trips less their unloaded ones, the drain's own frame left out.
    func queueing() -> Duration? {
        let queued = samples.filter { !$0.isDrains }.compactMap { sample in
            unloaded(sample).map { sample.roundTrip - $0 }
        }
        return Self.median(queued)
    }

    // What the encoder makes a second at the full frame rate: its frames' mean bytes once each interval.
    func fullRate() -> Double {
        guard !frames.isEmpty else { return 0 }
        let mean = Double(frames.reduce(0) { $0 + $1.bytes }) / Double(frames.count)
        return mean * 8 / (interval / .seconds(1))
    }

    private mutating func startDrainIfNeeded(at now: Duration, fullShare: Double) {
        guard !isDraining, !samples.isEmpty, lastDrain.map({ now - $0 >= Self.drainEvery }) ?? true else { return }
        let sizes = samples.map { Double($0.bytes) }.sorted()
        let median = sizes[sizes.count / 2]
        let stale = fullShare >= 0.75 && !base.isEmpty && base.allSatisfy { Double($0.bytes) > 2 * median }
        guard base.isEmpty || stale else { return }
        isDraining = true
        lastDrain = now
        drainIdleSince = held == 0 ? now : nil
    }

    private mutating func endDrain(at now: Duration) {
        account(until: now)
        isDraining = false
        drainIdleSince = nil
    }

    private mutating func account(until now: Duration) {
        let elapsed = now - lastChange
        guard elapsed > .zero else { return }
        if !isDraining {
            outside[1] += elapsed
            if held >= 2 { full[1] += elapsed }
        }
        lastChange = now
    }

    private mutating func rotate(at now: Duration) {
        full = [full[1], .zero]
        outside = [outside[1], .zero]
        lastChange = now
    }

    private mutating func trim(at now: Duration) {
        frames.removeAll { now - $0.at > Self.window }
        samples.removeAll { now - $0.at > Self.window }
        base.removeAll { now - $0.at > Self.baseWindow }
    }

    private mutating func resize(at now: Duration) {
        if target >= Self.fullAbove {
            atFullRateSince = atFullRateSince ?? now
        } else {
            atFullRateSince = nil
        }
        if !isScaled, target < Self.scaleBelow {
            isScaled = true
        } else if isScaled, let since = atFullRateSince, now - since >= Self.fullAfter {
            isScaled = false
        }
    }

    // The size a stream of `full` encodes at: its own, or a 1280-pixel long edge with its aspect and even sides.
    public func encodedSize(of full: (width: Int, height: Int)) -> (width: Int, height: Int) {
        let edge = max(full.width, full.height)
        guard isScaled, edge > Self.scaledEdge else { return full }
        let scale = Double(Self.scaledEdge) / Double(edge)
        let even = { (side: Int) in max(2, Int((Double(side) * scale / 2).rounded(.down)) * 2) }
        return (even(full.width), even(full.height))
    }

    static func median(_ values: [Duration]) -> Duration? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}
