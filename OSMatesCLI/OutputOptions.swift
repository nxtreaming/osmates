import ArgumentParser
import Foundation
import OSMatesAPI
import OSMatesClients
import OSMatesDomain

struct OutputOptions: ParsableArguments {
    @Flag(help: "Print machine-readable JSON.")
    var json = false

    func printJSON(_ value: some Encodable) throws {
        FileHandle.standardOutput.write(try CommandLineJSON.document(value) + Data("\n".utf8))
    }

    func printLine(_ value: some Encodable) throws {
        FileHandle.standardOutput.write(try CommandLineJSON.line(value) + Data("\n".utf8))
    }
}

// A command that takes --json, whose failures are then the error object on standard error's last line (ADR-0130).
protocol JSONCommand: ParsableCommand {
    var output: OutputOptions { get }
    static var form: JSONForm { get }
}

extension JSONCommand {
    static var form: JSONForm { .value }
}

// A command that exits with statuses beyond `ExitStatus.common`, which api.json lists (ADR-0130).
protocol CommandExitStatuses: ParsableCommand {
    static var exitStatuses: [ExitStatus] { get }
}
