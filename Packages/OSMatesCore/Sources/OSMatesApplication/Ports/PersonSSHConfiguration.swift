import Foundation

// The person's own ssh configuration, read for the names OSMates must not take (ADR-0056).
public protocol PersonSSHConfiguration: Sendable {
    // The patterns of its `Host` lines and of `Match host` and `Match originalhost`, in every file it includes.
    func hostPatterns() async -> [String]
}
