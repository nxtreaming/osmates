import ArgumentParser
import Foundation
import OSMatesAPI
import OSMatesClients
import OSMatesMCP

// What docs-reference.sh writes api.json and the schemas from, without osmatesd or any file read (ADR-0130).
struct APIReferenceCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "api-reference", abstract: "Print the API's reference as JSON.", shouldDisplay: false)

    enum Failure: Error, CustomStringConvertible {
        case alternative(String)

        var description: String {
            switch self {
            case .alternative(let command):
                "\(command) has an alternative output without the flag that prints it, or a flag without one."
            }
        }
    }

    func run() throws {
        let document = try APIDocument(
            version: OSMatesCommand.configuration.version,
            cli: APIDocument.CLI(
                commands: try Self.commands(below: OSMatesCommand.configuration.subcommands, path: []),
                exitStatuses: ExitStatus.allCases.map {
                    APIDocument.ExitStatusEntry(
                        name: $0.rawValue, from: $0.statuses.lowerBound, to: $0.statuses.upperBound,
                        meaning: $0.meaning)
                },
                commonExitStatuses: ExitStatus.common.map(\.rawValue),
                error: try TypeSchema.document(for: CommandLineError.self, context: .commandLine)),
            mcp: try ToolOutputs.reference(),
            files: [
                try .egressLog(in: .commandLine), try .auditExport(in: .commandLine),
                try .teamMacReport(in: .commandLine),
            ]
                + (try APIDocument.File.trajectoryFiles(in: .commandLine)))
        FileHandle.standardOutput.write(try CommandLineJSON.document(document) + Data("\n".utf8))
    }

    static func commands(below types: [any ParsableCommand.Type], path: [String]) throws -> [APIDocument.Command] {
        try types.flatMap { type -> [APIDocument.Command] in
            let name = path + [type._commandName]
            let statuses = (type as? any CommandExitStatuses.Type)?.exitStatuses ?? []
            var own: [APIDocument.Command] = []
            if let agent = type as? any AgentToolCommand.Type {
                own.append(try command(agent, name: name.joined(separator: " "), statuses: statuses))
            } else if let json = type as? any JSONCommand.Type {
                own.append(try command(json, name: name.joined(separator: " "), statuses: statuses))
            } else if !statuses.isEmpty {
                own.append(
                    APIDocument.Command(
                        command: name.joined(separator: " "), form: nil, exitStatuses: statuses.map(\.rawValue)))
            }
            return own + (try commands(below: type.configuration.subcommands, path: name))
        }
    }

    // Its tool's structured content, and MCP's error object; `call`'s is the tool's it names (ADR-0143).
    static func command(_ type: any AgentToolCommand.Type, name: String, statuses: [ExitStatus]) throws
        -> APIDocument.Command
    {
        APIDocument.Command(
            command: name, form: .value, output: try type.tool.map(ToolOutputs.output(of:)),
            exitStatuses: statuses.map(\.rawValue), tool: type.tool ?? APIDocument.Command.toolArgument)
    }

    static func command(_ type: any JSONCommand.Type, name: String, statuses: [ExitStatus]) throws
        -> APIDocument.Command
    {
        var alternative: APIDocument.Alternative?
        switch (type.alternativeType, type.alternativeFlag) {
        case (let output?, let flag?):
            alternative = APIDocument.Alternative(
                flag: flag, output: try TypeSchema.document(for: output, context: .commandLine))
        case (nil, nil):
            break
        default:
            throw Failure.alternative(name)
        }
        return APIDocument.Command(
            command: name, form: type.form,
            output: try TypeSchema.document(for: type.outputType, context: .commandLine), alternative: alternative,
            exitStatuses: statuses.map(\.rawValue))
    }
}
