import Foundation
import OSMatesDomain

extension VirtualMachineService {
    // Waits for the agent by `GuestWait.readiness(timeout)`, which waits longer for a booting guest that writes to its
    // disks (ADR-0071). The agent can start before DHCP has given the guest an address, so readiness also waits for an
    // IPv4 address, up to `timeout` from the call, and then returns what the agent reports.
    public func readyGuest(
        _ id: VirtualMachineID, timeout: Duration = .seconds(30), note: @escaping FollowedProcess.Note = { _ in }
    ) async throws -> GuestInfo {
        let started = ContinuousClock.now
        try await waitForGuest(id, rule: .readiness(timeout), note: note)
        let deadline = max(started + timeout, ContinuousClock.now)
        while true {
            let info = try await guestInfo(of: id)
            if info.addresses.contains(where: { IPv4Address($0.address) != nil }) || ContinuousClock.now >= deadline {
                return info
            }
            try await Task.sleep(for: .milliseconds(500))
        }
    }
}
