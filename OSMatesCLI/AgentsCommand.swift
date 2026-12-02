import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain

// The person's view of agents' clients and what they may do (ADR-0077 point 13). Questions are answered in the app.
struct AgentsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agents",
        abstract: "List, allow and revoke what AI agents' programs may do with machines.",
        discussion: """
            OSMates knows an agent by the program that runs `osmates mcp` or `osmates agent`, from its signature. A \
            new one can do nothing until you allow it, in the window OSMates shows when it asks, or here. A profile \
            bounds every session of it, whatever you allow.
            """,
        subcommands: [List.self, Allow.self, Revoke.self, Profile.self],
        defaultSubcommand: List.self)

    struct List: AsyncParsableCommand, JSONCommand {
        // Named, so that --experimental-dump-help gives it as the default subcommand.
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "List the agents' programs OSMates has seen, their grants and the questions open now.")

        @OptionGroup var output: OutputOptions<AgentPermissions>

        func run() async throws {
            let permissions = try await makeService().permissions()
            if output.json {
                try output.printJSON(permissions)
                return
            }
            guard !permissions.clients.isEmpty || !permissions.grants.isEmpty else {
                print("No agent has used OSMates yet.")
                return
            }
            for known in permissions.clients {
                let client = known.client
                print(client.displayName)
                print("  key: \(client.key)")
                if let signer = client.signer {
                    print("  signed by: \(signer)")
                }
                if let reported = client.reportedLine {
                    print("  \(reported)")
                }
                print("  profile: \(known.profile?.rawValue ?? "full, as none is set")")
                for grant in permissions.grants where grant.clientKey == client.key {
                    print("  " + describe(grant, names: permissions.machineNames))
                }
                for made in permissions.creatorAccess where made.client == client.key {
                    print("  " + describe(made, names: permissions.machineNames))
                }
            }
            for question in permissions.questions {
                print(
                    "Open question \(question.id): \(question.client.displayName) asks to \(question.subject.summary).")
            }
        }

        // What making a machine gives its creator, which no grant takes away (ADR-0107 point 5).
        private func describe(_ made: CreatorAccess, names: [VirtualMachineID: String]) -> String {
            let machine = names[made.machine] ?? made.machine.description
            let scopes = made.scopes.sorted().map(\.rawValue).joined(separator: ", ")
            let ends =
                made.origin.map { "what it may do on \(names[$0] ?? $0.description), which it cloned it from" }
                ?? "while it may create machines"
            return "\(machine): \(scopes.isEmpty ? "nothing" : scopes), as it made it, \(ends)"
        }

        private func describe(_ grant: PermissionGrant, names: [VirtualMachineID: String]) -> String {
            let target =
                switch grant.target {
                case .machine(let id): names[id] ?? id.description
                case .newMachines: "new machines"
                }
            let scopes = grant.scopes.sorted().map(\.rawValue).joined(separator: ", ")
            let folders = grant.folders.map { " in \($0.path)\($0.readOnly ? " (read-only)" : "")" }.joined()
            let length =
                switch grant.duration {
                case .session: "for its session"
                case .day: "until \(grant.expiresAt?.formatted(.iso8601) ?? "")"
                case .always: "always"
                }
            let waits = grant.needsConfirmation ? ", waiting for you to allow it again" : ""
            return "\(target): \(scopes.isEmpty ? "nothing" : scopes)\(folders), \(length)\(waits)"
        }
    }

    struct Allow: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Allow an agent's program to use a machine, or to make new ones.",
            discussion: """
                Name the program by the path of its executable, which allows the build there now, even before its \
                first call, or by a key or a name that `osmates agents list` shows; a name several builds share is \
                refused. Scopes: \(AgentScope.allCases.map(\.rawValue).joined(separator: ", ")). \
                A program signed by a team may be allowed always; others for 24 hours at most. --replace takes the \
                place of every grant the program has on the machine, its session's too, as the app's Save does. \
                `guest` names the programs in the machine --vm names, which run `osmates-agent host` there: they may \
                only be allowed snapshots, which covers their reverts and restarts, on that machine. A program called \
                guest is named by its key or its path.
                """)

        @Argument(help: "The program's executable path, name or key.")
        var client: String

        @Option(help: "The machine it may use.")
        var vm: String?

        @Flag(help: "Let it create, clone and run throwaway machines (lifecycle on new machines).")
        var newMachines = false

        @Option(help: "Scopes, separated by commas.")
        var scope: String?

        @Option(help: "A folder of this Mac whose copies do not ask each time; repeat for more.")
        var folder: [String] = []

        @Flag(help: "Copies in the folders may only leave the Mac, not arrive in it.")
        var readOnly = false

        @Option(name: .customLong("for"), help: "24h or always.")
        var duration: String

        @Flag(help: "Replace what the client may do there instead of adding to it.")
        var replace = false

        func validate() throws {
            guard (vm == nil) != !newMachines else { throw ValidationError("Give --vm <machine> or --new-machines.") }
            guard GrantDuration(rawValue: duration) == .day || GrantDuration(rawValue: duration) == .always else {
                throw ValidationError("--for takes 24h or always.")
            }
            if client == GuestClient.name, vm == nil || !folder.isEmpty {
                throw ValidationError("Programs in a machine are allowed on the machine --vm names, with no folders.")
            }
        }

        func run() async throws {
            let scopes: Set<AgentScope> =
                client == GuestClient.name && scope == nil
                ? [.snapshots]
                : newMachines && scope == nil ? [.lifecycle] : try AgentScope.parse(list: scope ?? "")
            let target: GrantRequest.Target = vm.map { .machine($0) } ?? .newMachines
            let folders = folder.map {
                FolderAllowance(path: VirtualMachineCommand.Copy.absolute($0), readOnly: readOnly)
            }
            let grant = try await makeService().grant(
                GrantRequest(
                    client: absoluteIfPath(client), target: target, scopes: scopes, folders: folders,
                    duration: GrantDuration(rawValue: duration) ?? .day, replacing: replace))
            let names = grant.scopes.sorted().map(\.rawValue).joined(separator: ", ")
            print(
                "Allowed \(names) on \(vm ?? "new machines")"
                    + (grant.expiresAt.map { " until \($0.formatted(.iso8601))" } ?? "") + ".")
        }
    }

    struct Revoke: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Take back what an agent's program may do, at its next call.",
            discussion: """
                A name or a path takes it from every build of the program OSMates has seen under it. `guest` takes it \
                from the programs in the machine --vm names, or in every machine.
                """)

        @Argument(help: "The program's executable path, name or key.")
        var client: String

        @Option(help: "Only on this machine.")
        var vm: String?

        @Flag(help: "Only what it may do on new machines.")
        var newMachines = false

        @Option(help: "Only these scopes, separated by commas.")
        var scope: String?

        func validate() throws {
            guard vm == nil || !newMachines else { throw ValidationError("Give --vm or --new-machines, not both.") }
        }

        func run() async throws {
            let target: RevokeRequest.Target = vm.map { .machine($0) } ?? (newMachines ? .newMachines : .everything)
            let count = try await makeService().revoke(
                RevokeRequest(
                    client: absoluteIfPath(client), target: target, scopes: try AgentScope.parse(list: scope ?? "")))
            print(count == 0 ? "Nothing to revoke." : "Revoked \(count) grant\(count == 1 ? "" : "s").")
        }
    }

    struct Profile: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Set the profile that bounds every session of an agent's program, from its next call.",
            discussion: """
                read-only lets it only look, operator use the machines there are, and full also create, clone, delete \
                and run throwaway machines. It bounds its MCP sessions with the narrower of it and their --profile, \
                and its `osmates agent` commands with it alone. A program has full until you set one. Name the \
                program as `osmates agents allow` takes it.
                """)

        @Argument(help: "The program's executable path, name or key.")
        var client: String

        @Argument(help: "read-only, operator or full.")
        var profile: ProfileArgument

        func run() async throws {
            _ = try await makeService().setClientProfile(
                ClientProfileRequest(client: absoluteIfPath(client), profile: profile.profile))
            print("Every session of \(client) is held to \(profile.profile.rawValue) from its next call.")
        }
    }
}

// Keys hold slashes too, so only a file that exists here is taken as a path.
private func absoluteIfPath(_ reference: String) -> String {
    guard reference.contains("/") else { return reference }
    let path = VirtualMachineCommand.Copy.absolute(reference)
    return FileManager.default.fileExists(atPath: path) ? path : reference
}
