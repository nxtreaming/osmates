import Foundation

// Windows RE and Automatic Repair restart fewer times than the limit; Setup's boots are longer (ADR-0060).
public struct GuestRestarts: Hashable, Sendable {
    public enum Screen: Hashable, Sendable {
        case stopCode(WindowsStopCode)
        case updateWork
        case other
        case unread
    }

    // A boot a restart ended, whose screen is judged once it is read.
    public struct Boot: Hashable, Sendable {
        public var lasted: Duration
        public var agentAnswered: Bool
    }

    public static let limit = 5
    public static let quickBoot = Duration.seconds(180)

    public let quickBoot: Duration
    public private(set) var inARow = 0
    private var bootStarted: ContinuousClock.Instant?
    private var agentAnsweredInBoot = false

    public init(quickBoot: Duration = GuestRestarts.quickBoot) {
        self.quickBoot = quickBoot
    }

    public var isLoop: Bool { inARow >= Self.limit }

    public mutating func machineStarted(at instant: ContinuousClock.Instant) {
        inARow = 0
        bootStarted = instant
        agentAnsweredInBoot = false
    }

    public mutating func agentAnswered() {
        agentAnsweredInBoot = true
    }

    public mutating func endBoot(at instant: ContinuousClock.Instant) -> Boot {
        let boot = Boot(lasted: bootStarted.map { instant - $0 } ?? .zero, agentAnswered: agentAnsweredInBoot)
        bootStarted = instant
        agentAnsweredInBoot = false
        return boot
    }

    // A quick boot counts when no agent answered in it or it ended at a stop code; anything else breaks the run.
    @discardableResult
    public mutating func count(_ boot: Boot, screen: Screen) -> Int {
        let isQuick = boot.lasted < quickBoot
        let counts =
            switch screen {
            case .stopCode: isQuick
            case .other, .unread: isQuick && !boot.agentAnswered
            case .updateWork: false
            }
        inARow = counts ? inARow + 1 : 0
        return inARow
    }
}
