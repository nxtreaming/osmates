import Foundation

// The key's clock: how long since a fixed point, and a sleep a cancel ends; tests move it by hand.
public struct SecurityKeyTime: Sendable {
    public var now: @Sendable () -> Duration
    public var sleep: @Sendable (Duration) async throws -> Void

    public init(now: @escaping @Sendable () -> Duration, sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.now = now
        self.sleep = sleep
    }

    public static var continuous: SecurityKeyTime {
        let clock = ContinuousClock()
        let start = clock.now
        return SecurityKeyTime(now: { start.duration(to: clock.now) }, sleep: { try await clock.sleep(for: $0) })
    }
}
