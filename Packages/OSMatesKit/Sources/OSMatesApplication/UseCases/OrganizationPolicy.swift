import Foundation
import OSMatesDomain

// The one policy service: each check reads its source again, so a profile installed or removed counts at the next
// check. It never reads the edition: a managed key applies whatever this Mac runs, since the organization set it
// (ADR-0195).
public struct OrganizationPolicy: ManagedPolicySource {
    private let source: (any ManagedPolicySource)?

    // What a part composed without one follows: nothing managed.
    public static let unmanaged = OrganizationPolicy(source: nil)

    public init(source: (any ManagedPolicySource)?) {
        self.source = source
    }

    public func managedPolicy() async throws -> ManagedPolicy {
        try await source?.managedPolicy() ?? .unmanaged
    }

    // The refusal of what an Allow key turned off, read now.
    public func require(_ key: ManagedKey) async throws {
        let policy = try await managedPolicy()
        guard policy.allows(key) else { throw ServiceError.managed(key, policy) }
    }

    // Follows the source for osmatesd: macOS documents no notice of a profile that changes managed preferences, so it
    // reads them again at each interval and hands on a policy that differs from the last.
    public func follow(
        from first: ManagedPolicy, every interval: Duration = .seconds(30),
        clock: any Clock<Duration> = ContinuousClock(), changed: @Sendable (ManagedPolicy) async -> Void
    ) async {
        var last = first
        while !Task.isCancelled {
            do {
                try await clock.sleep(for: interval)
            } catch {
                return
            }
            guard let policy = try? await managedPolicy(), policy != last else { continue }
            last = policy
            await changed(policy)
        }
    }
}

extension ServiceError {
    public static func managed(_ key: ManagedKey, _ policy: ManagedPolicy) -> ServiceError {
        .managedByOrganization(ManagedRefusal(key, of: policy))
    }
}
