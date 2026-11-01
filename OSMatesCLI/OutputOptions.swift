import ArgumentParser
import Foundation
import OSMatesAPI
import OSMatesClients
import OSMatesDomain

// The one --json flag and the types it prints, the alternative with the command's own flag (ADR-0130 point 5).
struct JSONOutput<Output: Codable, Alternative: Codable>: ParsableArguments {
    @Flag(help: "Print machine-readable JSON.")
    var json = false

    func printJSON(_ value: Output) throws {
        FileHandle.standardOutput.write(try CommandLineJSON.document(value) + Data("\n".utf8))
    }

    func printLine(_ value: Output) throws {
        FileHandle.standardOutput.write(try CommandLineJSON.line(value) + Data("\n".utf8))
    }

    func printJSON(alternative value: Alternative) throws {
        FileHandle.standardOutput.write(try CommandLineJSON.document(value) + Data("\n".utf8))
    }
}

typealias OutputOptions<Output: Codable> = JSONOutput<Output, Never>

extension JSONOutput where Output == AuditTrailLine {
    // The bytes a record's hash was taken of; a line that is no record passes as it is.
    func printStored(_ line: String) {
        printNow(line)
    }
}

extension JSONOutput where Output == TrajectoryDocument {
    // ATIF's own encoder, with its key order and `schema_version`.
    func printDocument(_ document: TrajectoryDocument) throws {
        FileHandle.standardOutput.write(GuestText.escapedJSON(try document.json))
    }
}

// A command that takes --json, whose failures are then the error object on standard error's last line (ADR-0130).
protocol JSONCommand: ParsableCommand {
    associatedtype Output: Codable
    associatedtype Alternative: Codable = Never

    var output: JSONOutput<Output, Alternative> { get }
    static var form: JSONForm { get }
    // The flag that makes the command print its alternative.
    static var alternativeFlag: String? { get }
}

extension JSONCommand {
    static var form: JSONForm { .value }
    static var alternativeFlag: String? { nil }

    var printsJSON: Bool { output.json }
    static var outputType: any Decodable.Type { Output.self }
    static var alternativeType: (any Decodable.Type)? { Alternative.self == Never.self ? nil : Alternative.self }
}

// A command that exits with statuses beyond `ExitStatus.common`, which api.json lists (ADR-0130).
protocol CommandExitStatuses: ParsableCommand {
    static var exitStatuses: [ExitStatus] { get }
}
