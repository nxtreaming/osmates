import Foundation

// Whether the person closed the welcome, in the app's defaults; a profile or `-WelcomeShown YES` can set it too
// (ADR-0106).
public struct WelcomePreference: Sendable {
    public static let key = "WelcomeShown"

    // nil is the app's own defaults, as `UserDefaults.standard`.
    private let suite: String?

    public init(suite: String?) {
        self.suite = suite
    }

    public var isPending: Bool {
        !(UserDefaults(suiteName: suite)?.bool(forKey: Self.key) ?? false)
    }

    public func markShown() {
        UserDefaults(suiteName: suite)?.set(true, forKey: Self.key)
    }
}
