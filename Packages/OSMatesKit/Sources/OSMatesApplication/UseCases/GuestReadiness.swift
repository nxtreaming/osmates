import Foundation
import OSMatesDomain

extension VirtualMachineService {
    // The agent can start before DHCP has given the guest an address, so readiness also waits for an IPv4 address,
    // up to `timeout`, and then returns what the agent reports.
    public func readyGuest(_ id: VirtualMachineID, timeout: Duration = .seconds(30)) async throws -> GuestInfo {
        let deadline = ContinuousClock.now + timeout
        while true {
            let info = try await guestInfo(of: id)
            if info.addresses.contains(where: { IPv4Address($0.address) != nil }) || ContinuousClock.now >= deadline {
                return info
            }
            try await Task.sleep(for: .milliseconds(500))
        }
    }
}
