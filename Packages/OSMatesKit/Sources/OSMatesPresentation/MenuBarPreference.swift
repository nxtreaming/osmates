import Foundation

// Whether the menu bar extra shows, in the app's defaults: off until the person turns it on in Settings, and off again
// when they drag it out of the menu bar (ADR-0111).
public struct MenuBarPreference: Sendable {
    public static let key = "ShowsMenuBarExtra"

    // nil is the app's own defaults, as `UserDefaults.standard`.
    private let suite: String?

    public init(suite: String? = nil) {
        self.suite = suite
    }

    public var isShown: Bool {
        UserDefaults(suiteName: suite)?.bool(forKey: Self.key) ?? false
    }
}
