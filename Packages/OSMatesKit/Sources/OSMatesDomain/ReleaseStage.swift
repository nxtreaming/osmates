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

extension Bundle {
    // 0.0.0 for a bundle without a version, a version every reader takes.
    public var releaseVersion: String {
        object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    // `make release CHANNEL=beta` writes the channel into the app's and the worker's Info.plist.
    public var releaseStage: ReleaseStage {
        ReleaseStage(version: releaseVersion, channel: object(forInfoDictionaryKey: "OSMatesReleaseChannel") as? String)
    }
}
