import Foundation

public struct ClientPlan: Sendable {
    public let client: MCPClient
    public let changes: [ConfigurationChange]
    public let removedDirectories: [URL]
    let commands: [(executable: URL, arguments: [String])]

    public var isEmpty: Bool {
        changes.isEmpty && removedDirectories.isEmpty
    }

    init(
        client: MCPClient, changes: [ConfigurationChange] = [], removedDirectories: [URL] = [],
        commands: [(executable: URL, arguments: [String])] = []
    ) {
        self.client = client
        self.changes = changes
        self.removedDirectories = removedDirectories
        self.commands = commands
    }
}

// The osmates entry of one file before and after; the rest of the file never shows, as it can hold secrets.
public struct ConfigurationChange: Sendable {
    public let file: URL
    public let before: String?
    public let after: String?
    public let backup: URL?
    let original: Data?
    let updated: Data?
    // The file goes: what is removed was all of it, and osmates made it.
    public let deletesFile: Bool

    init(
        file: URL, before: String?, after: String?, backup: URL?, original: Data?, updated: Data?,
        deletesFile: Bool = false
    ) {
        self.file = file
        self.before = before
        self.after = after
        self.backup = backup
        self.original = original
        self.updated = updated
        self.deletesFile = deletesFile
    }

    public var diff: String {
        (lines(of: before, marked: "-") + lines(of: after, marked: "+")).joined(separator: "\n")
    }

    private func lines(of text: String?, marked marker: String) -> [String] {
        guard var text else { return [] }
        while text.last?.isNewline == true { text.removeLast() }
        return text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { marker + $0 }
    }
}

public struct ClientStatus: Sendable {
    public let client: MCPClient
    public let isInstalled: Bool
    public let registrations: [Registration]
}

public struct Registration: Equatable, Sendable {
    public let file: URL
    // Nil when the entry is there but osmates cannot read a command from it.
    public let command: ServerCommand?
}
