import Foundation

// Sparkle's beta channel, or before 1.0.0, as About says (ADR-0092). The edition reads no channel: a build without the
// private package goes by the version alone (ADR-0164 point 5).
public enum ReleaseStage: Sendable, Equatable {
    case beta
    case release

    public init(version: String, channel: String?) {
        self = channel == "beta" || Self.isBeforeOnePointZero(version) ? .beta : .release
    }

    // A major number of 0, or one that doesn't read.
    public static func isBeforeOnePointZero(_ version: String) -> Bool {
        let major = version.split(separator: ".", omittingEmptySubsequences: false).first.flatMap { Int($0) }
        return (major ?? 0) < 1
    }
}
