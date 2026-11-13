import Foundation

// A folder of the Mac copied into a machine's guest, whose copy comes back as a git diff (ADR-0082).
public struct WorkspaceRequest: Codable, Hashable, Sendable {
    // An absolute path on the Mac.
    public var folder: String
    // Nil puts the copy in the account's home under the folder's name.
    public var guestPath: String?

    public init(folder: String, guestPath: String? = nil) {
        self.folder = folder
        self.guestPath = guestPath
    }

    public func validate() throws {
        guard SharedFolder.components(of: folder)?.isEmpty == false else {
            throw WorkspaceError.invalidFolder(folder)
        }
        try Self.validate(guestPath: guestPath)
    }

    public static func validate(guestPath: String?) throws {
        guard let guestPath else { return }
        do {
            try GuestFile.validate(path: guestPath)
        } catch {
            throw WorkspaceError.invalidGuestPath(guestPath)
        }
    }

    public static func defaultGuestPath(for system: GuestOperatingSystem, user: String, name: String) -> String {
        switch system {
        case .linux, .freeBSD: (user == "root" ? "/root/" : "/home/\(user)/") + name
        case .macOS: "/Users/\(user)/\(name)"
        case .windows: "C:\\Users\\\(user)\\\(name)"
        }
    }
}

public enum GitObjectFormat: String, Codable, Hashable, Sendable, CaseIterable {
    case sha1, sha256

    public var nameLength: Int {
        switch self {
        case .sha1: 40
        case .sha256: 64
        }
    }

    // The name of no object, which a patch gives the side of a file that does not exist.
    public var nullName: String {
        String(repeating: "0", count: nameLength)
    }
}

// What a machine keeps of its workspace in its configuration; the manifest is in the bundle's workspace folder.
public struct WorkspaceRecord: Codable, Hashable, Sendable {
    // One push's, which a diff's end checks the machine still has.
    public var id: UUID
    public var folder: String
    public var guestPath: String
    public var isGitWorkTree: Bool
    // Why the guest's .git holds no history, as when the repository borrows objects through alternates.
    public var historyLeftOut: String?
    public var commit: String?
    public var objectFormat: GitObjectFormat
    // core.hooksPath at the push, relative to the tree, when it is inside it.
    public var hooksPath: String?
    public var pushedAt: Date
    // The machine's snapshots when the copy went in: a revert to one of them goes back to before it.
    public var snapshotsBefore: [UUID]
    public var files: Int
    public var bytes: UInt64
    public var leftOut: [WorkspaceLeftOut]
    // Why the machine was kept with its workspace's diff not taken (ADR-0082 point 11).
    public var outstanding: String?
    public var lastDiff: WorkspaceDiffSummary?

    public init(
        id: UUID = UUID(), folder: String, guestPath: String, isGitWorkTree: Bool, historyLeftOut: String? = nil,
        commit: String? = nil, objectFormat: GitObjectFormat = .sha1, hooksPath: String? = nil, pushedAt: Date = .now,
        snapshotsBefore: [UUID] = [], files: Int, bytes: UInt64, leftOut: [WorkspaceLeftOut] = [],
        outstanding: String? = nil, lastDiff: WorkspaceDiffSummary? = nil
    ) {
        self.id = id
        self.folder = folder
        self.guestPath = guestPath
        self.isGitWorkTree = isGitWorkTree
        self.historyLeftOut = historyLeftOut
        self.commit = commit
        self.objectFormat = objectFormat
        self.hooksPath = hooksPath
        // config.json keeps whole seconds.
        self.pushedAt = Date(timeIntervalSince1970: pushedAt.timeIntervalSince1970.rounded(.down))
        self.snapshotsBefore = snapshotsBefore
        self.files = files
        self.bytes = bytes
        self.leftOut = leftOut
        self.outstanding = outstanding
        self.lastDiff = lastDiff
    }
}

// A file or a link of the workspace as it went into the guest, by its path below the workspace in `/` form.
public struct WorkspaceEntry: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case file, link
    }

    public var path: String
    public var kind: Kind
    public var executable: Bool
    // A link's are its target's bytes.
    public var size: UInt64
    public var sha256: String
    public var target: String?

    public init(
        path: String, kind: Kind, executable: Bool = false, size: UInt64, sha256: String, target: String? = nil
    ) {
        self.path = path
        self.kind = kind
        self.executable = executable
        self.size = size
        self.sha256 = sha256
        self.target = target
    }
}

// A path the guest's copy changed against the manifest, as the agent reports it.
public struct WorkspaceChange: Codable, Hashable, Sendable {
    public enum Change: String, Codable, Hashable, Sendable, CaseIterable {
        case added, modified, deleted
    }

    public var path: String
    public var change: Change
    // The item the guest has now; for a deletion, the one it had.
    public var kind: WorkspaceEntry.Kind
    public var executable: Bool
    public var size: UInt64
    // A file's that the guest has now; empty for a deletion and a link.
    public var sha256: String
    public var target: String?

    public init(
        path: String, change: Change, kind: WorkspaceEntry.Kind, executable: Bool = false, size: UInt64 = 0,
        sha256: String = "", target: String? = nil
    ) {
        self.path = path
        self.change = change
        self.kind = kind
        self.executable = executable
        self.size = size
        self.sha256 = sha256
        self.target = target
    }

    // A file's bytes follow its record in the agent's stream.
    public var hasBody: Bool {
        change != .deleted && kind == .file
    }
}

public struct WorkspaceLeftOut: Codable, Hashable, Sendable {
    public var path: String
    public var reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }
}

// What a diff found, beside the patch.
public struct WorkspaceReport: Codable, Hashable, Sendable {
    public struct FileChange: Codable, Hashable, Sendable {
        public var path: String
        public var change: WorkspaceChange.Change

        public init(path: String, change: WorkspaceChange.Change) {
            self.path = path
            self.change = change
        }
    }

    public struct ReturnPath: Codable, Hashable, Sendable {
        public var path: String
        public var group: ReturnPathGroup
        public var change: WorkspaceChange.Change

        public init(path: String, group: ReturnPathGroup, change: WorkspaceChange.Change) {
            self.path = path
            self.group = group
            self.change = change
        }
    }

    public struct Link: Codable, Hashable, Sendable {
        public var path: String
        public var target: String
        public var change: WorkspaceChange.Change

        public init(path: String, target: String, change: WorkspaceChange.Change) {
            self.path = path
            self.target = target
            self.change = change
        }
    }

    public struct Collision: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
            case `case`, normalization
        }

        public var paths: [String]
        public var by: Kind

        public init(paths: [String], by: Kind) {
            self.paths = paths
            self.by = by
        }
    }

    public var added: Int
    public var modified: Int
    public var deleted: Int
    // Items the agent looked at in the copy.
    public var scanned: Int
    public var files: [FileChange]
    public var returnPaths: [ReturnPath]
    public var links: [Link]
    // Added or modified files whose mode is 100755.
    public var executables: [String]
    public var leftOut: [WorkspaceLeftOut]
    public var collisions: [Collision]

    public init(
        added: Int = 0, modified: Int = 0, deleted: Int = 0, scanned: Int = 0, files: [FileChange] = [],
        returnPaths: [ReturnPath] = [], links: [Link] = [], executables: [String] = [],
        leftOut: [WorkspaceLeftOut] = [], collisions: [Collision] = []
    ) {
        self.added = added
        self.modified = modified
        self.deleted = deleted
        self.scanned = scanned
        self.files = files
        self.returnPaths = returnPaths
        self.links = links
        self.executables = executables
        self.leftOut = leftOut
        self.collisions = collisions
    }

    public var changes: Int { added + modified + deleted }

    // `hooksPath` is relative to the tree.
    public static func of(
        _ changes: [WorkspaceChange], manifest: [WorkspaceEntry], leftOut: [WorkspaceLeftOut], scanned: Int,
        hooksPath: String?
    ) -> WorkspaceReport {
        var report = WorkspaceReport(scanned: scanned, leftOut: leftOut)
        for change in changes {
            switch change.change {
            case .added: report.added += 1
            case .modified: report.modified += 1
            case .deleted: report.deleted += 1
            }
            report.files.append(FileChange(path: change.path, change: change.change))
            for group in ReturnPathRules.groups(of: change.path, hooksPath: hooksPath) {
                report.returnPaths.append(ReturnPath(path: change.path, group: group, change: change.change))
            }
            if change.kind == .link, let target = change.target, change.change != .deleted {
                report.links.append(Link(path: change.path, target: target, change: change.change))
            }
            if change.change != .deleted, change.kind == .file, change.executable {
                report.executables.append(change.path)
            }
        }
        // The tree the guest has now: what was pushed, less what it deleted, with what it added.
        var paths = Set(manifest.map { Array($0.path.utf8) })
        for change in changes {
            switch change.change {
            case .deleted: paths.remove(Array(change.path.utf8))
            case .added, .modified: paths.insert(Array(change.path.utf8))
            }
        }
        let changed = Set(changes.filter { $0.change != .deleted }.map { Array($0.path.utf8) })
        report.collisions = WorkspaceCollisions.find(paths.map { String(decoding: $0, as: UTF8.self) })
            .filter { collision in collision.paths.contains { changed.contains(Array($0.utf8)) } }
        return report
    }
}

// Where a diff went, kept with the workspace's record.
public struct WorkspaceDiffSummary: Codable, Hashable, Sendable {
    public var patchPath: String
    public var takenAt: Date
    public var changes: Int
    public var returnPaths: Int

    public init(patchPath: String, takenAt: Date = .now, changes: Int, returnPaths: Int) {
        self.patchPath = patchPath
        self.takenAt = Date(timeIntervalSince1970: takenAt.timeIntervalSince1970.rounded(.down))
        self.changes = changes
        self.returnPaths = returnPaths
    }
}

public struct WorkspaceDiffResult: Codable, Hashable, Sendable {
    public var patchPath: String
    public var patchBytes: UInt64
    public var reportPath: String
    public var report: WorkspaceReport

    public init(patchPath: String, patchBytes: UInt64, reportPath: String, report: WorkspaceReport) {
        self.patchPath = patchPath
        self.patchBytes = patchBytes
        self.reportPath = reportPath
        self.report = report
    }

    // A diff's name when none is given, by the machine and the local time.
    public static func defaultName(for machine: String, at date: Date = .now) -> String {
        let time = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
        return String(
            format: "%@-%04d%02d%02d-%02d%02d%02d.patch", machine, time.year ?? 0, time.month ?? 0, time.day ?? 0,
            time.hour ?? 0, time.minute ?? 0, time.second ?? 0)
    }
}

// What a stop of an ephemeral machine does with its workspace (ADR-0082 point 11): takes the diff first, or knows
// that a throwaway run took it, or lets the workspace go with a cancelled run.
public enum WorkspaceAtStop: String, Codable, Hashable, Sendable {
    case take, taken, discard
}

public enum WorkspaceLimits {
    public static let changes = 50_000
    public static let fileBytes: UInt64 = 100 << 20
    public static let totalBytes: UInt64 = 2 << 30
    // A record's header in the agent's stream.
    public static let header = 64 << 10
    public static let pathBytes = 4096
    // The agent keeps within the limits above, so a stream past these is a guest's that never ends.
    public static let streamBytes: UInt64 = 3 << 30
    public static let leftOutBytes = 64 << 20
}

// A path the agent names below the workspace: relative, in `/` form, with no `.git` component (ADR-0082 point 8).
public enum WorkspacePath {
    public static func validate(_ path: String) throws {
        guard !path.isEmpty, path.utf8.count <= WorkspaceLimits.pathBytes, !path.hasPrefix("/"),
            !path.contains("\0")
        else { throw WorkspaceError.invalidPath(GuestText.quoted(path)) }
        for name in path.split(separator: "/", omittingEmptySubsequences: false) {
            guard !["", ".", ".."].contains(name), name.lowercased() != ".git" else {
                throw WorkspaceError.invalidPath(GuestText.quoted(path))
            }
        }
    }
}

// What `git apply` takes, as git's verify_path has it with core.protectHFS and core.protectNTFS on, the Mac's
// defaults: no other spelling of .git as a name, and none of .gitmodules as a link's.
public enum GitApplyPath {
    public static func accepts(_ path: String, isLink: Bool) -> Bool {
        let bytes = Array(path.utf8)
        var starts = [(index: 0, afterSlash: true)]
        for (index, byte) in bytes.enumerated() where byte == slash || byte == backslash {
            starts.append((index + 1, byte == slash))
        }
        for start in starts {
            let rest = bytes[start.index...]
            if isNTFSDotGit(rest) || (isLink && isNTFSDot(rest, "gitmodules", shortPrefix: "gi7eba")) {
                return false
            }
            guard start.afterSlash else { continue }
            let name = String(decoding: rest, as: UTF8.self)
            if isHFSDot(name, "git") || (isLink && isHFSDot(name, "gitmodules")) {
                return false
            }
            let component = String(decoding: rest.prefix { $0 != slash }, as: UTF8.self).lowercased()
            if [".", "..", ".git"].contains(component) || (isLink && component == ".gitmodules") {
                return false
            }
        }
        return true
    }

    private static let slash = UInt8(ascii: "/")
    private static let backslash = UInt8(ascii: "\\")

    private static func lowered(_ byte: UInt8) -> UInt8 {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 32 : byte
    }

    private static func hasPrefix(_ bytes: ArraySlice<UInt8>, _ prefix: some Collection<UInt8>) -> Bool {
        bytes.count >= prefix.count && zip(bytes, prefix).allSatisfy { lowered($0) == $1 }
    }

    // Spaces and periods to the end of the name, which NTFS drops.
    private static func onlySpacesAndPeriods(_ bytes: ArraySlice<UInt8>) -> Bool {
        for byte in bytes {
            if byte == slash || byte == backslash { return true }
            if byte != UInt8(ascii: " "), byte != UInt8(ascii: ".") { return false }
        }
        return true
    }

    // is_ntfs_dotgit: .git or its short name git~1, then spaces, periods or a stream's colon.
    private static func isNTFSDotGit(_ name: ArraySlice<UInt8>) -> Bool {
        let rest: ArraySlice<UInt8>
        if hasPrefix(name, Array(".git".utf8)) {
            rest = name.dropFirst(4)
        } else if hasPrefix(name, Array("git~1".utf8)) {
            rest = name.dropFirst(5)
        } else {
            return false
        }
        for byte in rest {
            if byte == slash || byte == backslash || byte == UInt8(ascii: ":") { return true }
            if byte != UInt8(ascii: " "), byte != UInt8(ascii: ".") { return false }
        }
        return true
    }

    // is_ntfs_dot_generic: the dotted name, its short name of 6 characters and ~1 to ~4, or a fallback short name.
    private static func isNTFSDot(_ name: ArraySlice<UInt8>, _ needle: String, shortPrefix: String) -> Bool {
        let bytes = Array(name)
        let dotted = Array(needle.utf8)
        if bytes.first == UInt8(ascii: "."), hasPrefix(name.dropFirst(), dotted) {
            return onlySpacesAndPeriods(name.dropFirst(dotted.count + 1))
        }
        if hasPrefix(name, dotted.prefix(6)), bytes.count > 7, bytes[6] == UInt8(ascii: "~"),
            (UInt8(ascii: "1")...UInt8(ascii: "4")).contains(bytes[7])
        {
            return onlySpacesAndPeriods(name.dropFirst(8))
        }
        let short = Array(shortPrefix.utf8)
        var sawTilde = false
        var index = 0
        while index < 8 {
            guard index < bytes.count else { return false }
            let byte = bytes[index]
            if sawTilde {
                guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return false }
            } else if byte == UInt8(ascii: "~") {
                index += 1
                guard index < bytes.count, (UInt8(ascii: "1")...UInt8(ascii: "9")).contains(bytes[index]) else {
                    return false
                }
                sawTilde = true
            } else if index >= 6 || byte & 0x80 != 0 || lowered(byte) != short[index] {
                return false
            }
            index += 1
        }
        return onlySpacesAndPeriods(name.dropFirst(8))
    }

    // is_hfs_dot_generic: the dotted name, ignoring case and the code points HFS+ ignores.
    private static func isHFSDot(_ name: String, _ needle: String) -> Bool {
        var scalars = name.unicodeScalars.lazy.filter { !hfsIgnored.contains($0.value) }.makeIterator()
        guard scalars.next() == "." else { return false }
        for expected in needle.unicodeScalars {
            guard let scalar = scalars.next(), scalar.isASCII,
                lowered(UInt8(scalar.value)) == UInt8(expected.value)
            else { return false }
        }
        guard let next = scalars.next() else { return true }
        return next == "/"
    }

    private static let hfsIgnored: Set<UInt32> = [
        0x200C, 0x200D, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x206A, 0x206B, 0x206C, 0x206D, 0x206E,
        0x206F, 0xFEFF,
    ]
}

public enum WorkspaceError: Error, Equatable, Sendable {
    case invalidFolder(String)
    case invalidGuestPath(String)
    case invalidPath(String)
    case brokenStream(String)
}

// The guest's paths and its list of changes are its words; the rest checks what was asked (ADR-0102).
extension WorkspaceError: CustomStringConvertible, HostTextConvertible {
    public var text: HostText {
        switch self {
        case .invalidFolder(let path):
            "\"\(host: path)\" is not a folder for a workspace: give an absolute path, without . or .. or a slash at "
                + "its end."
        case .invalidGuestPath(let path):
            "\"\(host: path)\" is not a guest path for a workspace: give an absolute path."
        case .invalidPath(let path):
            "The guest named \(guest: path) in the workspace, which is not a relative path inside it."
        case .brokenStream(let reason):
            "The guest's list of changes is broken: \(guest: reason)"
        }
    }

    public var description: String {
        text.description
    }
}

// The guest's .git gets a configuration of OSMates' own, from the keys of the Mac's that a guest needs and none that
// runs a program, holds a credential or names the Mac's person (ADR-0082 point 6).
public enum GitConfigTemplate {
    public struct Entry: Hashable, Sendable {
        public var key: String
        public var value: String?

        public init(key: String, value: String?) {
            self.key = key
            self.value = value
        }
    }

    // `git config --list -z`: key, newline, value and NUL; a boolean without a value is its key alone.
    public static func entries(fromList data: Data) -> [Entry] {
        data.split(separator: 0, omittingEmptySubsequences: true).map { item in
            let text = String(decoding: item, as: UTF8.self)
            guard let newline = text.firstIndex(of: "\n") else { return Entry(key: text, value: nil) }
            return Entry(key: String(text[..<newline]), value: String(text[text.index(after: newline)...]))
        }
    }

    // `submoduleWorkTree` is a submodule's core.worktree, from its git folder to its work tree in the guest.
    public static func forGuest(
        _ system: GuestOperatingSystem, from entries: [Entry], submoduleWorkTree: String? = nil
    ) -> String {
        var sections: [(header: String, lines: [String])] = []
        func add(_ section: String, _ subsection: String?, _ name: String, _ value: String) {
            let header = subsection.map { "[\(section) \"\(quotedSubsection($0))\"]" } ?? "[\(section)]"
            let line = "\t\(name) = \(quotedValue(value))"
            if let index = sections.firstIndex(where: { $0.header == header }) {
                sections[index].lines.append(line)
            } else {
                sections.append((header, [line]))
            }
        }
        let version = entries.last { $0.key == "core.repositoryformatversion" }?.value ?? "0"
        add("core", nil, "repositoryformatversion", version == "1" ? "1" : "0")
        add("core", nil, "bare", "false")
        add("core", nil, "logallrefupdates", "true")
        let (filemode, symlinks, ignorecase, precompose) =
            switch system {
            case .linux, .freeBSD: ("true", "true", "false", "false")
            case .macOS: ("true", "true", "true", "true")
            case .windows: ("false", "false", "true", "false")
            }
        add("core", nil, "filemode", filemode)
        add("core", nil, "symlinks", symlinks)
        add("core", nil, "ignorecase", ignorecase)
        add("core", nil, "precomposeunicode", precompose)
        if let submoduleWorkTree {
            add("core", nil, "worktree", submoduleWorkTree)
        }
        for entry in entries {
            guard let (section, subsection, name) = parse(entry.key), let value = entry.value else { continue }
            switch (section, subsection, name) {
            case ("extensions", nil, "objectformat"), ("extensions", nil, "refstorage"),
                ("extensions", nil, "partialclone"):
                add(section, nil, name, value)
            case ("remote", .some, "url"), ("submodule", .some, "url"):
                add(section, subsection, name, withoutUserInformation(value))
            case ("remote", .some, "fetch"), ("remote", .some, "promisor"), ("remote", .some, "partialclonefilter"),
                ("branch", .some, "remote"), ("branch", .some, "merge"), ("submodule", .some, "active"):
                add(section, subsection, name, value)
            default:
                continue
            }
        }
        return sections.map { ([$0.header] + $0.lines).joined(separator: "\n") + "\n" }.joined()
    }

    // Section and name as git lowers them, and the subsection as written.
    static func parse(_ key: String) -> (String, String?, String)? {
        guard let first = key.firstIndex(of: "."), let last = key.lastIndex(of: ".") else { return nil }
        let section = String(key[..<first]).lowercased()
        let name = String(key[key.index(after: last)...]).lowercased()
        let subsection = first == last ? nil : String(key[key.index(after: first)..<last])
        return (section, subsection, name)
    }

    // Tokens go in an http(s) or ftp(s) URL's user information and passwords in any; an ssh login name stays.
    public static func withoutUserInformation(_ url: String) -> String {
        guard let schemeEnd = url.range(of: "://") else { return url }
        let scheme = url[..<schemeEnd.lowerBound].lowercased()
        let rest = url[schemeEnd.upperBound...]
        let authorityEnd = rest.firstIndex { "/?#".contains($0) } ?? rest.endIndex
        let authority = rest[..<authorityEnd]
        guard let at = authority.lastIndex(of: "@") else { return url }
        let user = authority[..<at]
        let keepsLogin = !["http", "https", "ftp", "ftps"].contains(scheme) && !user.contains(":")
        let host = authority[authority.index(after: at)...]
        let prefix = url[..<schemeEnd.upperBound]
        return String(prefix) + (keepsLogin ? String(user) + "@" : "") + String(host) + String(rest[authorityEnd...])
    }

    static func quotedValue(_ value: String) -> String {
        var quoted = "\""
        for character in value {
            switch character {
            case "\\": quoted += "\\\\"
            case "\"": quoted += "\\\""
            case "\n": quoted += "\\n"
            case "\t": quoted += "\\t"
            case "\u{8}": quoted += "\\b"
            default: quoted.append(character)
            }
        }
        return quoted + "\""
    }

    static func quotedSubsection(_ name: String) -> String {
        name.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"").replacing("\n", with: "")
    }
}
