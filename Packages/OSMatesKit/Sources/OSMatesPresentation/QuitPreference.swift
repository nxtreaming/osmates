import Foundation

// The app's own defaults, which each worker reads at a quit by the app's bundle identifier (ADR-0091).
public struct QuitPreference: Sendable {
    public static let key = "QuitChoice"

    private let suite: String

    public init(suite: String) {
        self.suite = suite
    }

    public var choice: QuitChoice {
        UserDefaults(suiteName: suite)?.string(forKey: Self.key).flatMap(QuitChoice.init(rawValue:)) ?? .ask
    }

    public func remember(_ choice: QuitChoice) {
        UserDefaults(suiteName: suite)?.set(choice.rawValue, forKey: Self.key)
    }
}
