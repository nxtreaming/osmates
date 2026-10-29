public enum HostSleepEvent: Sendable {
    // macOS sleeps once `ready` runs, or 30 seconds after it sent the notice (ADR-0109).
    case willSleep(ready: @Sendable () -> Void)
    // The Mac is fully awake; a dark wake sends nothing.
    case awake
}

// The Mac's sleep and full wake, as macOS tells a process of them (ADR-0109).
public protocol HostSleep: Sendable {
    var events: AsyncStream<HostSleepEvent> { get }
}
