import Foundation

// A folder of the Mac that a machine's guest sees under its share drive or mount point, by name (ADR-0043,
// ADR-0082).
public struct SharedFolder: Codable, Hashable, Sendable {
    public static let maximumNameLength = 64
    public static let limit = 64
    // Every machine has one virtio-fs device with this tag, which Windows shows as the share drive's label and Linux
    // and macOS mount at their mount point.
    public static let tag = "osmates"

    public var name: String
    public var folder: URL
    public var readOnly: Bool
    // The Mac's changes to a writable share reach the guest's watchers (ADR-0082).
    public var events: Bool

    public init(name: String, folder: URL, readOnly: Bool = false, events: Bool = true) {
        self.name = name
        self.folder = folder
        self.readOnly = readOnly
        self.events = events
    }

    // What the guest's mount shows of it, as ShareGeneration counts it: its name, folder and whether it is read-only.
    public func isMounted(as other: SharedFolder) -> Bool {
        name == other.name && readOnly == other.readOnly
            && folder.standardizedFileURL.path(percentEncoded: false)
                == other.folder.standardizedFileURL.path(percentEncoded: false)
    }

    // The daemon checks the path only and never opens it, so that macOS asks the worker, which opens it, once.
    public func validate() throws {
        try Self.validate(name: name)
        let path = folder.path(percentEncoded: false)
        guard folder.isFileURL, Self.components(of: path)?.isEmpty == false else {
            throw SharedFolderError.invalidFolder(path)
        }
    }

    // The names of an absolute path without `.`, `..`, an empty name or a slash at its end, read without looking at
    // the disk, which would put /tmp for /private/tmp.
    public static func components(of path: String) -> [String]? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        guard path != "/" else { return [] }
        let names = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return names.allSatisfy { !["", ".", ".."].contains($0) } ? names : nil
    }

    // A name Windows takes for a folder: letters, digits, spaces, - _ and ., no space or dot at either end, and no
    // device name, as a name with an extension is one too. Counted in Unicode scalars, and within FUSE's NAME_MAX in
    // UTF-8, as combining marks would make one letter of hundreds of bytes.
    public static func validate(name: String) throws {
        let allowed = { (character: Character) in
            character.isLetter || character.isNumber || " -_.".contains(character)
        }
        let stem = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        guard (1...maximumNameLength).contains(name.unicodeScalars.count), name.utf8.count <= 255,
            name.allSatisfy(allowed),
            name.first != " ", name.last != " ", name.first != ".",
            name.last != ".", !WindowsFileName.devices.contains(stem.uppercased())
        else { throw SharedFolderError.invalidName(name) }
    }

    // Whether one folder is the other or holds it, ignoring case as APFS does by default.
    public func overlaps(_ folder: URL) -> Bool {
        Self.overlap(self.folder, folder)
    }

    public static func overlap(_ first: URL, _ second: URL) -> Bool {
        let one = first.path(percentEncoded: false).split(separator: "/").map { $0.lowercased() }
        let other = second.path(percentEncoded: false).split(separator: "/").map { $0.lowercased() }
        return one.starts(with: other) || other.starts(with: one)
    }

    public static func validate(_ shares: [SharedFolder]) throws {
        guard shares.count <= limit else { throw SharedFolderError.tooMany(shares.count) }
        for (index, share) in shares.enumerated() {
            try share.validate()
            for earlier in shares[..<index] {
                if earlier.name.lowercased() == share.name.lowercased() {
                    throw SharedFolderError.duplicateName(share.name)
                }
                if earlier.overlaps(share.folder) {
                    throw SharedFolderError.overlapping(earlier.name, share.name)
                }
            }
        }
    }

    // The guest is untrusted: a share of OSMates' own folders hands it every machine's disks, its own among them, the
    // firmware and disks new machines start from, or the audit trail (ADR-0098 point 12).
    public static func validate(_ shares: [SharedFolder], outside protected: [URL]) throws {
        for share in shares where protected.contains(where: { overlap(share.folder, $0) }) {
            throw SharedFolderError.protectedFolder(share.folder.path(percentEncoded: false))
        }
    }
}

// What the guest sees of a share while its machine runs: nothing, with the reason, when the worker could not open its
// folder.
public struct ShareStatus: Codable, Hashable, Sendable {
    public var share: SharedFolder
    public var problem: String?
    // Where the guest sees it, once its agent has mounted the share device with it (ADR-0082).
    public var guestPath: String?
    // Why the guest has no mount of it yet: its agent failed to mount, or has not answered.
    public var unmounted: String?
    // Why the Mac's changes to it no longer reach the guest's watchers.
    public var eventsOff: String?

    public init(
        share: SharedFolder, problem: String? = nil, guestPath: String? = nil, unmounted: String? = nil,
        eventsOff: String? = nil
    ) {
        self.share = share
        self.problem = problem
        self.guestPath = guestPath
        self.unmounted = unmounted
        self.eventsOff = eventsOff
    }
}

// The served shares as the guest's mount knows them: the agent mounts the device again when it differs from the one
// it mounted with (ADR-0082). Only a change has to show, so a 64-bit FNV-1a of the shares in name order does.
public enum ShareGeneration {
    public static func of(_ shares: [SharedFolder]) -> String {
        let text = shares.sorted { $0.name.lowercased() < $1.name.lowercased() }
            .map { "\($0.name)\u{0}\($0.folder.standardizedFileURL.path(percentEncoded: false))\u{0}\($0.readOnly)\n" }
            .joined()
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }
}

public enum SharedFolderError: Error, Equatable, Sendable {
    case invalidName(String)
    case invalidFolder(String)
    case duplicateName(String)
    case overlapping(String, String)
    case protectedFolder(String)
    case tooMany(Int)
    case noSuchShare(String)
}

extension SharedFolderError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidName(let name):
            "\"\(name)\" is not a valid share name: use 1 to \(SharedFolder.maximumNameLength) letters, digits, "
                + "spaces, hyphens, underscores and dots, not starting or ending with a space or a dot, and not a "
                + "Windows device name such as CON or LPT1."
        case .invalidFolder(let path):
            "\"\(path)\" is not a folder to share: give an absolute path, without . or .. or a slash at its end."
        case .duplicateName(let name):
            "The machine already has a share named \"\(name)\"; names are told apart ignoring case."
        case .overlapping(let first, let second):
            "The folders of shares \"\(first)\" and \"\(second)\" overlap: share either one folder or the other."
        case .protectedFolder(let path):
            "\(path) is or holds OSMates' own files, its machines' disks and firmware and its audit trail among them, "
                + "which a guest must not reach; share another folder."
        case .tooMany(let count):
            "\(count) shares are more than the \(SharedFolder.limit) a machine can have."
        case .noSuchShare(let name):
            "The machine has no share named \"\(name)\"."
        }
    }
}

// Paths inside the shares a machine's guest sees, as the Mac and the guest name them: a file in a share crosses as its
// path, not as a copy (ADR-0043), and a Mac's change is replayed at its path (ADR-0082).
public struct SharePaths: Hashable, Sendable {
    // Where the agent mounts the share device in Linux and macOS (ADR-0082).
    public static let linuxRoot = "/mnt/osmates"
    public static let macOSRoot = "/Volumes/osmates"

    public var shares: [SharedFolder]
    // Where the guest mounted the share device: a Windows drive's root, such as Z:\, or a mount point above.
    public var guestRoot: String

    public init(shares: [SharedFolder], guestRoot: String) {
        self.shares = shares
        self.guestRoot = guestRoot
    }

    public static func mountPoint(for system: GuestOperatingSystem) -> String? {
        switch system {
        case .linux: linuxRoot
        case .macOS: macOSRoot
        case .windows, .freeBSD: nil
        }
    }

    // The share that holds a share's folder or a Mac path inside it, and the guest's name for it. Nil outside the
    // shares, and for a name Windows cannot hold, which the guest sees but cannot open. The caller checks that no
    // component of it is a symbolic link, which the guest cannot follow.
    public func guestPath(of macPath: String) -> (share: SharedFolder, path: String)? {
        guard let components = SharedFolder.components(of: macPath) else { return nil }
        for share in shares {
            guard let folder = SharedFolder.components(of: share.folder.path(percentEncoded: false)) else { continue }
            guard components.count >= folder.count,
                components.prefix(folder.count).map({ $0.lowercased() }) == folder.map({ $0.lowercased() })
            else { continue }
            let inside = Array(components.dropFirst(folder.count))
            if Self.isMountPoint(guestRoot) {
                return (share, ([guestRoot, share.name] + inside).joined(separator: "/"))
            }
            guard inside.allSatisfy(Self.isWindowsName), let root = Self.root(guestRoot) else { return nil }
            return (share, root + ([share.name] + inside).joined(separator: "\\"))
        }
        return nil
    }

    // A share's own folder, the share's root in the guest, matched without regard to case as guestPath(of:) does.
    public func isShareFolder(_ macPath: String) -> Bool {
        guard let components = SharedFolder.components(of: macPath)?.map({ $0.lowercased() }) else { return false }
        return shares.contains {
            SharedFolder.components(of: $0.folder.path(percentEncoded: false))?.map { $0.lowercased() } == components
        }
    }

    // The Mac's path for a guest path inside a share, of names the guest gave: nil outside the shares, and for a
    // component that would leave its folder. The caller checks that no component of it is a symbolic link, and takes
    // the names the folder holds, since Windows may give them in another case.
    public func macPath(of guestPath: String) -> (share: SharedFolder, path: String)? {
        let components: [String]
        if Self.isMountPoint(guestRoot) {
            guard guestPath.hasPrefix(guestRoot + "/") else { return nil }
            components = guestPath.dropFirst(guestRoot.count + 1).split(
                separator: "/", omittingEmptySubsequences: false
            )
            .map(String.init)
        } else {
            guard let root = Self.root(guestRoot), guestPath.count > root.count,
                guestPath.prefix(root.count).lowercased() == root.lowercased()
            else { return nil }
            components = guestPath.dropFirst(root.count).split(separator: "\\", omittingEmptySubsequences: false)
                .map(String.init)
        }
        guard let first = components.first,
            let share = shares.first(where: { $0.name.lowercased() == first.lowercased() }),
            components.dropFirst().allSatisfy({
                !["", ".", ".."].contains($0) && !$0.contains("/") && !$0.contains("\0")
            })
        else { return nil }
        let path = components.dropFirst().reduce(share.folder) { $0.appending(path: $1) }
        return (share, path.path(percentEncoded: false))
    }

    public static func isDriveRoot(_ root: String) -> Bool {
        Self.root(root) != nil
    }

    // A root the guest agent may name for the shares: a drive's in Windows, the mount point in Linux and macOS.
    public static func isRoot(_ root: String) -> Bool {
        isDriveRoot(root) || isMountPoint(root)
    }

    static func isMountPoint(_ root: String) -> Bool {
        root == linuxRoot || root == macOSRoot
    }

    static func root(_ root: String) -> String? {
        let characters = Array(root)
        guard characters.count == 3, characters[0].isASCII, characters[0].isLetter, characters[1] == ":",
            characters[2] == "\\"
        else { return nil }
        return root
    }

    static func isWindowsName(_ name: String) -> Bool {
        let stem = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        guard let last = name.last, last != ".", last != " ", !WindowsFileName.devices.contains(stem.uppercased())
        else { return false }
        return !name.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || "\\:*?\"<>|".unicodeScalars.contains(scalar)
        }
    }
}

// Where the agent mounted the share device, and whether it mounted it again for a new generation (ADR-0082).
public struct ShareMount: Codable, Hashable, Sendable {
    // Nil while the guest has not mounted it, as Windows before virtiofs.exe does.
    public var root: String?
    public var mounted: Bool
    public var remounted: Bool

    public init(root: String?, mounted: Bool, remounted: Bool) {
        self.root = root
        self.mounted = mounted
        self.remounted = remounted
    }
}

// A Mac change for the guest's watchers to hear of: the path in the guest and the modification time the Mac's file
// has, which the agent sets only when the guest reads the same (ADR-0082 point 4).
public struct ShareReplay: Codable, Hashable, Sendable {
    public var path: String
    public var seconds: Int64
    public var nanoseconds: UInt32
    // The guest cannot set a time there; Linux drops the file's cached pages.
    public var readOnly: Bool

    public init(path: String, seconds: Int64, nanoseconds: UInt32, readOnly: Bool = false) {
        self.path = path
        self.seconds = seconds
        self.nanoseconds = nanoseconds
        self.readOnly = readOnly
    }

    public static let maximumItems = 2048
}

public struct ShareReplayResult: Codable, Hashable, Sendable {
    public struct Failure: Codable, Hashable, Sendable {
        public var path: String
        public var error: String

        public init(path: String, error: String) {
            self.path = path
            self.error = error
        }
    }

    public var replayed: Int
    public var unchanged: Int
    public var failed: [Failure]
    // False when the guest still read an older time than the Mac's: its client keeps stale times, and replay is off.
    public var fresh: Bool

    public init(replayed: Int, unchanged: Int, failed: [Failure] = [], fresh: Bool = true) {
        self.replayed = replayed
        self.unchanged = unchanged
        self.failed = failed
        self.fresh = fresh
    }
}
