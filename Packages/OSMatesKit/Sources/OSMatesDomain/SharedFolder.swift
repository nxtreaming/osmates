import Foundation

// A folder of the Mac that a machine's guest sees under its share drive, by name (ADR-0043).
public struct SharedFolder: Codable, Hashable, Sendable {
    public static let maximumNameLength = 64
    public static let limit = 64
    // Every engine machine has one virtio-fs device with this tag, which Windows shows as the share drive's label.
    public static let tag = "osmates"

    public var name: String
    public var folder: URL
    public var readOnly: Bool

    public init(name: String, folder: URL, readOnly: Bool = false) {
        self.name = name
        self.folder = folder
        self.readOnly = readOnly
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

    // The guest is untrusted: a share that holds the machine library hands it every machine's disks, its own among
    // them, and one that holds the image cache the firmware and disks new machines start from.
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

    public init(share: SharedFolder, problem: String? = nil) {
        self.share = share
        self.problem = problem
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
    case notOnThisEngine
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
            "\(path) holds or is inside OSMates' machine library or image cache, whose disks and firmware a guest must "
                + "not reach; share another folder."
        case .tooMany(let count):
            "\(count) shares are more than the \(SharedFolder.limit) a machine can have."
        case .noSuchShare(let name):
            "The machine has no share named \"\(name)\"."
        case .notOnThisEngine:
            "Machines on Virtualization.framework, as the library's Linux and macOS machines are, have no shared "
                + "folders until DV-02; machines on the Hypervisor.framework engine have them."
        }
    }
}

// Paths inside the shares a machine's guest sees, as the Mac and the guest name them: a file in a share crosses as its
// path, not as a copy (ADR-0043).
public struct SharePaths: Hashable, Sendable {
    public var shares: [SharedFolder]
    // Where Windows mounted the share device, such as Z:\.
    public var guestRoot: String

    public init(shares: [SharedFolder], guestRoot: String) {
        self.shares = shares
        self.guestRoot = guestRoot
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
            guard inside.allSatisfy(Self.isWindowsName), let root = Self.root(guestRoot) else { return nil }
            return (share, root + ([share.name] + inside).joined(separator: "\\"))
        }
        return nil
    }

    // The Mac's path for a guest path inside a share, of names the guest gave: nil outside the shares, and for a
    // component that would leave its folder. The caller checks that no component of it is a symbolic link, and takes
    // the names the folder holds, since Windows may give them in another case.
    public func macPath(of guestPath: String) -> (share: SharedFolder, path: String)? {
        guard let root = Self.root(guestRoot), guestPath.count > root.count,
            guestPath.prefix(root.count).lowercased() == root.lowercased()
        else { return nil }
        let components = guestPath.dropFirst(root.count).split(separator: "\\", omittingEmptySubsequences: false)
            .map(String.init)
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
