import Foundation

// Sparkle's beta channel, or before 1.0.0 (ADR-0092).
public enum ReleaseStage: Sendable, Equatable {
    case beta
    case release

    public init(version: String, channel: String?) {
        let major = version.split(separator: ".", omittingEmptySubsequences: false).first.flatMap { Int($0) }
        self = channel == "beta" || (major ?? 0) < 1 ? .beta : .release
    }
}

extension Bundle {
    public var releaseVersion: String {
        object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    // `make release CHANNEL=beta` writes the channel into the app's and the worker's Info.plist.
    public var releaseStage: ReleaseStage {
        ReleaseStage(version: releaseVersion, channel: object(forInfoDictionaryKey: "OSMatesReleaseChannel") as? String)
    }
}
