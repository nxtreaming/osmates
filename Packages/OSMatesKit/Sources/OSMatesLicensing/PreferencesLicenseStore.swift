import Foundation
import OSMatesApplication
import OSMatesDomain

// The key License of the app's preference domain, which a ManagedPreferences profile can force (ADR-0095 point 6).
// UserDefaults isn't Sendable, so the store keeps the names and resolves it on each call.
public struct PreferencesLicenseStore: LicenseStore {
    public static let key = "License"
    public static let appDomain = "com.osmates.OSMates"

    private let suite: String?
    private let domain: String

    // The app passes nil, its standard defaults: its own bundle identifier isn't a valid suite name. The CLI passes the
    // app's domain.
    public init(suite: String?, domain: String) {
        self.suite = suite
        self.domain = domain
    }

    private var defaults: UserDefaults? {
        guard let suite else { return .standard }
        return UserDefaults(suiteName: suite)
    }

    public func token() -> StoredLicense? {
        defaults?.string(forKey: Self.key).map { StoredLicense(value: $0, isManaged: isManaged()) }
    }

    public func isManaged() -> Bool {
        UserDefaults.standard.objectIsForced(forKey: Self.key, inDomain: domain)
    }

    public func setToken(_ token: String?) throws(LicenseError) {
        guard !isManaged() else { throw .managed }
        if let token {
            defaults?.set(token, forKey: Self.key)
        } else {
            defaults?.removeObject(forKey: Self.key)
        }
    }
}
