import Foundation

// A download's time left and stall, from the bytes received over the last 30 seconds of the welcome's clock. A time
// shows only after 10 seconds of data and not while the rate swings by more than half: the HIG asks for an accurate
// estimate or none (ADR-0236).
public struct DownloadPace: Hashable, Sendable {
    static let window = Duration.seconds(30)
    static let leastData = Duration.seconds(10)
    static let stall = Duration.seconds(30)

    private struct Sample: Hashable, Sendable {
        var at: Duration
        var received: UInt64
    }

    private var samples: [Sample] = []
    private var lastChange: Duration?
    // Bytes a second over the window, and whether it held within half of the previous reading.
    private var rate: Double?
    private var isSteady = false

    public init() {}

    public mutating func record(received: UInt64, at now: Duration) {
        if received != samples.last?.received {
            lastChange = now
        }
        samples.append(Sample(at: now, received: received))
        samples.removeAll { now - $0.at > Self.window }
        guard let first = samples.first, now - first.at >= Self.leastData, received >= first.received else {
            rate = nil
            isSteady = false
            return
        }
        let current = Double(received - first.received) / Double((now - first.at).components.seconds)
        isSteady = rate.map { abs(current - $0) <= $0 / 2 } ?? false
        rate = current
    }

    public func timeLeft(received: UInt64, total: UInt64?) -> Duration? {
        guard isSteady, let rate, rate > 0, let total, total > received else { return nil }
        return .seconds(Int((Double(total - received) / rate).rounded(.up)))
    }

    // No byte for 30 seconds: the line says it waits for the network.
    public func isStalled(at now: Duration) -> Bool {
        guard let lastChange else { return false }
        return now - lastChange >= Self.stall
    }
}
