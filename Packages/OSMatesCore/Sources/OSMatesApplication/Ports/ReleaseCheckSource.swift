import Foundation
import OSMatesDomain

// What osmatesd's check of the appcast reads and keeps (ADR-0240).
public protocol ReleaseCheckSource: Sendable {
    // Sparkle's keys as the app reads them now.
    func preferences() -> UpdatePreferences
    func appcast() async throws -> Data
    // Empty before the first check.
    func load() -> ReleaseCheckRecord
    func save(_ record: ReleaseCheckRecord)
}

public struct UpdatePreferences: Hashable, Sendable {
    // The app's default for the build of the version the person skipped in Sparkle's window.
    public static let skippedVersionKey = "skippedVersion"

    public var checks: UpdateStatus.Checks
    public var includesBetaVersions: Bool
    public var skipped: String?

    public init(checks: UpdateStatus.Checks, includesBetaVersions: Bool, skipped: String? = nil) {
        self.checks = checks
        self.includesBetaVersions = includesBetaVersions
        self.skipped = skipped
    }

    // Only while checks are on, on an allowed channel, and never the version the person skipped or one older, as
    // Sparkle's own checks; osmatesd and the app's update item both ask.
    public func shows(_ offer: ReleaseOffer) -> Bool {
        let channels = UpdateChannels.allowed(includesBetaVersions: includesBetaVersions)
        guard checks == .on, offer.channel.map(channels.contains) ?? true else { return false }
        return skipped.map { UpdateCoverage.isNewer(offer.build, than: $0) } ?? true
    }
}

// Kept across osmatesd's restarts; `told` is the build of the last release osmatesd told.
public struct ReleaseCheckRecord: Codable, Hashable, Sendable {
    public var offer: ReleaseOffer?
    public var checked: Date?
    public var told: String?

    public init(offer: ReleaseOffer? = nil, checked: Date? = nil, told: String? = nil) {
        self.offer = offer
        self.checked = checked
        self.told = told
    }
}
