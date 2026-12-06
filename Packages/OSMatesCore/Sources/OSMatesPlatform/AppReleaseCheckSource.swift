import CoreFoundation
import Foundation
import OSMatesApplication
import OSMatesDomain

// Sparkle's keys as the app reads them: managed value, then the person's, then the app's Info.plist (ADR-0240).
public struct AppReleaseCheckSource: ReleaseCheckSource {
    static let recordKey = "ReleaseCheck"
    static let automaticChecksKey = "SUEnableAutomaticChecks"
    private static let session = URLSession(configuration: .ephemeral)

    private let feed: URL
    private let checksByDefault: Bool
    private let isBeta: Bool
    private let domain: String
    // nil is osmatesd's own defaults.
    private let suite: String?

    // `app` is OSMates.app, whose preferences domain is `domain`.
    public init(app: URL, feed: URL, domain: String = ManagedKey.domain, suite: String? = nil) {
        let info = Bundle(url: app)
        checksByDefault = info?.object(forInfoDictionaryKey: Self.automaticChecksKey) as? Bool ?? false
        isBeta = info?.object(forInfoDictionaryKey: "OSMatesReleaseChannel") as? String == UpdateChannels.beta
        self.feed = feed
        self.domain = domain
        self.suite = suite
    }

    public func preferences() -> UpdatePreferences {
        let application = domain as CFString
        CFPreferencesAppSynchronize(application)
        let key = Self.automaticChecksKey as CFString
        let on = CFPreferencesCopyAppValue(key, application) as? Bool ?? checksByDefault
        let checks: UpdateStatus.Checks =
            on ? .on : CFPreferencesAppValueIsForced(key, application) ? .managedOff : .off
        let beta = CFPreferencesCopyAppValue(UpdateChannels.includesBetaVersionsKey as CFString, application) as? Bool
        let skipped = CFPreferencesCopyAppValue(UpdatePreferences.skippedVersionKey as CFString, application) as? String
        return UpdatePreferences(checks: checks, includesBetaVersions: beta ?? isBeta, skipped: skipped)
    }

    public func appcast() async throws -> Data {
        let (data, response) = try await Self.session.data(
            for: URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData))
        if let response = response as? HTTPURLResponse, response.statusCode != 200 {
            throw URLError(.badServerResponse)
        }
        return data
    }

    public func load() -> ReleaseCheckRecord {
        guard let data = defaults?.data(forKey: Self.recordKey),
            let record = try? JSONDecoder().decode(ReleaseCheckRecord.self, from: data)
        else { return ReleaseCheckRecord() }
        return record
    }

    public func save(_ record: ReleaseCheckRecord) {
        defaults?.set(try? JSONEncoder().encode(record), forKey: Self.recordKey)
    }

    private var defaults: UserDefaults? {
        guard let suite else { return .standard }
        return UserDefaults(suiteName: suite)
    }
}
