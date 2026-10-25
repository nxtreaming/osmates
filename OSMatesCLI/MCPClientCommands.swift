import ArgumentParser
import Foundation
import OSMatesClients
import OSMatesDomain
import OSMatesMCP

extension MCPCommand {
    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Register osmates as an MCP server with an AI agent.",
            discussion: """
                Edits the agent's user configuration in place, after copying it to <file>.osmates-backup. Claude \
                Code is registered through its claude command instead. --dry-run shows the change to the osmates \
                entry and nothing else.
                """
        )

        @Argument(help: "The agent, such as claude-code, codex or vscode; `osmates mcp clients` lists them.")
        var client: String

        @Option(help: "The tools the agent may use.", transform: agentProfile)
        var profile = AgentProfile.full

        @Flag(help: "Show the change without making it.")
        var dryRun = false

        func validate() throws {
            _ = try findClient(client, in: makeRegistrar())
        }

        func run() async throws {
            let registrar = makeRegistrar()
            let client = try findClient(client, in: registrar)
            let arguments = profile == .full ? ["mcp"] : ["mcp", "--profile", profile.rawValue]
            let plan = try registrar.plan(
                installing: ServerCommand(path: executablePath(), arguments: arguments), in: client)
            guard !plan.isEmpty else {
                print("osmates is already registered with \(client.name).")
                return
            }
            if try perform(plan, dryRun: dryRun, with: registrar) {
                print("Registered osmates with \(client.name). \(client.nextStep)")
                print(
                    "The first time it uses a machine, OSMates asks you on this Mac. To allow it ahead, run "
                        + "`osmates agents allow <path of its program> --vm <machine> --scope observe,input --for 24h`."
                )
            }
        }
    }

    struct Uninstall: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove osmates from an AI agent's MCP servers.")

        @Argument(help: "The agent; `osmates mcp clients` lists them.")
        var client: String

        @Flag(help: "Show the change without making it.")
        var dryRun = false

        func validate() throws {
            _ = try findClient(client, in: makeRegistrar())
        }

        func run() async throws {
            let registrar = makeRegistrar()
            let client = try findClient(client, in: registrar)
            let plan = try registrar.plan(uninstallingFrom: client)
            guard !plan.isEmpty else {
                print("osmates is not registered with \(client.name).")
                return
            }
            if try perform(plan, dryRun: dryRun, with: registrar) {
                print("Removed osmates from \(client.name). \(client.nextStep)")
            }
        }
    }

    struct Clients: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the AI agents osmates can register with, and the profile each has.")

        func run() async throws {
            let registrar = makeRegistrar()
            let executable = try? executablePath()
            var rows = [["ID", "NAME", "INSTALLED", "REGISTERED", "CONFIGURATION"]]
            for client in registrar.clients {
                let status = try? registrar.status(of: client)
                let installed = status.map { $0.isInstalled ? "yes" : "no" } ?? "?"
                for (index, file) in client.configurationFiles.enumerated() {
                    let registration = status?.registrations.first { $0.file == file }
                    let registered =
                        status == nil ? "unreadable" : registration.map { profile(of: $0.command, executable) } ?? "no"
                    let identity = index == 0 ? [client.id, client.name, installed] : ["", "", ""]
                    rows.append(identity + [registered, display(file)])
                }
            }
            let widths = rows[0].indices.dropLast().map { column in rows.map { $0[column].count }.max() ?? 0 }
            for row in rows {
                let padded = zip(row, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }
                print((padded + row.suffix(1)).joined(separator: "  "))
            }
        }
    }
}

private func makeRegistrar() -> ClientRegistrar {
    ClientRegistrar(
        home: FileManager.default.homeDirectoryForCurrentUser, environment: ProcessInfo.processInfo.environment)
}

private func findClient(_ id: String, in registrar: ClientRegistrar) throws -> MCPClient {
    guard let client = registrar.client(withID: id) else {
        let ids = registrar.clients.map(\.id).joined(separator: ", ")
        throw ValidationError("osmates does not know the client \(id). Choose one of: \(ids).")
    }
    return client
}

private func executablePath() throws -> String {
    guard let executable = Bundle.main.executableURL else { throw ValidationError("The path of osmates is unknown.") }
    return executable.resolvingSymlinksInPath().path
}

// Prints the change to the osmates entry only, as the files hold other servers' secrets.
private func perform(_ plan: ClientPlan, dryRun: Bool, with registrar: ClientRegistrar) throws -> Bool {
    for change in plan.changes {
        print(display(change.file))
        print(change.diff)
    }
    for directory in plan.removedDirectories {
        print("Delete \(display(directory))")
    }
    guard !dryRun else {
        print("Dry run: nothing was changed.")
        return false
    }
    try registrar.apply(plan)
    for case let backup? in plan.changes.map(\.backup) {
        print("The previous file is in \(display(backup)).")
    }
    return true
}

private func profile(of command: ServerCommand?, _ executable: String?) -> String {
    guard let command else { return "unreadable" }
    let arguments = command.arguments
    let profile =
        if arguments == ["mcp"] {
            "full"
        } else if arguments.count == 3, arguments[0] == "mcp", arguments[1] == "--profile" {
            arguments[2]
        } else {
            arguments.joined(separator: " ")
        }
    return command.path == executable ? profile : "\(profile), another osmates"
}

private func display(_ file: URL) -> String {
    (file.path as NSString).abbreviatingWithTildeInPath
}
