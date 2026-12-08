import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain

// Tokens and passwords for services, kept in the Keychain; a machine they are granted to sees only a placeholder,
// which osmatesd replaces on the way to the credential's hosts (ADR-0160).
struct CredentialCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "credential",
        abstract: "Keep tokens and passwords for services in your Keychain, out of your machines.",
        discussion: """
            A credential is a value OSMates keeps in your login Keychain, the hosts it goes to, and where in a \
            request to each: a header with an optional prefix, Basic authentication's password, or a query \
            parameter. A host is an exact name with its port, 443 unless given. The value is read from standard input, \
            or typed at the terminal without echo, and no command or reply shows it again. Changing a credential's \
            hosts takes its value again. A machine a credential is granted to holds only a placeholder, which \
            OSMates replaces with the value on its requests to the credential's hosts.
            """,
        subcommands: [List.self, Add.self, Change.self, Remove.self, Grant.self, Revoke.self, Trust.self],
        defaultSubcommand: List.self)

    struct List: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "List your credentials, their hosts and the machines they are granted to, never their values.")

        @OptionGroup var output: OutputOptions<[CredentialSummary]>

        func run() async throws {
            let credentials = try await makeService().credentials()
            if output.json {
                try output.printJSON(credentials)
                return
            }
            guard !credentials.isEmpty else {
                print("No credential yet. Add one with `osmates credential add <name>`.")
                return
            }
            for line in credentials.flatMap(CredentialCommand.describe) {
                print(line)
            }
        }
    }

    struct Add: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Add a credential, reading its value from standard input or the terminal.",
            discussion: """
                --host hosts take the value in --header, after --prefix if given, or in --query; --basic-host hosts \
                take it as Basic authentication's password, beside the user the program in the machine names. One \
                credential can do both, as Basic on github.com and a header on api.github.com. The value has 8 to \
                8192 bytes, without control characters in a header or Basic.
                """)

        @Argument(help: "Its name: lower-case letters, digits, hyphens and underscores.")
        var name: String

        @OptionGroup var uses: CredentialUseOptions

        @Option(help: "The variable the machine's programs find the placeholder in.")
        var variable: String?

        @OptionGroup var output: OutputOptions<CredentialSummary>

        func validate() throws {
            guard uses.given else { throw ValidationError("Name a host with --host or --basic-host.") }
            _ = try uses.uses()
        }

        func run() async throws {
            let request = CredentialRequest(name: name, uses: try uses.uses(), variable: variable)
            let value = try SecretInput.read(prompt: "Value of \(name): ")
            let summary = try await makeService().addCredential(request, value: value)
            if output.json {
                try output.printJSON(summary)
                return
            }
            print("Added credential \(summary.name).")
        }
    }

    struct Change: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Change a credential's variable, its value, or its hosts with a new value.",
            discussion: """
                Host options replace every host and place of the credential, and read its value again, so that only \
                someone who has it can send it elsewhere. --value reads a new value alone.
                """)

        @Argument(help: "The credential's name.")
        var name: String

        @OptionGroup var uses: CredentialUseOptions

        @Option(help: "A new variable for the placeholder.")
        var variable: String?

        @Flag(help: "Remove the variable.")
        var noVariable = false

        @Flag(help: "Read a new value from standard input or the terminal.")
        var value = false

        @OptionGroup var output: OutputOptions<CredentialSummary>

        func validate() throws {
            if variable != nil, noVariable {
                throw ValidationError("Give --variable or --no-variable, not both.")
            }
            if uses.given {
                _ = try uses.uses()
            }
            guard uses.given || variable != nil || noVariable || value else {
                throw ValidationError("Say what changes: --variable, --no-variable, --value or the hosts.")
            }
        }

        func run() async throws {
            let change = CredentialChange(
                variable: variable.map { .set($0) } ?? (noVariable ? .remove : nil),
                uses: uses.given ? try uses.uses() : nil, value: value || uses.given)
            let secret = change.value ? try SecretInput.read(prompt: "New value of \(name): ") : nil
            let summary = try await makeService().changeCredential(named: name, change, value: secret)
            if output.json {
                try output.printJSON(summary)
                return
            }
            print("Changed credential \(summary.name).")
        }
    }

    struct Remove: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove a credential from the Keychain, revoking it on every machine first.")

        @Argument(help: "The credential's name.")
        var name: String

        @OptionGroup var output: OutputOptions<CredentialSummary>

        func run() async throws {
            let removed = try await makeService().removeCredential(named: name)
            if output.json {
                try output.printJSON(removed)
                return
            }
            let machines = removed.grants.map(\.machine)
            print(
                "Removed credential \(removed.name)"
                    + (machines.isEmpty ? "." : ", revoked on \(machines.joined(separator: ", "))."))
        }
    }

    struct Grant: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Grant a credential to a machine, whose programs see only its placeholder.",
            discussion: """
                The machine's network access must allow each of the credential's hosts, and a machine on \
                Apple Virtualization needs Allowed Destinations Only and can't go Open until the grant is revoked. \
                A grant lasts 24 hours unless --for, --until-stop or --always says otherwise; granting again renews \
                it with the same placeholder. Programs OSMates starts in the machine find the placeholder in the \
                credential's variable, and Node the authority's file in NODE_EXTRA_CA_CERTS.
                """)

        @Argument(help: "The credential's name.")
        var name: String

        @Argument(help: MachineArgument.help)
        var vm: String

        @Option(
            name: .customLong("for"),
            help: ArgumentHelp("How long it lasts, from 1m to 30d, such as 90m, 8h or 7d.", valueName: "duration"))
        var duration: GrantLength?

        @Flag(help: "Until the machine stops; a suspension keeps it.")
        var untilStop = false

        @Flag(help: "Until it is revoked.")
        var always = false

        @Flag(
            help: ArgumentHelp(
                "Clones of the machine keep the grant, whoever makes them; an agent sandbox or an Open clone on "
                    + "Apple Virtualization never does."))
        var withClones = false

        @OptionGroup var output: OutputOptions<CredentialSummary>

        func validate() throws {
            guard [duration != nil, untilStop, always].filter(\.self).count <= 1 else {
                throw ValidationError("Give one of --for, --until-stop and --always.")
            }
        }

        var lifetime: CredentialLifetime {
            if untilStop { return .untilStop }
            if always { return .always }
            return duration.map { .duration(seconds: Int($0.duration.components.seconds)) } ?? .standard
        }

        func run() async throws {
            let summary = try await makeService().grantCredential(
                CredentialGrantRequest(credential: name, machine: vm, lifetime: lifetime, includesClones: withClones))
            if output.json {
                try output.printJSON(summary)
                return
            }
            guard let grant = summary.grants.first(where: { $0.machine == vm || $0.machineID.description == vm }) else {
                print("Granted credential \(summary.name).")
                return
            }
            print(
                "Granted \(summary.name) to \(grant.machine) \(grant.expiry.description): placeholder \(grant.placeholder)"
                    + (summary.variable.map { " in $\($0)" } ?? "") + ".")
        }
    }

    struct Revoke: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Revoke a credential from a machine, or from every machine with --all.",
            discussion: """
                Requests with its placeholder are refused from then on. The authority stays in the machine's trust; \
                `osmates credential trust <vm> --remove` takes it out once no credential is granted there.
                """)

        @Argument(help: "The credential's name.")
        var name: String

        @Argument(help: MachineArgument.help)
        var vm: String?

        @Flag(help: "Revoke it on every machine.")
        var all = false

        @OptionGroup var output: OutputOptions<CredentialSummary>

        func validate() throws {
            guard (vm != nil) != all else { throw ValidationError("Name a machine or give --all.") }
        }

        func run() async throws {
            let summary = try await makeService().revokeCredential(
                named: name, from: vm.map(CredentialRevocation.machine) ?? .all)
            if output.json {
                try output.printJSON(summary)
                return
            }
            print("Revoked \(summary.name)" + (vm.map { " on \($0)." } ?? " on every machine."))
        }
    }

    struct Trust: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Have a running machine trust the OSMates credential authority, or remove it with --remove.",
            discussion: """
                Windows and Linux machines trust the authority by themselves once a credential is granted. A macOS \
                machine keeps it in a file until an administrator approves it: this asks for one at the machine's \
                screen, and waits up to 60 seconds. --remove takes the authority out of the machine's trust, which \
                needs every credential revoked there first, and asks a macOS administrator again.
                """)

        @Argument(help: MachineArgument.help)
        var vm: String

        @Flag(help: "Take the authority out of the machine's trust.")
        var remove = false

        @OptionGroup var output: OutputOptions<GuestTrustState>

        func run() async throws {
            let state = try await makeService().trustCredentialAuthority(on: vm, remove: remove)
            if output.json {
                try output.printJSON(state)
                return
            }
            print(CredentialCommand.describe(state, of: vm))
        }
    }

    // A length of a grant: minutes, hours or days.
    struct GrantLength: ExpressibleByArgument {
        var duration: Duration

        init?(argument: String) {
            guard let unit = argument.last, let count = Int(argument.dropLast()), count > 0 else { return nil }
            let seconds: Int
            switch unit {
            case "m": seconds = count * 60
            case "h": seconds = count * 3600
            case "d": seconds = count * 86400
            default: return nil
            }
            duration = .seconds(seconds)
            guard (CredentialExpiry.shortest...CredentialExpiry.longest).contains(duration) else { return nil }
        }

        var defaultValueDescription: String { "24h" }
    }

    static func describe(_ state: GuestTrustState, of machine: String) -> String {
        switch state {
        case .trusted: "\(machine) trusts OSMates' credential authority."
        case .awaitingApproval:
            "\(machine) holds the authority and waits for an administrator to approve it; run "
                + "`osmates credential trust \(ShellWords.machine(machine))` while someone is at its screen."
        case .removed: "\(machine) no longer trusts OSMates' credential authority."
        case .unavailable(let reason):
            "\(machine) can't trust OSMates' credential authority: \(GuestText.escaped(GuestText.printable(reason)))"
        }
    }

    static func describe(_ credential: CredentialSummary) -> [String] {
        var lines = [
            "\(credential.name): " + credential.uses.map(\.description).joined(separator: "; ")
                + (credential.variable.map { "; in $\($0)" } ?? "")
        ]
        for grant in credential.grants {
            let state =
                grant.active
                ? grant.expiry.description
                : (grant.ended.map { "ended \($0.at.formatted(.iso8601))" } ?? "expired")
            lines.append("  \(grant.machine): \(grant.placeholder), \(state)")
        }
        return lines
    }
}

// The hosts and places of a credential, from the command line.
struct CredentialUseOptions: ParsableArguments {
    @Option(
        help: ArgumentHelp(
            "A host that takes the value in --header or --query; repeat for more.", valueName: "host[:port]"))
    var host: [String] = []

    @Option(help: ArgumentHelp("The header field the value goes in, such as Authorization.", valueName: "field"))
    var header: String?

    @Option(help: ArgumentHelp("What comes before the value in the header, such as \"Bearer \".", valueName: "text"))
    var prefix: String?

    @Option(help: ArgumentHelp("The query parameter the value goes in.", valueName: "parameter"))
    var query: String?

    @Option(
        help: ArgumentHelp(
            "A host that takes the value as Basic authentication's password; repeat for more.",
            valueName: "host[:port]"))
    var basicHost: [String] = []

    var given: Bool {
        !host.isEmpty || !basicHost.isEmpty || header != nil || prefix != nil || query != nil
    }

    func uses() throws -> [CredentialUse] {
        if prefix != nil, header == nil {
            throw ValidationError("--prefix goes with --header.")
        }
        if header != nil, query != nil {
            throw ValidationError("Give --header or --query, not both.")
        }
        let place: CredentialPlace? =
            header.map { .header(field: $0, prefix: prefix) } ?? query.map { .query(parameter: $0) }
        if !host.isEmpty, place == nil {
            throw ValidationError("--host takes --header or --query, which says where the value goes.")
        }
        if host.isEmpty, place != nil {
            throw ValidationError("--header and --query go with --host.")
        }
        var uses: [CredentialUse] = []
        do {
            if let place {
                uses += try host.map { CredentialUse(host: try CredentialHost(parsing: $0), place: place) }
            }
            uses += try basicHost.map { CredentialUse(host: try CredentialHost(parsing: $0), place: .basic) }
            try Credential.validate(uses)
        } catch let error as CredentialError {
            throw ValidationError(error.description)
        }
        return uses
    }
}
