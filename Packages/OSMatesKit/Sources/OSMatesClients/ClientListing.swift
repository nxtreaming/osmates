import Foundation

// What `osmates mcp clients` prints, its clients as JSON or as its table: each client, whether it is installed, and the
// profile of each file's registration.
public struct ClientListing: Equatable, Sendable {
    public struct Client: Encodable, Equatable, Sendable {
        public let id: String
        public let name: String
        // Nil when osmates cannot read the client's files.
        public let installed: Bool?
        public let files: [File]
    }

    public struct File: Encodable, Equatable, Sendable {
        public let path: String
        // Nil when the file has no osmates entry, or osmates cannot read the file.
        public let registered: Registered?
    }

    public struct Registered: Encodable, Equatable, Sendable {
        // full, read-only or operator; the arguments when they name no profile; nil when the entry has no command
        // osmates can read.
        public let profile: String?
        public let thisOSMates: Bool
    }

    public let clients: [Client]

    public init(registrar: ClientRegistrar, executable: String?) {
        clients = registrar.clients.map { client in
            let status = try? registrar.status(of: client)
            let files = client.configurationFiles.map { file in
                let registration = status?.registrations.first { $0.file == file }
                return File(
                    path: Self.display(file, home: registrar.home),
                    registered: registration.map {
                        Registered(
                            profile: $0.command.map(Self.profile(of:)),
                            thisOSMates: $0.command != nil && $0.command?.path == executable)
                    })
            }
            return Client(id: client.id, name: client.name, installed: status?.isInstalled, files: files)
        }
    }

    // One row per file, the client's identity on its first.
    public var table: String {
        var rows = [["ID", "NAME", "INSTALLED", "REGISTERED", "CONFIGURATION"]]
        for client in clients {
            let installed = client.installed.map { $0 ? "yes" : "no" } ?? "?"
            for (index, file) in client.files.enumerated() {
                let registered =
                    if client.installed == nil {
                        "unreadable"
                    } else if let registration = file.registered {
                        (registration.profile ?? "unreadable")
                            + (registration.profile != nil && !registration.thisOSMates ? ", another osmates" : "")
                    } else {
                        "no"
                    }
                let identity = index == 0 ? [client.id, client.name, installed] : ["", "", ""]
                rows.append(identity + [registered, file.path])
            }
        }
        let widths = rows[0].indices.dropLast().map { column in rows.map { $0[column].count }.max() ?? 0 }
        return rows.map { row in
            let padded = zip(row, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }
            return (padded + row.suffix(1)).joined(separator: "  ") + "\n"
        }.joined()
    }

    private static func profile(of command: ServerCommand) -> String {
        let arguments = command.arguments
        if arguments == ["mcp"] {
            return "full"
        }
        if arguments.count == 3, arguments[0] == "mcp", arguments[1] == "--profile" {
            return arguments[2]
        }
        return arguments.joined(separator: " ")
    }

    private static func display(_ file: URL, home: URL) -> String {
        let home = home.standardizedFileURL.path
        let path = file.standardizedFileURL.path
        guard path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }
}
