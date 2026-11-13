import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The keys the organization set, for the controls they manage in Settings and Machine Settings (ADR-0195). It reads
// at each view's appearance, as AccountModel does; before the first read nothing shows as managed, and osmatesd still
// refuses what a key forbids.
@MainActor
@Observable
public final class ManagedPolicyModel {
    public private(set) var policy = ManagedPolicy.unmanaged

    @ObservationIgnored private let source: any ManagedPolicySource

    public init(source: any ManagedPolicySource) {
        self.source = source
    }

    // A failed read keeps what was read.
    public func refresh() async {
        if let policy = try? await source.managedPolicy() {
            self.policy = policy
        }
    }

    // A control the key manages: disabled, with the organization's footer.
    public func manages(_ key: ManagedKey) -> Bool {
        policy.manages(key)
    }

    // A mode of network access the organization allows a machine; its rules are judged where they are added.
    public func allows(_ mode: EgressMode) -> Bool {
        policy.egressRequirement.map { mode <= $0 } ?? true
    }
}
