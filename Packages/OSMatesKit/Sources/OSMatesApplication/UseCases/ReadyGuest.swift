import Foundation
import OSMatesDomain

// A guest whose agent answers, with the worker's check of its network and clock once there is one (ADR-0078).
public struct ReadyGuest: Sendable {
    public var info: GuestInfo
    public var readiness: GuestReadiness?

    public init(info: GuestInfo, readiness: GuestReadiness?) {
        self.info = info
        self.readiness = readiness
    }
}

extension VirtualMachineService {
    // The worker's verdict comes a moment after the agent's answer; the command waits for it.
    static var readinessPoll: Duration { .milliseconds(100) }

    // Waits for the agent by `GuestWait.readiness(timeout)`, which waits longer for a booting guest that writes to its
    // disks (ADR-0071), then returns as soon as the worker has a verdict on the guest's network, whatever it is, and
    // otherwise what the agent reports once `timeout` from the call has passed.
    public func readyGuest(
        _ id: VirtualMachineID, timeout: Duration = .seconds(30), note: @escaping FollowedProcess.Note = { _ in }
    ) async throws -> ReadyGuest {
        let started = SuspendingClock.now
        try await waitForGuest(id, rule: .readiness(timeout), note: note)
        // The worker's verdict comes within its 20 s for an address and a 3 s check from the agent's first answer.
        let deadline = max(started + timeout, SuspendingClock.now + min(timeout, .seconds(25)))
        var latest = try await guestInfo(of: id)
        while true {
            let agent = try await info(of: id.description).agent
            latest = agent?.guest ?? latest
            if let readiness = agent?.readiness {
                return ReadyGuest(info: latest, readiness: readiness)
            }
            guard SuspendingClock.now < deadline else { return ReadyGuest(info: latest, readiness: nil) }
            try await Task.sleep(for: Self.readinessPoll)
        }
    }
}
