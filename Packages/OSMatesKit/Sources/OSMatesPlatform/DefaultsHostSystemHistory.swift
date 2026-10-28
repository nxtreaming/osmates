import Foundation
import OSMatesApplication
import OSMatesDomain

// UserDefaults isn't Sendable, so the history keeps the suite's name, nil for osmatesd's own (ADR-0104).
public struct DefaultsHostSystemHistory: HostSystemHistory {
    static let key = "LastNetworkedSystem"

    private let suite: String?

    public init(suite: String? = nil) {
        self.suite = suite
    }

    private var defaults: UserDefaults? {
        guard let suite else { return .standard }
        return UserDefaults(suiteName: suite)
    }

    public func current() -> HostSystem {
        SystemHostFacts.system
    }

    public func lastNetworked() -> HostSystem? {
        guard let recorded = defaults?.dictionary(forKey: Self.key), let version = recorded["version"] as? String,
            let build = recorded["build"] as? String
        else { return nil }
        return HostSystem(version: version, build: build)
    }

    public func recordNetworked(_ system: HostSystem) {
        guard lastNetworked() != system else { return }
        defaults?.set(["version": system.version, "build": system.build], forKey: Self.key)
    }
}
