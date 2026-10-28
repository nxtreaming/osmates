import Foundation

// The guest's bus and the Mac's output and input devices run on three clocks (ADR-0099 point 3). Both directions keep
// the Mac-side ring near its target with a PI loop on its smoothed level, in frames of 48 kHz per 1 ms packet.
struct RingLevelLoop {
    static let nominal = 48.0
    static let range = 47.0...49.0
    // 10 ms of 48 kHz.
    static let target = 480.0
    private static let gain = 0.004
    private static let integralGain = 0.00004
    private static let smoothing = 0.05

    // +1 when the rate rises with the level, as for a ring the loop drains; -1 for one it fills.
    private let sign: Double
    private var level: Double?
    private var integral = 0.0

    init(drains: Bool) {
        sign = drains ? 1 : -1
    }

    // One packet's rate for the ring's level now.
    mutating func rate(level now: Int) -> Double {
        let smoothed = level.map { $0 + Self.smoothing * (Double(now) - $0) } ?? Double(now)
        level = smoothed
        let error = sign * (smoothed - Self.target)
        integral += error
        let rate = Self.nominal + Self.gain * error + Self.integralGain * integral
        return min(max(rate, Self.range.lowerBound), Self.range.upperBound)
    }
}

// The speaker's explicit feedback: frames a packet in Q16.16, as Windows, macOS and Linux read a high-speed one, from
// the level of the Mac-side ring the guest fills. Without a paced output, the nominal 48.0 (0x00300000).
struct FeedbackRate {
    static let nominal: UInt32 = 48 << 16
    private var loop = RingLevelLoop(drains: false)

    mutating func value(level: Int?) -> UInt32 {
        guard let level else { return Self.nominal }
        return UInt32((loop.rate(level: level) * 65536).rounded())
    }
}

// The microphone's packets: 47, 48 or 49 frames each, so that the guest takes what the Mac's input gives.
struct InputPacketSizer {
    private var loop = RingLevelLoop(drains: true)
    private var fraction = 0.0

    // Without a paced input, 48.
    mutating func frames(level: Int?) -> Int {
        guard let level else { return Int(RingLevelLoop.nominal) }
        fraction += loop.rate(level: level)
        let frames = Int(fraction)
        fraction -= Double(frames)
        return min(max(frames, 47), 49)
    }
}

// When the Mac plays a machine's sound: from the guest's first sound, at most one start a second, until 30 seconds of
// silence or 2 seconds without packets. Times are the host's, so a held guest's output stops too.
struct OutputGate {
    static let restartSpacing = Duration.seconds(1)
    static let silence = Duration.seconds(30)
    static let idle = Duration.seconds(2)

    private(set) var isOpen = false
    private var lastStart: Duration?
    private var lastPacket: Duration?
    private var lastSound: Duration?

    // A packet from the guest; true when the Mac's output is to start now.
    mutating func packet(isSilent: Bool, canOpen: Bool, at now: Duration) -> Bool {
        lastPacket = now
        if !isSilent { lastSound = now }
        guard canOpen, !isOpen, !isSilent else { return false }
        if let lastStart, now - lastStart < Self.restartSpacing { return false }
        isOpen = true
        lastStart = now
        return true
    }

    // True when the Mac's output is to stop now.
    mutating func check(at now: Duration) -> Bool {
        guard isOpen else { return false }
        let idle = lastPacket.map { now - $0 >= Self.idle } ?? true
        let silent = lastSound.map { now - $0 >= Self.silence } ?? true
        guard idle || silent else { return false }
        isOpen = false
        return true
    }

    // Muted, or the Mac's output failed.
    mutating func close() {
        isOpen = false
    }
}

// The loudest sample of the last second, in tenths of a second.
struct PeakMeter {
    private var buckets: [(tenth: Int64, peak: Int)] = []

    mutating func add(_ peak: Int, at now: Duration) {
        let tenth = Self.tenth(now)
        buckets.removeAll { tenth - $0.tenth >= 10 }
        if let last = buckets.last, last.tenth == tenth {
            buckets[buckets.count - 1].peak = max(last.peak, peak)
        } else {
            buckets.append((tenth, peak))
        }
    }

    // In dBFS; nil for silence.
    func peak(at now: Duration) -> Double? {
        let tenth = Self.tenth(now)
        let peak = buckets.filter { tenth - $0.tenth < 10 }.map(\.peak).max() ?? 0
        return peak == 0 ? nil : 20 * log10(Double(peak) / 32768)
    }

    private static func tenth(_ time: Duration) -> Int64 {
        let (seconds, attoseconds) = time.components
        return seconds * 10 + attoseconds / 100_000_000_000_000_000
    }
}
