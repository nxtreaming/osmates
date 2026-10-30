// A wait for a condition whose deadline and pauses count the clock it is given, so that a wait on the suspending clock
// holds while the Mac sleeps, as the machine does (ADR-0109, ADR-0118).
public enum Waiting {
    // True once the condition holds; a throw counts as not yet, but for the last look after the deadline.
    public static func until<C: Clock>(
        on clock: C, timeout: Duration, every interval: Duration, _ condition: () throws -> Bool
    ) async throws -> Bool where C.Duration == Duration {
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if (try? condition()) == true { return true }
            try await clock.sleep(until: clock.now.advanced(by: interval), tolerance: nil)
        }
        return try condition()
    }
}
