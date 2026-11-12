import ArgumentParser
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import OSMatesXPC

// Local's tokens (ADR-0150), This Network's paired Macs (ADR-0151), the browser at the tailnet name (ADR-0174) and cloud
// clients at its Funnel name (ADR-0194).
struct RemoteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remote",
        abstract:
            "Serve OSMates' MCP tools over HTTP on this Mac, pair it with your other Macs, and reach it from a browser.",
        discussion: """
            While Local is on, OSMates serves MCP over Streamable HTTP at \(LocalListener.url), on this Mac's \
            loopback only. Every request needs a token you made, as `Authorization: Bearer <token>`; a session \
            opened with it is an agent's session like one of `osmates mcp`, held to the token's profile and to what \
            you allow its client. While This Network is on, your other Macs pair with this one on port \
            \(DeviceProtocol.port) of its network or your own VPN, see its machines and answer its questions, and an \
            agent there drives its machines with `osmates mcp --mac`. While the tailnet browser is on, a browser in \
            your Tailscale tailnet opens this Mac's tailnet name on port \(TailnetListener.port), signs in with a \
            passkey you add, views and drives its machines, answers its questions and gets them as notifications. \
            While Cloud Clients are on, a cloud MCP client reaches this Mac through your Tailscale Funnel on port \
            \(CloudListener.funnelPort) of its tailnet name, after you sign in with a passkey and allow it on this Mac. \
            All are off until you turn them on.
            """,
        subcommands: subcommands,
        defaultSubcommand: Status.self)

    // A Debug build also plays a paired Mac's view for guest checks (RemoteViewDriver).
    #if DEBUG
        static let subcommands: [any ParsableCommand.Type] = [
            Status.self, Change.self, Tokens.self, Token.self, Connections.self, Devices.self, Pair.self, Unpair.self,
            Key.self, PasskeyCommand.self, Clients.self, RemoteViewDriver.self,
        ]
    #else
        static let subcommands: [any ParsableCommand.Type] = [
            Status.self, Change.self, Tokens.self, Token.self, Connections.self, Devices.self, Pair.self, Unpair.self,
            Key.self, PasskeyCommand.self, Clients.self,
        ]
    #endif

    struct Status: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "status",
            abstract:
                "Say whether Local and This Network are on, where clients connect, the paired Macs and this Mac's key.")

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
            commandName: "set",
            abstract: "Turn MCP over HTTP on this Mac, This Network, the tailnet browser or Cloud Clients on or off.",
            discussion: """
                `set local on` listens on \(LocalListener.host):\(LocalListener.port) and nowhere else, so machines \
                and other computers can't reach it. `set local off` closes it and ends its clients' sessions, with \
                their leases. `set network on` listens on port \(DeviceProtocol.port) of every interface for your \
                paired Macs alone, and announces this Mac as \(DeviceProtocol.serviceType); your machines are shut \
                out before any TLS. `set network off` closes it and ends the paired Macs' sessions. `set tailnet on` \
                asks Tailscale for this Mac's tailnet name and the certificate Tailscale issues for it, then serves \
                HTTPS on port \(TailnetListener.port) of its tailnet addresses; the tailnet must issue HTTPS \
                certificates. `set tailnet off` closes it and signs every browser out, and turns Cloud Clients off. \
                `set cloud-clients on` needs the tailnet browser and Funnel in the tailnet's policy: it listens on \
                \(CloudListener.host):\(CloudListener.port) and adds a funnel from port \(CloudListener.funnelPort) of \
                the tailnet name to it, unless that port serves something else. `set cloud-clients off` removes that \
                funnel and nothing else, and ends the cloud clients' sessions.
                """)

        @Argument(help: "What to turn on or off: local, network, tailnet or cloud-clients.")
        var part: Part

        @Argument(help: "on or off.")
        var state: Switch

        @OptionGroup var output: OutputOptions<RemoteStatus>

        enum Part: String, ExpressibleByArgument, CaseIterable {
            case local
            case network
            case tailnet
            case cloudClients = "cloud-clients"
        }

        enum Switch: String, ExpressibleByArgument, CaseIterable {
            case on
            case off
        }

        func run() async throws {
            let on = state == .on
            let change =
                switch part {
                case .local: RemoteSettingsChange(local: on)
                case .network: RemoteSettingsChange(network: on)
                case .tailnet: RemoteSettingsChange(tailnet: on)
                case .cloudClients: RemoteSettingsChange(cloudClients: on)
                }
            let status = try await makeService().changeRemoteSettings(change)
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
            commandName: "connections",
            abstract: "List the sessions of MCP clients over HTTP and of agents on paired Macs.")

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
                let client = connection.token == nil ? connection.client : "token “\(connection.client)”"
                print(
                    "\(connection.session): \(client), \(connection.era.rawValue) MCP, from "
                        + "\(connection.address)\(reported), since \(connection.startedAt.formatted(.iso8601))"
                        + waiting)
            }
        }
    }

    static func describe(_ status: RemoteStatus) -> String {
        var lines: [String] = []
        if status.settings.local {
            let tokens = status.tokens == 1 ? "1 token" : "\(status.tokens) tokens"
            let connections = status.connections == 1 ? "1 session" : "\(status.connections) sessions"
            let helper = status.helperRunning ? "" : " osmates-remoted isn't running yet."
            lines.append("Local is on at \(status.url), with \(tokens) and \(connections).\(helper)")
        } else {
            lines.append("Local is off. Turn it on with `osmates remote set local on`.")
        }
        if status.settings.network {
            let state =
                status.networkProblem.map { "can't listen: \($0)" }
                ?? (status.networkListening
                    ? "listens on port \(DeviceProtocol.port)" : "starts on port \(DeviceProtocol.port)")
            lines.append(
                "This Network is on and \(state), with \(count(status.pairedMacs, "Mac")) that may connect here.")
        } else {
            lines.append("This Network is off. Turn it on with `osmates remote set network on`.")
        }
        // A Mac that only connects out needs its key too.
        if let key = status.deviceKey {
            if !status.settings.network {
                lines.append("Connections to your paired Macs fail: \(key.reason).")
            }
            lines.append(Key.next(key))
        }
        if status.reachedMacs > 0 {
            lines.append("This Mac reaches \(count(status.reachedMacs, "paired Mac")).")
        }
        if status.settings.tailnet {
            let passkeys = count(status.passkeys, "passkey")
            switch status.tailnet {
            case .serving:
                lines.append("The tailnet browser is on at \(status.tailnet.url ?? ""), with \(passkeys).")
            case .failed(let problem):
                lines.append("The tailnet browser is on but doesn't serve: \(problem.reason).")
            case .off, .starting:
                lines.append("The tailnet browser is on and starts at this Mac's tailnet name.")
            }
        } else {
            lines.append("The tailnet browser is off. Turn it on with `osmates remote set tailnet on`.")
        }
        if status.settings.cloudClients {
            let grants = count(status.cloudGrants, "client")
            switch status.cloud {
            case .serving:
                lines.append("Cloud Clients are on at \(status.cloud.url ?? ""), with \(grants) allowed.")
            case .failed(let problem):
                lines.append("Cloud Clients are on but don't serve: \(problem.reason).")
            case .off, .starting:
                lines.append("Cloud Clients are on and start at this Mac's Funnel name.")
            }
        } else {
            lines.append("Cloud Clients are off. Turn them on with `osmates remote set cloud-clients on`.")
        }
        if let fingerprint = status.fingerprint {
            lines.append("This Mac's key: \(fingerprint.short) (\(fingerprint.hex)).")
        }
        return lines.joined(separator: "\n")
    }

    static func count(_ number: Int, _ noun: String) -> String {
        number == 1 ? "1 \(noun)" : "\(number) \(noun)s"
    }

    struct Devices: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "devices",
            abstract:
                "List the Macs and passkeys that may connect to this one and the Macs this one reaches, with their keys."
        )

        @OptionGroup var output: OutputOptions<RemoteDevices>

        func run() async throws {
            let devices = try await makeService().remoteDevices()
            if output.json {
                try output.printJSON(devices)
                return
            }
            if let fingerprint = devices.thisMac {
                print("This Mac's key: \(fingerprint.short)")
            }
            guard !devices.paired.isEmpty || !devices.reached.isEmpty || !devices.passkeys.isEmpty else {
                print("No Mac or passkey is paired yet. Pair a Mac with `osmates remote pair`.")
                return
            }
            for passkey in devices.passkeys {
                let seen = passkey.lastSeenAt.map { ", last signed in \($0.formatted(.iso8601))" } ?? ""
                let push = passkey.notifications == 0 ? "" : ", \(count(passkey.notifications, "browser")) notified"
                print("\(passkey.name) (\(passkey.id)): a passkey at \(passkey.site)\(seen)\(push)")
            }
            for mac in devices.paired {
                let seen = mac.lastSeenAt.map { ", last seen \($0.formatted(.iso8601))" } ?? ""
                print("\(mac.name) (\(mac.id)): may connect here, key \(mac.fingerprint.short)\(seen)")
            }
            for mac in devices.reached {
                let seen = mac.lastSeenAt.map { ", last reached \($0.formatted(.iso8601))" } ?? ""
                print(
                    "\(mac.name) (\(mac.id)): this Mac reaches it at \(mac.address), key \(mac.fingerprint.short)\(seen)"
                )
            }
        }
    }

    struct Pair: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "pair", abstract: "Pair this Mac with another of yours.",
            discussion: """
                Without --to, this Mac is the host: a pairing window opens for 5 minutes, and once the other Mac \
                connects you type the 6 digits it shows here. With --to, this Mac connects to that one, which must \
                have its window open: it shows the code to type there, then asks you to confirm that the other Mac \
                said it paired with this one. Each Mac then keeps the other's key, and the code is never kept.
                """)

        @Option(help: "The other Mac: a name or an address on your network or VPN, with :port when not 7331.")
        var to: String?

        func run() async throws {
            guard isatty(STDIN_FILENO) != 0 else {
                throw ValidationError("Pairing asks you to type or confirm a code, which needs a terminal.")
            }
            if let to {
                try await pair(to: to)
            } else {
                try await host()
            }
        }

        // The window here; the person types the code the other Mac shows.
        private func host() async throws {
            let service = makeService()
            var status = try await service.openPairingWindow()
            let until = status.expires.map { " until \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
            print(
                "Pairing is open\(until). On the other Mac, choose Connect to a Mac... in Settings > Remote and pick "
                    + "this Mac, or run `osmates remote pair --to <this Mac's name or address>`.")
            while true {
                if let fingerprint = status.askingFingerprint, let name = status.askingName {
                    print(
                        "Type the code \(GuestText.quoted(name)) shows (its key \(fingerprint.short)): ", terminator: ""
                    )
                    guard let typed = readLine(strippingNewline: true) else {
                        try? await service.closePairingWindow()
                        throw ExitCode.failure
                    }
                    switch try await service.typePairingCode(typed) {
                    case .paired(let mac):
                        print("Paired with \(mac.name) (\(mac.id)). Confirm on \(mac.name) that this Mac said so.")
                        return
                    case .wrong(let left):
                        print("That isn't the code. \(count(left, "try")) left.")
                        continue
                    case .ended(let end):
                        printError(end.reason)
                        throw ExitCode.failure
                    }
                }
                if !status.open {
                    printError((status.ended ?? .expired).reason)
                    throw ExitCode.failure
                }
                status = try await service.pairingStatus(after: status.sequence, waiting: .seconds(30))
            }
        }

        // The other Mac's window: this Mac shows the code, then the person confirms what the host said.
        private func pair(to address: String) async throws {
            let (_, socket) = try await makeService().connectRemoteMac(RemoteMacRequest(mac: address, route: .pair))
            let lines = LineSocket(socket, limit: DeviceProtocol.maximumFrame)
            defer { lines.close() }
            for await line in lines.lines {
                guard let progress = try? DeviceFrames.progress(line) else { break }
                switch progress {
                case .code(let code, let host, let fingerprint):
                    print("Type \(code) on \(GuestText.quoted(host)) (its key \(fingerprint.short)).")
                case .hostPaired(let host, let named):
                    print(
                        "Did \(GuestText.quoted(host)) say it paired with \(GuestText.quoted(named))? [y/N] ",
                        terminator: "")
                    let keep = readLine()?.lowercased().hasPrefix("y") == true
                    await lines.send(DeviceFrames.encode(PairingProgress.keep(keep)))
                case .kept(let mac):
                    print(
                        "Paired with \(mac.name) (\(mac.id)). Its machines show in OSMates' library, and `osmates mcp "
                            + "--mac \(GuestText.quoted(mac.name))` drives them.")
                    return
                case .failed(let reason):
                    printError(reason)
                    throw ExitCode.failure
                case .refused(let refusal):
                    throw ServiceError(refusal)
                case .keep:
                    break
                }
            }
            printError("The pairing ended before it was kept.")
            throw ExitCode.failure
        }
    }

    struct Unpair: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "unpair",
            abstract: "Unpair a Mac or remove a passkey, by its name or id as `osmates remote devices` lists it.",
            discussion: """
                A Mac that may connect here loses its connections and its agents' sessions here at once, with their \
                hold on machines, and what you allowed its agents. A Mac this one reaches goes from Remote Macs. A \
                passkey's browsers are signed out and get no more notifications.
                """)

        @Argument(help: "The Mac's or the passkey's name or id.")
        var mac: String

        func run() async throws {
            let device = try await makeService().unpairDevice(mac)
            print("Unpaired \(device.name) (\(device.id)).")
        }
    }

    // This Mac's device key, which the keychain may refuse a build whose signature differs from the one it allows.
    struct Key: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "key", abstract: "Allow this Mac's device key again, or make a new one.",
            discussion: """
                After an update or a build from source, the login keychain may ask before OSMates uses this Mac's \
                device key, and This Network stops and connections to your paired Macs fail until you answer. \
                `key allow` shows the keychain's dialog on this Mac's screen: choose Always Allow, and the key and \
                every pairing stay as they are. `key new` makes a new key when the old one is gone or refused: every \
                paired Mac then pairs again.
                """,
            subcommands: [Allow.self, New.self])

        static func next(_ problem: DeviceKeyProblem) -> String {
            switch problem {
            case .needsPermission:
                "Run `osmates remote key allow` and choose Always Allow in the keychain's dialog on this Mac's screen."
            case .denied:
                "Run `osmates remote key allow` to be asked again, or `osmates remote key new` for a new key, which "
                    + "every paired Mac pairs with again."
            case .missing, .unreadable:
                "Run `osmates remote key new` for a new key, which every paired Mac pairs with again."
            }
        }

        struct Allow: AsyncParsableCommand, JSONCommand {
            static let configuration = CommandConfiguration(
                abstract: "Show the keychain's dialog for this Mac's device key, and listen again once you allow it.")

            @OptionGroup var output: OutputOptions<RemoteStatus>

            func run() async throws {
                if !output.json {
                    printError(
                        "Answer the keychain's dialog on this Mac's screen; Always Allow keeps it from asking again.")
                }
                let status = try await makeService().allowDeviceKey()
                if output.json {
                    try output.printJSON(status)
                    return
                }
                print(RemoteCommand.describe(status))
            }
        }

        struct New: AsyncParsableCommand, JSONCommand {
            static let configuration = CommandConfiguration(
                abstract: "Make a new device key for this Mac; every paired Mac pairs again.",
                discussion: """
                    The Macs that may connect here and those this Mac reaches pin the old key, so each pairing goes \
                    with it, and their sessions here end with their hold on machines. Without --yes, it asks first.
                    """)

            @Flag(help: "Do not ask first.")
            var yes = false

            @OptionGroup var output: OutputOptions<DeviceKeyRenewal>

            func run() async throws {
                // JSON output carries only the result (ADR-0130), so it never asks.
                if !yes, output.json {
                    throw ValidationError(
                        "Pass --yes with --json: a new key unpairs every Mac, and --json asks nothing.")
                }
                let service = makeService()
                if !yes {
                    let devices = try await service.remoteDevices()
                    let macs = devices.paired.count + devices.reached.count
                    guard isatty(STDIN_FILENO) != 0 else {
                        throw ValidationError("Pass --yes to make a new key without a terminal to ask on.")
                    }
                    print(
                        "A new key unpairs \(count(macs, "Mac")), and each pairs with this one again. Make it? [y/N] ",
                        terminator: "")
                    guard readLine()?.lowercased().hasPrefix("y") == true else {
                        print("Nothing changed.")
                        return
                    }
                }
                let renewal = try await service.renewDeviceKey()
                if output.json {
                    try output.printJSON(renewal)
                    return
                }
                for mac in renewal.dropped {
                    print("Unpaired \(mac.name) (\(mac.id)).")
                }
                print(RemoteCommand.describe(renewal.status))
            }
        }
    }

    // A link that adds a passkey, for a phone or a computer in your tailnet (ADR-0174).
    struct PasskeyCommand: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "passkey", abstract: "Add a passkey for a browser in your tailnet.",
            subcommands: [Add.self])

        struct Add: AsyncParsableCommand, JSONCommand {
            static let configuration = CommandConfiguration(
                abstract: "Print a link that adds a passkey; open it on the phone or computer within 10 minutes.",
                discussion: """
                    The tailnet browser must be on and serving. The link works once. Open it in Safari or another \
                    current browser on a device in your tailnet, name the passkey and confirm with Face ID, Touch ID \
                    or the device's code. The passkey belongs to this Mac's tailnet name: a new name needs new \
                    passkeys. `osmates remote unpair <name>` removes one.
                    """)

            @OptionGroup var output: OutputOptions<PasskeyInvite>

            func run() async throws {
                let invite = try await makeService().invitePasskey()
                if output.json {
                    try output.printJSON(invite)
                    return
                }
                print(invite.link)
                print("Open it on the device by \(invite.expiresAt.formatted(date: .omitted, time: .shortened)).")
            }
        }
    }

    // The cloud clients the person allowed: list and revoke (ADR-0194).
    struct Clients: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "clients", abstract: "List the cloud clients you allowed, or revoke one.",
            discussion: """
                A cloud client is one you added as a connector with this Mac's Funnel URL, then allowed after \
                signing in with a passkey on the tailnet page and again on this Mac. Each has the profile you chose. \
                Revoking one ends its sessions with their hold on machines, and its tokens stop working at once.
                """,
            subcommands: [List.self, Revoke.self], defaultSubcommand: List.self)

        struct List: AsyncParsableCommand, JSONCommand {
            static let configuration = CommandConfiguration(
                commandName: "list", abstract: "List the cloud clients you allowed, never their tokens.")

            @OptionGroup var output: OutputOptions<[CloudGrant]>

            func run() async throws {
                let grants = try await makeService().cloudGrants()
                if output.json {
                    try output.printJSON(grants)
                    return
                }
                guard !grants.isEmpty else {
                    print("No cloud client is allowed. Add OSMates as a connector in the client first.")
                    return
                }
                for grant in grants {
                    print(RemoteCommand.describe(grant))
                }
            }
        }

        struct Revoke: AsyncParsableCommand, JSONCommand {
            static let configuration = CommandConfiguration(
                abstract: "Revoke a cloud client; its sessions end at once, with their hold on machines.",
                discussion: "With --json it prints the cloud clients still allowed.")

            @Argument(help: "The client's id, as `osmates remote clients` lists it.")
            var client: String

            @OptionGroup var output: OutputOptions<[CloudGrant]>

            func run() async throws {
                guard let id = CloudGrantID(client) else {
                    throw ValidationError("A cloud client's id is grant- and 12 hexadecimal digits.")
                }
                let service = makeService()
                try await service.revokeCloudGrant(id)
                if output.json {
                    try output.printJSON(try await service.cloudGrants())
                    return
                }
                print("Revoked \(id).")
            }
        }
    }

    static func describe(_ grant: CloudGrant) -> String {
        let used = grant.lastUsedAt.map { ", last used \($0.formatted(.iso8601))" } ?? ""
        return "\(grant.client.shownName) (\(grant.id)): \(grant.profile.rawValue), allowed with "
            + "\(GuestText.quoted(grant.approvedWith)) on \(grant.createdAt.formatted(.iso8601))\(used)"
    }

    static func describe(_ token: RemoteToken) -> String {
        let expires = token.expiresAt.map { "expires \($0.formatted(.iso8601))" } ?? "lasts until revoked"
        let used = token.lastUsedAt.map { ", last used \($0.formatted(.iso8601))" } ?? ""
        return "\(token.name) (\(token.id)): \(token.profile.rawValue), \(expires)\(used)"
    }
}
