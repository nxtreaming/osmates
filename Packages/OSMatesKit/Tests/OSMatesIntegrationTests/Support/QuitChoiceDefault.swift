import Foundation

// What a worker's Quit does, OSMates' `QuitChoice` default: a test sets it for its quits and puts the person's value
// back, also when it fails. Nil is Ask, the default (ADR-0091).
enum QuitChoiceDefault {
    static let suspend = "suspend"
    static let shutDown = "shutDown"

    static let domain = "com.osmates.OSMates"
    static let key = "QuitChoice"
    static let defaults = URL(filePath: "/usr/bin/defaults")

    static func with<T>(
        _ value: String?, in environment: IntegrationEnvironment, _ body: () async throws -> T
    ) async throws -> T {
        let earlier = try? environment.run(defaults, "read", domain, key).trimmingCharacters(
            in: .whitespacesAndNewlines)
        try set(value, in: environment)
        defer { try? set(earlier, in: environment) }
        return try await body()
    }

    private static func set(_ value: String?, in environment: IntegrationEnvironment) throws {
        guard let value else {
            _ = try? environment.run(defaults, "delete", domain, key)
            return
        }
        try environment.run(defaults, "write", domain, key, "-string", value)
    }
}
