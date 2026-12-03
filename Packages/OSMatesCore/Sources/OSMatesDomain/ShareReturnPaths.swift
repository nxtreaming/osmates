import Foundation

// A return path of a writable share as osmatesd last read it (ADR-0168).
public enum ShareFileMark: Codable, Hashable, Sendable {
    case file(sha256: String, executable: Bool)
    // Past the bytes a scan hashes, or unreadable when it hashed: its size and modification time stand for it.
    case unhashed(size: UInt64, modifiedSeconds: Int64, modifiedNanoseconds: UInt32, executable: Bool)
    // Never followed: the Mac's git or editor follows it to whatever it names.
    case link(target: String)

    // What the audit trail and the events keep of it: a digest, never the content (ADR-0098 point 3).
    public var summary: String {
        switch self {
        case .file(let sha256, let executable): "sha256 \(sha256)" + (executable ? ", executable" : "")
        case .unhashed(let size, let seconds, let nanoseconds, let executable):
            "\(size) bytes, modified \(seconds).\(String(format: "%09u", nanoseconds))"
                + (executable ? ", executable" : "")
        case .link(let target): "link to \(target)"
        }
    }
}

// What a scan bounds, so that a share's size never holds osmatesd long (ADR-0168).
public struct ShareScanLimits: Hashable, Sendable {
    // Files, folders and links listed.
    public var entries: Int
    public var depth: Int
    public var returnPaths: Int
    // A larger file, and every file once the share's hashed bytes reach `hashedBytes`, is marked by size and time.
    public var hashedFile: UInt64
    public var hashedBytes: UInt64
    // A .git/config read for core.hooksPath.
    public var configBytes: UInt64
    // Folders that could not be listed; past them the scan stops.
    public var unreadFolders: Int
    // Subfolders whose names are read for a repository when a share is added.
    public var repositoryFolders: Int

    public init(
        entries: Int = 200_000, depth: Int = 64, returnPaths: Int = 10_000, hashedFile: UInt64 = 16 << 20,
        hashedBytes: UInt64 = 256 << 20, configBytes: UInt64 = 1 << 20, unreadFolders: Int = 64,
        repositoryFolders: Int = 256
    ) {
        self.entries = entries
        self.depth = depth
        self.returnPaths = returnPaths
        self.hashedFile = hashedFile
        self.hashedBytes = hashedBytes
        self.configBytes = configBytes
        self.unreadFolders = unreadFolders
        self.repositoryFolders = repositoryFolders
    }

    public static let standard = ShareScanLimits()
}

// The return paths of one writable share, by their paths relative to its folder as the folder holds them.
public struct ShareScan: Codable, Hashable, Sendable {
    public struct Item: Codable, Hashable, Sendable {
        public var mark: ShareFileMark
        public var groups: [ReturnPathGroup]

        public init(mark: ShareFileMark, groups: [ReturnPathGroup]) {
            self.mark = mark
            self.groups = groups
        }
    }

    public var items: [String: Item]
    // The last path a scan cut short reached, and why it stopped; nil for a scan that saw the whole share.
    public var stoppedAt: String?
    public var leftOut: String?
    // Folders it could not list, whose files it can say nothing of.
    public var unread: [String]
    // Folders holding a .git, "" for the share's own.
    public var repositories: [String]
    // Each repository's core.hooksPath inside the share, and those of the scans before it in the run: a hook stays
    // one when the guest points git elsewhere.
    public var hooksFolders: [String]

    public init(
        items: [String: Item] = [:], stoppedAt: String? = nil, leftOut: String? = nil, unread: [String] = [],
        repositories: [String] = [], hooksFolders: [String] = []
    ) {
        self.items = items
        self.stoppedAt = stoppedAt
        self.leftOut = leftOut
        self.unread = unread
        self.repositories = repositories
        self.hooksFolders = hooksFolders
    }

    // A scan walks each folder's names in the order of their bytes, depth first: the order of their paths' names.
    public static func walksBefore(_ first: String, _ second: String) -> Bool {
        let one = first.split(separator: "/", omittingEmptySubsequences: false)
        let other = second.split(separator: "/", omittingEmptySubsequences: false)
        for (left, right) in zip(one, other) where left != right {
            return left.utf8.lexicographicallyPrecedes(right.utf8)
        }
        return one.count < other.count
    }

    // It listed where the path is: neither past where it stopped nor in a folder it could not list.
    public func saw(_ path: String) -> Bool {
        if let stoppedAt, Self.walksBefore(stoppedAt, path) { return false }
        return !unread.contains { path == $0 || path.hasPrefix($0 + "/") || $0.isEmpty }
    }

    // Added, changed and removed return paths since `before`; what either scan did not see is not told.
    public func changes(since before: ShareScan, share: SharedFolder) -> [ReturnPathChange] {
        let folder = share.folder.path(percentEncoded: false)
        var changes: [ReturnPathChange] = []
        for (path, item) in items {
            guard let earlier = before.items[path] else {
                if before.saw(path) {
                    changes.append(
                        ReturnPathChange(
                            share: share.name, folder: folder, path: path, kind: .added, groups: item.groups,
                            now: item.mark.summary))
                }
                continue
            }
            if earlier.mark != item.mark {
                changes.append(
                    ReturnPathChange(
                        share: share.name, folder: folder, path: path, kind: .changed, groups: item.groups,
                        now: item.mark.summary, before: earlier.mark.summary))
            }
        }
        for (path, earlier) in before.items where items[path] == nil && saw(path) {
            changes.append(
                ReturnPathChange(
                    share: share.name, folder: folder, path: path, kind: .removed, groups: earlier.groups,
                    before: earlier.mark.summary))
        }
        return changes.sorted { Self.walksBefore($0.path, $1.path) }
    }
}

// What a machine's writable shares held of return paths when osmatesd last read them, by their folders: a share
// turned read-only or removed stays until the next comparison, which it may have been written before.
public struct ShareBaseline: Codable, Hashable, Sendable {
    public struct Share: Codable, Hashable, Sendable {
        public var share: SharedFolder
        public var scan: ShareScan

        public init(share: SharedFolder, scan: ShareScan) {
            self.share = share
            self.scan = scan
        }
    }

    public var machine: String
    public var shares: [Share]
    public var takenAt: Date

    public init(machine: String, shares: [Share] = [], takenAt: Date = .now) {
        self.machine = machine
        self.shares = shares
        self.takenAt = takenAt
    }

    public func holds(_ folder: URL) -> Bool {
        let path = folder.standardizedFileURL.path(percentEncoded: false)
        return shares.contains { $0.share.folder.standardizedFileURL.path(percentEncoded: false) == path }
    }
}

// A return path a program in the machine added, changed or removed in a writable share (ADR-0168). `path` is the
// guest's name for it, relative to the share's folder.
public struct ReturnPathChange: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case added, changed, removed
    }

    public var share: String
    public var folder: String
    public var path: String
    public var kind: Kind
    public var groups: [ReturnPathGroup]
    // ShareFileMark's summaries, after and before.
    public var now: String?
    public var before: String?

    public init(
        share: String, folder: String, path: String, kind: Kind, groups: [ReturnPathGroup], now: String? = nil,
        before: String? = nil
    ) {
        self.share = share
        self.folder = folder
        self.path = path
        self.kind = kind
        self.groups = groups
        self.now = now
        self.before = before
    }

    public var macPath: String {
        (folder.hasSuffix("/") ? folder : folder + "/") + path
    }

    // Finder shows a removed file's folder.
    public var shownInFinder: String {
        kind == .removed ? (macPath as NSString).deletingLastPathComponent : macPath
    }
}

// What osmatesd found changed in a machine's writable shares when it compared them again.
public struct ReturnPathReport: Codable, Hashable, Sendable {
    public enum Moment: String, Codable, Hashable, Sendable, CaseIterable {
        // The machine stopped, failed or was suspended, also while osmatesd was away.
        case stop
        case sessionEnd
    }

    public var moment: Moment
    public var changes: [ReturnPathChange]
    // Changes past `listed`, which only their count reaches.
    public var more: Int

    public static let listed = 256

    public init(moment: Moment, changes: [ReturnPathChange], more: Int = 0) {
        self.moment = moment
        self.changes = changes
        self.more = more
    }

    // At most `listed`, in the order given.
    public static func bounded(_ changes: [ReturnPathChange], moment: Moment) -> ReturnPathReport {
        ReturnPathReport(
            moment: moment, changes: Array(changes.prefix(listed)), more: max(0, changes.count - listed))
    }

    public var count: Int {
        changes.count + more
    }

    // One record a file, so that the trail names each (ADR-0098 point 2).
    public var auditLines: [(op: String, detail: [String: AuditValue])] {
        var lines = changes.map { change -> (op: String, detail: [String: AuditValue]) in
            var detail: [String: AuditValue] = [
                "share": AuditValue(change.share), "folder": AuditValue(change.folder),
                "path": AuditValue(change.path), "change": AuditValue(change.kind.rawValue),
                "groups": .texts(change.groups.map(\.rawValue)), "at": AuditValue(moment.rawValue),
            ]
            if let now = change.now {
                detail["now"] = AuditValue(now)
            }
            if let before = change.before {
                detail["before"] = AuditValue(before)
            }
            return ("returnPathChanged", detail)
        }
        if more > 0 {
            lines.append(("returnPathsLeftOut", ["count": AuditValue(more), "at": AuditValue(moment.rawValue)]))
        }
        return lines
    }
}

// core.hooksPath as git reads it from one config file, as git's config.c parses it: sections and keys ignoring case,
// the last value winning, quotes, escapes, continued lines and comments. Includes are not followed, and a file git
// would refuse gives none.
public enum GitConfigFile {
    public static func hooksPath(in bytes: [UInt8]) -> String? {
        value(of: "core", key: "hookspath", in: bytes) ?? nil
    }

    // Nil when the file has no such key, .some(nil) when git would refuse the file.
    static func value(of section: String, key: String, in bytes: [UInt8]) -> String?? {
        var reader = Reader(bytes: bytes[...])
        var current: (name: String, subsection: Bool)?
        var found: String??
        while let byte = reader.next() {
            switch byte {
            case UInt8(ascii: "\n"), UInt8(ascii: " "), UInt8(ascii: "\t"), 0x0B, 0x0C:
                continue
            case UInt8(ascii: "#"), UInt8(ascii: ";"):
                reader.skipLine()
            case UInt8(ascii: "["):
                guard let header = reader.header() else { return .some(nil) }
                current = header
            default:
                guard let (name, value) = reader.entry(first: byte) else { return .some(nil) }
                if let current, !current.subsection, current.name == section, name == key {
                    found = .some(value)
                }
            }
        }
        return found
    }

    private struct Reader {
        var bytes: ArraySlice<UInt8>

        func peek() -> UInt8? { bytes.first }

        // A CR before LF reads as the LF, as git's get_next_char gives it.
        mutating func next() -> UInt8? {
            guard let byte = bytes.popFirst() else { return nil }
            if byte == UInt8(ascii: "\r"), bytes.first == UInt8(ascii: "\n") {
                return bytes.popFirst()
            }
            return byte
        }

        mutating func skipLine() {
            while let byte = next(), byte != UInt8(ascii: "\n") {}
        }

        static func isBlank(_ byte: UInt8) -> Bool {
            byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == 0x0B || byte == 0x0C
                || byte == UInt8(ascii: "\r")
        }

        static func isLetter(_ byte: UInt8) -> Bool {
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
        }

        static func isNameByte(_ byte: UInt8) -> Bool {
            isLetter(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "-")
        }

        // `[core]`, `[remote "origin"]` or the old `[branch.main]`; an entry may follow on its line.
        mutating func header() -> (name: String, subsection: Bool)? {
            var name: [UInt8] = []
            var subsection = false
            while let byte = next() {
                if byte == UInt8(ascii: "]") {
                    return (String(decoding: name, as: UTF8.self).lowercased(), subsection)
                }
                if Self.isBlank(byte) {
                    return extendedHeader(name)
                }
                guard Self.isNameByte(byte) || byte == UInt8(ascii: ".") else { return nil }
                if byte == UInt8(ascii: ".") {
                    subsection = true
                }
                name.append(byte)
            }
            return nil
        }

        // `[section "subsection"]`, whose quotes and escapes git requires.
        private mutating func extendedHeader(_ name: [UInt8]) -> (name: String, subsection: Bool)? {
            while let byte = peek(), Self.isBlank(byte) {
                _ = next()
            }
            guard next() == UInt8(ascii: "\"") else { return nil }
            while let byte = next() {
                switch byte {
                case UInt8(ascii: "\n"): return nil
                case UInt8(ascii: "\\"):
                    guard let escaped = next(), escaped != UInt8(ascii: "\n") else { return nil }
                case UInt8(ascii: "\""):
                    guard next() == UInt8(ascii: "]") else { return nil }
                    return (String(decoding: name, as: UTF8.self).lowercased(), true)
                default: continue
                }
            }
            return nil
        }

        // `name = value`, or `name` alone, which is true.
        mutating func entry(first: UInt8) -> (String, String)? {
            guard Self.isLetter(first) else { return nil }
            var name = [first]
            while let byte = peek(), Self.isNameByte(byte) {
                name.append(byte)
                _ = next()
            }
            while let byte = peek(), byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") {
                _ = next()
            }
            let key = String(decoding: name, as: UTF8.self).lowercased()
            switch next() {
            case nil, UInt8(ascii: "\n"): return (key, "true")
            case UInt8(ascii: "="): return value().map { (key, $0) }
            default: return nil
            }
        }

        // Blanks outside quotes before the value and at its end go; between words each is one space.
        private mutating func value() -> String? {
            var value: [UInt8] = []
            var quoted = false
            var comment = false
            var spaces = 0
            while true {
                guard let byte = next(), byte != UInt8(ascii: "\n") else {
                    return quoted ? nil : String(decoding: value, as: UTF8.self)
                }
                if comment { continue }
                if Self.isBlank(byte), !quoted {
                    if !value.isEmpty { spaces += 1 }
                    continue
                }
                if !quoted, byte == UInt8(ascii: ";") || byte == UInt8(ascii: "#") {
                    comment = true
                    continue
                }
                value += Array(repeating: UInt8(ascii: " "), count: spaces)
                spaces = 0
                switch byte {
                case UInt8(ascii: "\\"):
                    switch next() {
                    case UInt8(ascii: "\n"): continue
                    case UInt8(ascii: "t"): value.append(UInt8(ascii: "\t"))
                    case UInt8(ascii: "b"): value.append(0x08)
                    case UInt8(ascii: "n"): value.append(UInt8(ascii: "\n"))
                    case UInt8(ascii: "\\"): value.append(UInt8(ascii: "\\"))
                    case UInt8(ascii: "\""): value.append(UInt8(ascii: "\""))
                    default: return nil
                    }
                case UInt8(ascii: "\""):
                    quoted.toggle()
                default:
                    value.append(byte)
                }
            }
        }
    }
}
