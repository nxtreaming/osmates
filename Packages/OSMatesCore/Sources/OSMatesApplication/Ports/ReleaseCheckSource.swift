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
    public var checks: UpdateStatus.Checks
    public var includesBetaVersions: Bool

    public init(checks: UpdateStatus.Checks, includesBetaVersions: Bool) {
        self.checks = checks
        self.includesBetaVersions = includesBetaVersions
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
