import Foundation

public struct ClientRegistrar: Sendable {
    public typealias Runner = @Sendable (_ executable: URL, _ arguments: [String]) throws -> Void

    public let clients: [MCPClient]
    private let searchPath: String
    private let run: Runner

    public init(home: URL, environment: [String: String], run: @escaping Runner = ClientRegistrar.runProcess) {
        clients = MCPClient.catalog(home: home, environment: environment)
        searchPath = environment["PATH"] ?? ""
        self.run = run
    }

    public func client(withID id: String) -> MCPClient? {
        clients.first { $0.id == id || $0.aliases.contains(id) }
    }

    public func status(of client: MCPClient) throws -> ClientStatus {
        let isInstalled = client.markers.contains { FileManager.default.fileExists(atPath: $0.path) }
        var registrations: [Registration] = []
        for file in client.files {
            let document = file.document(try text(of: contents(of: file.url), in: file.url))
            try parsing(file.url) {
                guard try document.entryText(at: file.path) != nil else { return }
                let command = try document.entry(at: file.path).flatMap(file.shape.command(in:))
                registrations.append(Registration(file: file.url, command: command))
            }
        }
        return ClientStatus(client: client, isInstalled: isInstalled, registrations: registrations)
    }

    public func plan(installing command: ServerCommand, in client: MCPClient) throws -> ClientPlan {
        try plan(for: client, command: command)
    }

    public func plan(uninstallingFrom client: MCPClient) throws -> ClientPlan {
        try plan(for: client, command: nil)
    }

    public func apply(_ plan: ClientPlan) throws {
        for change in plan.changes {
            try write(change)
        }
        for (executable, arguments) in plan.commands {
            try run(executable, arguments)
        }
        for directory in plan.removedDirectories where FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    public static func runProcess(_ executable: URL, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw ClientError.commandFailed(
                ([executable.lastPathComponent] + arguments).joined(separator: " "),
                String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func plan(for client: MCPClient, command: ServerCommand?) throws -> ClientPlan {
        guard client.registersThroughClaude else {
            let changes = try client.files.compactMap { try change(to: command.map($0.shape.entry(for:)), in: $0) }
            let caches = command == nil ? client.caches.filter { FileManager.default.fileExists(atPath: $0.path) } : []
            return ClientPlan(client: client, changes: changes, removedDirectories: caches)
        }
        guard let file = client.files.first, let change = try change(to: command.map(file.shape.entry(for:)), in: file)
        else { return ClientPlan(client: client) }
        // Running sessions rewrite ~/.claude.json, so Claude Code's own command edits it.
        guard let claude = executable(named: "claude") else { throw ClientError.commandNotFound("claude") }
        var commands: [[String]] = []
        if change.before != nil {
            commands.append(["mcp", "remove", "-s", "user", "osmates"])
        }
        if let command {
            commands.append([
                "mcp", "add-json", "-s", "user", "osmates", file.shape.entry(for: command).json(indentedBy: nil),
            ])
        }
        let shown = ConfigurationChange(
            file: file.url, before: change.before, after: change.after, backup: nil, original: nil, updated: nil)
        return ClientPlan(client: client, changes: [shown], commands: commands.map { (claude, $0) })
    }

    private func change(to entry: ConfigValue?, in file: ConfigurationFile) throws -> ConfigurationChange? {
        let original = try contents(of: file.url)
        var document = file.document(try text(of: original, in: file.url))
        return try parsing(file.url) {
            let before = try document.entryText(at: file.path)
            if let entry {
                guard try document.entry(at: file.path) != entry else { return nil }
                try document.setEntry(entry, at: file.path)
            } else {
                guard before != nil else { return nil }
                try document.removeEntry(at: file.path)
            }
            return ConfigurationChange(
                file: file.url, before: before, after: try document.entryText(at: file.path),
                backup: original.map { _ in URL(filePath: file.url.path + ".osmates-backup") }, original: original,
                updated: Data(document.text.utf8))
        }
    }

    private func write(_ change: ConfigurationChange) throws {
        guard let updated = change.updated else { return }
        let manager = FileManager.default
        let target = change.file.resolvingSymlinksInPath()
        guard try contents(of: target) == change.original else { throw ClientError.changedSincePlan(change.file) }
        let mode = (try? manager.attributesOfItem(atPath: target.path))?[.posixPermissions] as? Int ?? 0o600
        if let backup = change.backup {
            try? manager.removeItem(at: backup)
            try manager.copyItem(at: target, to: backup)
        }
        let directory = target.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appending(path: ".\(target.lastPathComponent).osmates-\(UUID().uuidString)")
        // Created with its final mode, as the contents can hold secrets.
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(mode))
        guard descriptor >= 0 else { throw ClientError.writeFailed(change.file, String(cString: strerror(errno))) }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: updated)
            try handle.close()
            try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: temporary.path)
            guard rename(temporary.path, target.path) == 0 else {
                throw ClientError.writeFailed(change.file, String(cString: strerror(errno)))
            }
        } catch {
            try? manager.removeItem(at: temporary)
            throw error
        }
    }

    private func contents(of file: URL) throws -> Data? {
        FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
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
        searchPath.split(separator: ":").map { URL(filePath: String($0)).appending(path: name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
