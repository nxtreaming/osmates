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

        @Option(help: "The tools the agent may use.")
        var profile = ProfileArgument(.full)

        @Flag(help: "Show the change without making it.")
        var dryRun = false

        func validate() throws {
            _ = try findClient(client, in: makeRegistrar())
        }

        func run() async throws {
            let registrar = makeRegistrar()
            let client = try findClient(client, in: registrar)
            let plan = try registrar.plan(
                installing: .osmates(path: executablePath(), profile: profile.profile), in: client)
            guard !plan.isEmpty else {
                print("osmates is already registered with \(client.name).")
                return
            }
            if try await perform(plan, dryRun: dryRun, with: registrar) {
                print("Registered osmates with \(client.name). \(nextStep(client))")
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
            if try await perform(plan, dryRun: dryRun, with: registrar) {
                print("Removed osmates from \(client.name). \(nextStep(client))")
            }
        }
    }

    struct Clients: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the AI agents osmates can register with, and the profile each has.")

        @OptionGroup var output: OutputOptions<[ClientListing.Client]>

        func run() async throws {
            let listing = ClientListing(registrar: makeRegistrar(), executable: try? executablePath())
            if output.json {
                try output.printJSON(listing.clients)
                return
            }
            print(listing.table, terminator: "")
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

private func nextStep(_ client: MCPClient) -> String {
    switch client.nextStep {
    case .newSession: "Start a new \(client.name) session."
    case .restart: "Restart \(client.name)."
    case .reloadThenStart: "Reload \(client.name), then start osmates in its list of MCP servers."
    }
}

// Prints the change to the osmates entry only, as the files hold other servers' secrets.
private func perform(_ plan: ClientPlan, dryRun: Bool, with registrar: ClientRegistrar) async throws -> Bool {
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
    try await registrar.apply(plan)
    for case let backup? in plan.changes.map(\.backup) {
        print("The previous file is in \(display(backup)).")
    }
    return true
}

private func display(_ file: URL) -> String {
    (file.path as NSString).abbreviatingWithTildeInPath
}
