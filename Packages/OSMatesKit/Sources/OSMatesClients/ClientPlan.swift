import Foundation

public struct ClientPlan: Sendable {
    public let client: MCPClient
    public let changes: [ConfigurationChange]
    public let removedDirectories: [URL]
    // What runs after the files are written, as Claude Code's `claude mcp` commands.
    public let commands: [(executable: URL, arguments: [String])]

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
    public struct Line: Hashable, Sendable {
        public enum Kind: Hashable, Sendable {
            case unchanged, removed, added
        }

        public let kind: Kind
        public let text: String
    }

    public let file: URL
    public let before: String?
    public let after: String?
    public let backup: URL?
    let original: Data?
    let updated: Data?
    // The file goes: what is removed was all of it, and osmates made it.
    public let deletesFile: Bool
    // The mode of the file's own folder when the write makes it.
    let directoryMode: Int?

    init(
        file: URL, before: String?, after: String?, backup: URL?, original: Data?, updated: Data?,
        deletesFile: Bool = false, directoryMode: Int? = nil
    ) {
        self.file = file
        self.before = before
        self.after = after
        self.backup = backup
        self.original = original
        self.updated = updated
        self.deletesFile = deletesFile
        self.directoryMode = directoryMode
    }

    public var diff: String {
        (Self.lines(of: before).map { "-" + $0 } + Self.lines(of: after).map { "+" + $0 }).joined(separator: "\n")
    }

    // The entry line by line, with only the lines that differ removed or added.
    public var lines: [Line] {
        let old = Self.lines(of: before)
        let new = Self.lines(of: after)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var lines: [Line] = []
        var (oldIndex, newIndex) = (0, 0)
        while oldIndex < old.count || newIndex < new.count {
            if oldIndex < old.count, removed.contains(oldIndex) || newIndex == new.count {
                lines.append(Line(kind: .removed, text: old[oldIndex]))
                oldIndex += 1
            } else if newIndex < new.count, inserted.contains(newIndex) || oldIndex == old.count {
                lines.append(Line(kind: .added, text: new[newIndex]))
                newIndex += 1
            } else {
                lines.append(Line(kind: .unchanged, text: new[newIndex]))
                oldIndex += 1
                newIndex += 1
            }
        }
        return lines
    }

    private static func lines(of text: String?) -> [String] {
        guard var text else { return [] }
        while text.last?.isNewline == true { text.removeLast() }
        return text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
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
