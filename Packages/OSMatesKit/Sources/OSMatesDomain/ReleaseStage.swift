import Foundation

// Sparkle's beta channel, or before 1.0.0 (ADR-0092). A beta gives everyone the beta's entitlement (ADR-0164).
public enum ReleaseStage: Sendable, Equatable {
    case beta
    case release

    public init(version: String, channel: String?) {
        let major = version.split(separator: ".", omittingEmptySubsequences: false).first.flatMap { Int($0) }
        self = channel == "beta" || (major ?? 0) < 1 ? .beta : .release
    }
}
