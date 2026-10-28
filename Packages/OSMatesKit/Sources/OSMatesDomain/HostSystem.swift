import Foundation

// The Mac's macOS, as "27.0.1 (26A434)".
public struct HostSystem: Codable, Hashable, Sendable, CustomStringConvertible {
    public var version: String
    public var build: String

    public init(version: String, build: String) {
        self.version = version
        self.build = build
    }

    public var description: String { "\(version) (\(build))" }
}

// macOS changed since a machine last had its network, which a network that no longer starts names (ADR-0104).
public struct HostSystemChange: Codable, Hashable, Sendable {
    public var from: HostSystem
    public var to: HostSystem

    public init(from: HostSystem, to: HostSystem) {
        self.from = from
        self.to = to
    }

    public static func between(_ last: HostSystem?, _ current: HostSystem) -> HostSystemChange? {
        guard let last, last != current else { return nil }
        return HostSystemChange(from: last, to: current)
    }
}
