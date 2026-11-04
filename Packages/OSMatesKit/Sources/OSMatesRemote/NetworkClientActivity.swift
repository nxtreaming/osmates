import Foundation
import IOKit.pwr_mgt
import Synchronization

// macOS lets the declaration lapse with the sleep timer, so no sleep assertion of its own (ADR-0150 point 10).
public final class NetworkClientActivity: Sendable {
    public typealias Declare = @Sendable (IOPMAssertionID) -> IOPMAssertionID

    private let every: Duration
    private let declare: Declare
    private let state = Mutex<(id: IOPMAssertionID, last: ContinuousClock.Instant?)>((0, nil))

    public init(every: Duration = .seconds(10), declare: @escaping Declare = NetworkClientActivity.declare) {
        self.every = every
        self.declare = declare
    }

    // At most once a period; the same assertion goes back each time, as IOPMLib.h asks.
    public func clientActed(at now: ContinuousClock.Instant = .now) {
        let due = state.withLock { state -> IOPMAssertionID? in
            if let last = state.last, now - last < every { return nil }
            state.last = now
            return state.id
        }
        guard let previous = due else { return }
        let id = declare(previous)
        state.withLock { $0.id = id }
    }

    @Sendable public static func declare(_ previous: IOPMAssertionID) -> IOPMAssertionID {
        var id = previous
        let result = IOPMDeclareNetworkClientActivity("OSMates serves an MCP client" as CFString, &id)
        return result == kIOReturnSuccess ? id : previous
    }
}
