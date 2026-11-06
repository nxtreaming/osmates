import Foundation

// View > Always Show Toolbar in Full Screen, in the worker's defaults: on until the person turns it off, so a machine in
// full screen that holds the keyboard and pointer still shows its title and how to release them (ADR-0048).
public struct FullScreenToolbarPreference: Sendable {
    public static let key = "AlwaysShowsToolbarInFullScreen"

    // nil is the process's own defaults, as `UserDefaults.standard`.
    private let suite: String?

    public init(suite: String? = nil) {
        self.suite = suite
    }

    public var isOn: Bool {
        get { UserDefaults(suiteName: suite)?.object(forKey: Self.key) as? Bool ?? true }
        nonmutating set { UserDefaults(suiteName: suite)?.set(newValue, forKey: Self.key) }
    }
}
