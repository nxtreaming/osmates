import ArgumentParser
import Foundation
import OSMatesDomain

// How `vm exec` and `run` run their program, as the MCP tools' shared command properties do.
struct ProgramOptions: ParsableArguments {
    enum Architecture: String, ExpressibleByArgument, CaseIterable {
        case arm64, x64

        var guest: GuestArchitecture {
            switch self {
            case .arm64: .arm64
            case .x64: .x64
            }
        }
    }

    @Option(
        help: ArgumentHelp(
            "The guest account to run as. Default: root, or LocalSystem in Windows.",
            discussion: """
                With --desktop, the account expected at the screen. Windows takes an account only with --desktop.
                """))
    var user: String?

    @Option(
        name: .customLong("workdir"),
        help: """
            The working directory. Default: the account's home, C:\\ in Windows, or the user's profile with \
            --desktop.
            """)
    var workingDirectory: String?

    @Option(
        name: .customLong("env"),
        help: ArgumentHelp("Add a variable to the program's environment.", valueName: "name=value"))
    var environment: [String] = []

    @Option(help: "Seconds the program runs before it's killed. Default: no limit.")
    var timeout: Int?

    @Flag(help: "Run as the user signed in at the screen, on their desktop.")
    var desktop = false

    @Option(
        name: .customLong("arch"),
        help: "Which code of a program built for several architectures runs.")
    var architecture: Architecture?

    func validate() throws {
        _ = try variables()
    }

    func variables() throws -> [String: String] {
        var variables: [String: String] = [:]
        for entry in environment {
            guard let separator = entry.firstIndex(of: "=") else {
                throw ValidationError("\"\(entry)\" is not name=value.")
            }
            variables[String(entry[..<separator])] = String(entry[entry.index(after: separator)...])
        }
        return variables
    }

    func request(_ arguments: [String], takesInput: Bool = false) throws -> GuestProcessRequest {
        GuestProcessRequest(
            arguments, environment: try variables(), workingDirectory: workingDirectory, user: user,
            takesInput: takesInput, timeout: timeout.map { .seconds($0) }, runsOnDesktop: desktop,
            architecture: architecture?.guest)
    }
}
