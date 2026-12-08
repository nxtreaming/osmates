import Foundation
import OSMatesProcess

public struct ClientRegistrar: Sendable {
    public typealias Runner =
        @Sendable (_ executable: URL, _ arguments: [String], _ environment: [String: String]) async throws -> Void

    // Where Claude Code's installer, Homebrew and npm put `claude`, after the PATH (ADR-0107 point 2).
    public static func installerFolders(home: URL) -> [URL] {
        [home.appending(path: ".local/bin"), URL(filePath: "/opt/homebrew/bin"), URL(filePath: "/usr/local/bin")]
    }

    public static let commandLimit = Duration.seconds(60)

    let home: URL
    private let environment: [String: String]
    private let searchFolders: [URL]
    private let run: Runner

    // `searchFolders` nil searches the PATH, then the installers' folders.
    public init(
        home: URL, environment: [String: String], searchFolders: [URL]? = nil,
        run: @escaping Runner = { try await ClientRegistrar.runProcess($0, $1, environment: $2) }
    ) {
        self.home = home
        self.environment = environment
        self.searchFolders =
            searchFolders
            ?? (environment["PATH"] ?? "").split(separator: ":").map { URL(filePath: String($0)) }
            + Self.installerFolders(home: home)
        self.run = run
    }

    // Read each time, as the files a client uses can move while the app runs, such as with `hermes profile use`.
    public var clients: [MCPClient] {
        MCPClient.catalog(home: home, environment: environment)
    }

    public func client(withID id: String) -> MCPClient? {
        clients.first { $0.id == id || $0.aliases.contains(id) }
    }

    // A path with `~` for the home it plans for, as the command line and the app show it.
    public func display(_ file: URL) -> String {
        DisplayPath.abbreviated(file, home: home)
    }

    public func status(of client: MCPClient) throws -> ClientStatus {
        let isInstalled = client.markers.contains { FileManager.default.fileExists(atPath: $0.path) }
        var registrations: [Registration] = []
        for file in client.files {
            let document = file.document(try text(of: contents(of: file.url), in: file.url))
            try parsing(file.url) {
                guard try document.entryText(at: file.path) != nil else { return }
                let entry = try document.entry(at: file.path)
                guard entry.map(file.shape.isTurnedOff) != true else { return }
                registrations.append(Registration(file: file.url, command: entry.flatMap(file.shape.command(in:))))
            }
        }
        return ClientStatus(isInstalled: isInstalled, registrations: registrations)
    }

    public func plan(installing command: ServerCommand, in client: MCPClient) throws -> ClientPlan {
        try plan(for: client, command: command, named: command.name, mac: command.mac)
    }

    // The local server's entry, or the `osmates mcp --mac` entry of `mac`.
    public func plan(uninstallingFrom client: MCPClient, mac: String? = nil) throws -> ClientPlan {
        try plan(
            for: client, command: nil, named: mac.map(ServerCommand.entryName(mac:)) ?? ServerCommand.entryName,
            mac: mac)
    }

    // A file changed since the plan is not written; a command runs with its own folder first on the PATH and the home
    // the plan read, so an npm script's `env node` resolves and it edits the file the plan showed.
    public func apply(_ plan: ClientPlan) async throws {
        for change in plan.changes {
            try write(change)
        }
        for (executable, arguments) in plan.commands {
            try Task.checkCancellation()
            try await run(executable, arguments, childEnvironment(for: executable))
        }
        for directory in plan.removedDirectories where FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    // An app opened from the Finder has launchd's PATH, which holds none of the installers' folders.
    func childEnvironment(for executable: URL) -> [String: String] {
        var environment = environment
        let folders =
            [executable.deletingLastPathComponent().path] + searchFolders.map(\.path)
            + (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        var seen = Set<String>()
        environment["PATH"] = folders.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        environment["HOME"] = home.path
        return environment
    }

    // What the program printed, standard error among it in the order it came, up to 64 KiB.
    static let outputKept = 64 << 10

    // Ends the program, and says so, once it passes `limit` or the task is cancelled. The command is named by its
    // first words: the rest is the server's entry, which the plan showed.
    public static func runProcess(
        _ executable: URL, _ arguments: [String], environment: [String: String], limit: Duration = commandLimit
    ) async throws {
        let command = ToolFailure.command([executable.lastPathComponent] + arguments.prefix(2))
        let ran: ChildProcess.Ran
        do {
            ran = try await ChildProcess.run(
                executable, arguments, environment: environment, errorsInOutput: true, keeping: outputKept,
                within: limit)
        } catch var failure as ToolFailure {
            failure.command = command
            throw ClientError.commandFailed(failure)
        }
        if let failure = ToolFailure(command: command, ran: ran, within: limit) {
            throw ClientError.commandFailed(failure)
        }
    }

    private func plan(for client: MCPClient, command: ServerCommand?, named name: String, mac: String?) throws
        -> ClientPlan
    {
        guard client.registersThroughClaude else {
            let changes = try client.files.compactMap {
                try change(to: command.map($0.shape.entry(for:)), in: $0, at: $0.path(named: name), mac: mac)
            }
            // A client keeps a server's tools in a folder named as the server.
            let caches =
                command == nil
                ? client.caches.map { $0.deletingLastPathComponent().appending(path: name) }
                    .filter { FileManager.default.fileExists(atPath: $0.path) } : []
            return ClientPlan(changes: changes, removedDirectories: caches)
        }
        guard let file = client.files.first,
            let change = try change(
                to: command.map(file.shape.entry(for:)), in: file, at: file.path(named: name), mac: mac)
        else { return ClientPlan() }
        // Running sessions rewrite ~/.claude.json, so Claude Code's own command edits it.
        guard let claude = executable(named: "claude") else { throw ClientError.commandNotFound("claude") }
        var commands: [[String]] = []
        if change.before != nil {
            commands.append(["mcp", "remove", "-s", "user", name])
        }
        if let command {
            commands.append([
                "mcp", "add-json", "-s", "user", name, file.shape.entry(for: command).json(indentedBy: nil),
            ])
        }
        let shown = ConfigurationChange(
            file: file.url, before: change.before, after: change.after, backup: nil, original: nil, updated: nil)
        return ClientPlan(changes: [shown], commands: commands.map { (claude, $0) })
    }

    private func change(to entry: ConfigValue?, in file: ConfigurationFile, at path: [String], mac: String?) throws
        -> ConfigurationChange?
    {
        if entry != nil, let profile = file.missingProfile {
            throw ClientError.missingProfile(profile)
        }
        let original = try contents(of: file.url)
        var document = file.document(try text(of: original, in: file.url))
        return try parsing(file.url) {
            let before = try document.entryText(at: path)
            if let mac, before != nil {
                let registered = try document.entry(at: path).flatMap(file.shape.command(in:))?.mac
                guard registered == mac else {
                    throw ClientError.otherMacsEntry(file.url, name: path.last ?? "", mac: registered)
                }
            }
            if let entry {
                let current = try document.entry(at: path)
                if file.shape.keepsOtherMembers, case .object = current {
                    let differing = entry.leaves.filter { leaf in
                        leaf.path.reduce(current) { $0?[$1] } != leaf.value
                    }
                    guard !differing.isEmpty else { return nil }
                    for leaf in differing {
                        try document.setEntry(leaf.value, at: path + leaf.path)
                    }
                } else {
                    guard current != entry else { return nil }
                    try document.setEntry(entry, at: path)
                }
            } else {
                guard before != nil else { return nil }
                try document.removeEntry(at: path)
            }
            return ConfigurationChange(
                file: file.url, before: before, after: try document.entryText(at: path),
                backup: original.map { _ in URL(filePath: file.url.path + ".osmates-backup") }, original: original,
                updated: Data(document.text.utf8), directoryMode: file.directoryMode)
        }
    }

    private func write(_ change: ConfigurationChange) throws {
        try ConfigurationFileWriter(directoryMode: change.directoryMode).apply(change)
    }

    private func contents(of file: URL) throws -> Data? {
        try ConfigurationFileWriter.contents(of: file)
    }

    private func text(of data: Data?, in file: URL) throws -> String {
        guard let data else { return "" }
        guard let text = String(validating: data, as: UTF8.self) else {
            throw ClientError.malformedFile(file, "it is not UTF-8 text.")
        }
        return text
    }

    private func parsing<Result>(_ file: URL, _ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch let error as SyntaxError {
            throw ClientError.malformedFile(file, "line \(error.line): \(error.reason).")
        }
    }

    private func executable(named name: String) -> URL? {
        searchFolders.map { $0.appending(path: name) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
