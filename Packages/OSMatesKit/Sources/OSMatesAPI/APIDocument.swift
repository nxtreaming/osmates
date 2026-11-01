import Foundation
import OSMatesApplication
import OSMatesDomain

// What `osmates api-reference` prints and docs/reference/api.json indexes (ADR-0130).
public struct APIDocument: Codable, Hashable, Sendable {
    public struct ExitStatusEntry: Codable, Hashable, Sendable {
        public var name: String
        // A name with one status has it as both.
        public var from: Int32
        public var to: Int32
        public var meaning: String

        public init(name: String, from: Int32, to: Int32, meaning: String) {
            self.name = name
            self.from = from
            self.to = to
            self.meaning = meaning
        }
    }

    public struct Command: Codable, Hashable, Sendable {
        // Its path below `osmates`, such as "vm exec".
        public var command: String
        // Nil for a command without --json.
        public var form: JSONForm?
        // The statuses it adds to the common ones, by name.
        public var exitStatuses: [String]

        public init(command: String, form: JSONForm?, exitStatuses: [String]) {
            self.command = command
            self.form = form
            self.exitStatuses = exitStatuses
        }
    }

    public struct CLI: Codable, Hashable, Sendable {
        public var commands: [Command]
        public var exitStatuses: [ExitStatusEntry]
        // The names every command may exit with.
        public var commonExitStatuses: [String]

        public init(commands: [Command], exitStatuses: [ExitStatusEntry], commonExitStatuses: [String]) {
            self.commands = commands
            self.exitStatuses = exitStatuses
            self.commonExitStatuses = commonExitStatuses
        }
    }

    public var major: Int
    public var cli: CLI
    public var errorCodes: [String]
    public var errorKinds: [String]

    public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
        case notSemanticVersion(String)

        public var description: String {
            switch self {
            case .notSemanticVersion(let version): "\"\(version)\" is not a version such as 0.1.0."
            }
        }
    }

    public init(version: String, cli: CLI) throws {
        major = try Self.major(of: version)
        var cli = cli
        cli.commands.sort { $0.command < $1.command }
        self.cli = cli
        errorCodes = ServiceError.EncodedCase.allCases.map(\.rawValue).sorted()
        errorKinds = ProblemKind.allCases.map(\.rawValue)
    }

    // MARKETING_VERSION is <major>.<minor>.<patch>; a beta's tag adds -beta.<n> to it (ADR-0083).
    public static func major(of version: String) throws -> Int {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let major = Int(parts[0]), parts.allSatisfy({ Int($0).map { $0 >= 0 } ?? false })
        else { throw Failure.notSemanticVersion(version) }
        return major
    }
}

// What a command with --json prints: one JSON value, or one a line (ADR-0130).
public enum JSONForm: String, Codable, Hashable, Sendable {
    case value, lines
}
