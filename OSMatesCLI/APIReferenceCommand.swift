import ArgumentParser
import Foundation
import OSMatesAPI
import OSMatesClients

// What docs-reference.sh writes api.json from, without osmatesd or any file read (ADR-0130).
struct APIReferenceCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "api-reference", abstract: "Print the API's reference as JSON.", shouldDisplay: false)

    func run() throws {
        let document = try APIDocument(
            version: OSMatesCommand.configuration.version,
            cli: APIDocument.CLI(
                commands: Self.commands(below: OSMatesCommand.configuration.subcommands, path: []),
                exitStatuses: ExitStatus.allCases.map {
                    APIDocument.ExitStatusEntry(
                        name: $0.rawValue, from: $0.statuses.lowerBound, to: $0.statuses.upperBound,
                        meaning: $0.meaning)
                },
                commonExitStatuses: ExitStatus.common.map(\.rawValue)))
        FileHandle.standardOutput.write(try CommandLineJSON.document(document) + Data("\n".utf8))
    }

    static func commands(below types: [any ParsableCommand.Type], path: [String]) -> [APIDocument.Command] {
        types.flatMap { type -> [APIDocument.Command] in
            let name = path + [type._commandName]
            let json = type as? any JSONCommand.Type
            let statuses = (type as? any CommandExitStatuses.Type)?.exitStatuses ?? []
            let own =
                json == nil && statuses.isEmpty
                ? []
                : [
                    APIDocument.Command(
                        command: name.joined(separator: " "), form: json?.form,
                        exitStatuses: statuses.map(\.rawValue))
                ]
            return own + commands(below: type.configuration.subcommands, path: name)
        }
    }
}
