import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesXPC

// MCP over HTTP on this Mac, with the tokens the person makes for its clients (ADR-0150).
struct RemoteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remote",
        abstract: "Serve OSMates' MCP tools over HTTP on this Mac, with tokens you make for its clients.",
        discussion: """
            While Local is on, OSMates serves MCP over Streamable HTTP at \(LocalListener.url), on this Mac's \
            loopback only. Every request needs a token you made, as `Authorization: Bearer <token>`; a session \
            opened with it is an agent's session like one of `osmates mcp`, held to the token's profile and to what \
            you allow its client. Local is off until you turn it on.
            """,
        subcommands: [Status.self, Change.self, Tokens.self, Token.self, Connections.self],
        defaultSubcommand: Status.self)

    struct Status: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "status", abstract: "Say whether Local is on, where clients connect and how many use it.")

        @OptionGroup var output: OutputOptions<RemoteStatus>

        func run() async throws {
            let status = try await makeService().remoteStatus()
            if output.json {
                try output.printJSON(status)
                return
            }
            print(RemoteCommand.describe(status))
        }
    }

    struct Change: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "set", abstract: "Turn MCP over HTTP on this Mac on or off.",
            discussion: """
                `set local on` listens on \(LocalListener.host):\(LocalListener.port) and nowhere else, so machines \
                and other computers can't reach it. `set local off` closes it and ends its clients' sessions, with \
                their leases.
                """)

        @Argument(help: "What to turn on or off: local.")
        var part: Part

        @Argument(help: "on or off.")
        var state: Switch

        @OptionGroup var output: OutputOptions<RemoteStatus>

        enum Part: String, ExpressibleByArgument, CaseIterable {
            case local
        }

        enum Switch: String, ExpressibleByArgument, CaseIterable {
            case on
            case off
        }

        func run() async throws {
            let service = makeService()
            var settings = try await service.remoteStatus().settings
            switch part {
            case .local: settings.local = state == .on
            }
            let status = try await service.setRemoteSettings(settings)
            if output.json {
                try output.printJSON(status)
                return
            }
            print(RemoteCommand.describe(status))
        }
    }

    struct Tokens: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "tokens", abstract: "List the tokens you made, never their secrets.")

        @OptionGroup var output: OutputOptions<[RemoteToken]>

        func run() async throws {
            let tokens = try await makeService().remoteTokens()
            if output.json {
                try output.printJSON(tokens)
                return
            }
            guard !tokens.isEmpty else {
                print("No token yet. Make one with `osmates remote token create <name>`.")
                return
            }
            for token in tokens {
                print(RemoteCommand.describe(token))
            }
        }
    }

    struct Token: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "token", abstract: "Make or revoke a token for an MCP client.",
            subcommands: [Create.self, Revoke.self])

        struct Create: AsyncParsableCommand, JSONCommand {
            static let configuration = CommandConfiguration(
                abstract: "Make a token for an MCP client on this Mac, and print it once.",
                discussion: """
                    The token is shown this once: OSMates keeps only its SHA-256. Give it to the client as \
                    `Authorization: Bearer <token>`. Its sessions list and may use the tools of --profile, and the \
                    client asks you before it uses a machine, as `osmates mcp`'s clients do. A token works on this \
                    Mac only.
                    """)

            @Argument(help: "A name you know the client by, shown when it asks and in the trail.")
            var name: String

            @Option(help: "The tools its sessions may list and call: read-only, operator or full.")
            var profile = ProfileArgument(.operator)

            @Option(help: "Days until it expires, 1 to 365; without it, it lasts until revoked.")
            var days: Int?

            @OptionGroup var output: OutputOptions<RemoteTokenCreated>

            func run() async throws {
                let created = try await makeService().createRemoteToken(
                    RemoteTokenRequest(name: name, profile: profile.profile, days: days))
                if output.json {
                    try output.printJSON(created)
                    return
                }
                print(created.secret)
                printError(
                    "Token “\(created.token.name)” (\(created.token.id)) for \(LocalListener.url). It is shown only "
                        + "now; OSMates can't show it again.")
            }
        }

        struct Revoke: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Revoke a token; its clients' sessions end at once, with their leases.")

            @Argument(help: "The token's name or id.")
            var token: String

            func run() async throws {
                try await makeService().revokeRemoteToken(token)
                print("Revoked \(token).")
            }
        }
    }

    struct Connections: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "connections", abstract: "List the sessions of MCP clients over HTTP.")

        @OptionGroup var output: OutputOptions<[RemoteConnection]>

        func run() async throws {
            let connections = try await makeService().remoteConnections()
            if output.json {
                try output.printJSON(connections)
                return
            }
            guard !connections.isEmpty else {
                print("No client is connected.")
                return
            }
            for connection in connections {
                let reported = connection.reportedName.map { ", says it is \(GuestText.quoted($0))" } ?? ""
                let waiting = connection.attached ? "" : ", waiting for osmates-remoted"
                print(
                    "\(connection.session): token “\(connection.tokenName)”, \(connection.era.rawValue) MCP, from "
                        + "\(connection.address)\(reported), since \(connection.startedAt.formatted(.iso8601))"
                        + waiting)
            }
        }
    }

    static func describe(_ status: RemoteStatus) -> String {
        guard status.settings.local else {
            return "Local is off. Turn it on with `osmates remote set local on`."
        }
        let tokens = status.tokens == 1 ? "1 token" : "\(status.tokens) tokens"
        let connections = status.connections == 1 ? "1 session" : "\(status.connections) sessions"
        let helper = status.helperRunning ? "" : " osmates-remoted isn't running yet."
        return "Local is on at \(status.url), with \(tokens) and \(connections).\(helper)"
    }

    static func describe(_ token: RemoteToken) -> String {
        let expires = token.expiresAt.map { "expires \($0.formatted(.iso8601))" } ?? "lasts until revoked"
        let used = token.lastUsedAt.map { ", last used \($0.formatted(.iso8601))" } ?? ""
        return "\(token.name) (\(token.id)): \(token.profile.rawValue), \(expires)\(used)"
    }
}
