// Credits, full requests and the interval: what lets the capture send its next frame, and what that frame says.
public struct Pacer: Hashable, Sendable {
    public let interval: Duration
    public private(set) var credits: Int
    // The newest full request read, and whether a frame answered it yet.
    public private(set) var newestFull: UInt64
    public private(set) var wantsFull: Bool
    private var sequence: UInt64 = 0
    private var lastSent: ContinuousClock.Instant?

    // A capture started on a connection the agent held: the credits and the newest full request it read meanwhile.
    public init(interval: Duration, credits: Int = 0, newestFull: UInt64 = 0) {
        self.interval = interval
        self.credits = credits
        self.newestFull = newestFull
        wantsFull = false
    }

    // False when the worker gives more than 2 credits out at once, or a token goes back.
    public mutating func take(_ message: WorkerMessage) -> Bool {
        switch message {
        case .want(let count):
            credits += count
            return credits <= Wire.maximumCredits
        case .full(let token):
            guard token > newestFull else { return false }
            newestFull = token
            wantsFull = true
            return true
        }
    }

    // Leaving held, a new format: the next frame is full.
    public mutating func needFull() {
        wantsFull = true
    }

    // How long until the interval allows the next frame; nil without a credit.
    public func wait(at now: ContinuousClock.Instant) -> Duration? {
        guard credits > 0 else { return nil }
        guard let lastSent else { return .zero }
        return max(.zero, lastSent + interval - now)
    }

    // The frame about to be read: whether it is full and the token it names, read before the image is.
    public var next: (isFull: Bool, token: UInt64) { (wantsFull, newestFull) }

    public mutating func sent(isFull: Bool, at now: ContinuousClock.Instant) -> UInt64 {
        credits -= 1
        if isFull { wantsFull = false }
        sequence += 1
        lastSent = now
        return sequence
    }
}
