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

    // What a command prints with --json and the flag it names.
    public struct Alternative: Codable, Hashable, Sendable {
        public var flag: String
        public var output: JSONSchema

        public init(flag: String, output: JSONSchema) {
            self.flag = flag
            self.output = output
        }
    }

    public struct Command: Codable, Hashable, Sendable {
        // Its path below `osmates`, such as "vm exec".
        public var command: String
        // Nil for a command without --json.
        public var form: JSONForm?
        // One line's for a command whose form is lines.
        public var output: JSONSchema?
        public var alternative: Alternative?
        // The statuses it adds to the common ones, by name.
        public var exitStatuses: [String]
        // An `osmates agent` command's MCP tool, whose structured content it prints and whose error object, MCP's, it
        // fails with; `toolArgument` for `agent call`, which runs the tool its first argument names (ADR-0143).
        public var tool: String?

        public static let toolArgument = "<tool>"

        public init(
            command: String, form: JSONForm?, output: JSONSchema? = nil, alternative: Alternative? = nil,
            exitStatuses: [String], tool: String? = nil
        ) {
            self.command = command
            self.form = form
            self.output = output
            self.alternative = alternative
            self.exitStatuses = exitStatuses
            self.tool = tool
        }
    }

    public struct CLI: Codable, Hashable, Sendable {
        public var commands: [Command]
        public var exitStatuses: [ExitStatusEntry]
        // The names every command may exit with.
        public var commonExitStatuses: [String]
        // What a failure with --json prints last on standard error.
        public var error: JSONSchema

        public init(
            commands: [Command], exitStatuses: [ExitStatusEntry], commonExitStatuses: [String], error: JSONSchema
        ) {
            self.commands = commands
            self.exitStatuses = exitStatuses
            self.commonExitStatuses = commonExitStatuses
            self.error = error
        }
    }

    public struct Tool: Codable, Hashable, Sendable {
        public var name: String
        // Its structured content's, which every tool has (ADR-0130 point 7, ADR-0143).
        public var output: JSONSchema

        public init(name: String, output: JSONSchema) {
            self.name = name
            self.output = output
        }
    }

    public struct Resource: Codable, Hashable, Sendable {
        public var uriTemplate: String
        public var schema: JSONSchema

        public init(uriTemplate: String, schema: JSONSchema) {
            self.uriTemplate = uriTemplate
            self.schema = schema
        }
    }

    public struct MCP: Codable, Hashable, Sendable {
        public var tools: [Tool]
        // A failed call's structured content.
        public var error: JSONSchema
        public var resources: [Resource]

        public init(tools: [Tool], error: JSONSchema, resources: [Resource]) {
            self.tools = tools
            self.error = error
            self.resources = resources
        }
    }

    // A file OSMates writes for people and programs to read, and the schema of its value or of each of its lines.
    public struct File: Codable, Hashable, Sendable {
        public var name: String
        // Where it is, with <placeholders>.
        public var path: String
        public var form: JSONForm
        public var schema: JSONSchema

        public init(name: String, path: String, form: JSONForm, schema: JSONSchema) {
            self.name = name
            self.path = path
            self.form = form
            self.schema = schema
        }

        // `vm logs --source egress` reads it, by the machine's identifier too once it is deleted (ADR-0086).
        public static func egressLog(in context: SchemaContext) throws -> File {
            File(
                name: "egress-log", path: "~/Library/Application Support/OSMates/Egress/<machine id>.jsonl",
                form: .lines, schema: try TypeSchema.document(for: EgressRecord.self, context: context))
        }

        // A trajectory entry, its inputs and an export's manifest, the format ADR-0203 versions.
        public static func trajectoryFiles(in context: SchemaContext) throws -> [File] {
            [
                File(
                    name: "trajectory-entry", path: "<folder>/<entry>/entry.json", form: .value,
                    schema: try TypeSchema.document(for: TrajectoryEntry.self, context: context)),
                File(
                    name: "trajectory-events", path: "<folder>/<entry>/events.jsonl", form: .lines,
                    schema: try TypeSchema.document(for: TrajectoryEvent.self, context: context)),
                File(
                    name: "trajectory-manifest", path: "<export>/manifest.json", form: .value,
                    schema: try TypeSchema.document(for: TrajectoryManifest.self, context: context)),
            ]
        }

        // `audit export` and the daily export write it; `audit verify --against` reads it back (ADR-0196).
        public static func auditExport(in context: SchemaContext) throws -> File {
            File(
                name: "audit-export", path: "<folder>/osmates-audit-<UTC time>.jsonl", form: .lines,
                schema: try TypeSchema.document(for: AuditExportLine.self, context: context))
        }

        // A Mac's report to its team as the service takes it, kept here while it waits to be sent (ADR-0239).
        public static func teamMacReport(in context: SchemaContext) throws -> File {
            File(
                name: "team-mac-report", path: "~/Library/Application Support/OSMates/TeamReport/report.json",
                form: .value, schema: try TypeSchema.document(for: TeamMacReport.self, context: context))
        }
    }

    // A feature by the code the account service's products and entitlements name it by, and the edition that adds it.
    public struct EditionFeatureEntry: Codable, Hashable, Sendable {
        public var code: String
        public var edition: Edition

        public init(code: String, edition: Edition) {
            self.code = code
            self.edition = edition
        }
    }

    // What a new machine of a template gets and needs at least, in bytes as `osmates vm images --json` prints them.
    public struct TemplateRequirements: Codable, Hashable, Sendable {
        public var id: String
        public var title: String
        public var defaults: MachineResources
        public var minimums: MachineResources

        public init(_ template: MachineTemplate) {
            id = template.id
            title = template.title
            defaults = template.defaults
            minimums = template.minimums
        }
    }

    public var major: Int
    public var cli: CLI
    public var mcp: MCP
    public var files: [File]
    public var errorCodes: [String]
    public var errorKinds: [String]
    // docs-reference.sh writes them to edition-features.json, apart from api.json.
    public var editionFeatures: [EditionFeatureEntry]
    // docs-reference.sh writes them to requirements.json, in the catalog's order (ADR-0214).
    public var templates: [TemplateRequirements]

    public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
        case notSemanticVersion(String)

        public var description: String {
            switch self {
            case .notSemanticVersion(let version): "\"\(version)\" is not a version such as 0.1.0."
            }
        }
    }

    public init(version: String, cli: CLI, mcp: MCP, files: [File] = []) throws {
        major = try Self.major(of: version)
        self.files = files.sorted { $0.name < $1.name }
        var cli = cli
        cli.commands.sort { $0.command < $1.command }
        self.cli = cli
        var mcp = mcp
        mcp.tools.sort { $0.name < $1.name }
        self.mcp = mcp
        errorCodes = ServiceError.EncodedCase.allCases.map(\.rawValue).sorted()
        errorKinds = ProblemKind.allCases.map(\.rawValue)
        editionFeatures = EditionFeature.allCases.map { EditionFeatureEntry(code: $0.code, edition: $0.edition) }
            .sorted { $0.code < $1.code }
        templates = MachineTemplate.catalog().map(TemplateRequirements.init)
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
