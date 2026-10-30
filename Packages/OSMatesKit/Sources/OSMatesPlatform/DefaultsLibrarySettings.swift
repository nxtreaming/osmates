import Foundation
import OSMatesApplication

// In osmatesd's own defaults, nil suite, or a test's suite: UserDefaults isn't Sendable, so it keeps the name
// (ADR-0124).
public struct DefaultsLibrarySettings: LibrarySettings {
    public static let backsUpMachinesKey = "BacksUpMachines"

    private let suite: String?

    public init(suite: String? = nil) {
        self.suite = suite
    }

    private var defaults: UserDefaults? {
        guard let suite else { return .standard }
        return UserDefaults(suiteName: suite)
    }

    public var backsUpMachines: Bool {
        defaults?.bool(forKey: Self.backsUpMachinesKey) ?? false
    }

    public func setBacksUpMachines(_ on: Bool) {
        defaults?.set(on, forKey: Self.backsUpMachinesKey)
    }
}
