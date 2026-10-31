import Foundation
import OSMatesDomain

// The Mac's files, which osmatesd copies into and out of guests (ADR-0032).
public protocol HostFileSystem: Sendable {
    func item(at path: String) throws -> HostItem?
    func openFile(_ path: String) throws -> any HostByteSource
    // A tar stream of a folder, whose entries are under `name` in it.
    func archive(_ folder: String, as name: String) throws -> any HostByteSource
    // A tar stream of files and folders, each under `folder` in it by its own name.
    func archive(items: [String], under folder: String) throws -> any HostByteSource
    // Replaces the file once every byte is written and `finish` succeeds; makes the folders it needs, refusing a link in
    // place of one.
    func createFile(_ path: String) throws -> any HostByteSink
    // A guest's tar stream unpacked apart without its metadata, checked against `folder`, every item but a link
    // quarantined, then moved in (ADR-0129). Makes the folders on the way, as `createFile` does.
    func extractFromGuest(into folder: String, _ unpacking: GuestUnpacking) throws -> any HostByteSink
    // As createFile, quarantined before it takes its name.
    func createFileFromGuest(_ path: String) throws -> any HostByteSink
    // `path` with the names below `folder` as the folder holds them, when it is `folder`, or a file or a folder below
    // it that folders lead to: no symbolic link on the way, which would take a program given the path out of the
    // folder (ADR-0043). Nil otherwise.
    func plainPath(_ path: String, inside folder: String) -> String?
    // The names of what a folder holds, or none when it does not exist.
    func contents(of folder: String) throws -> [String]
    // A file, or a folder with what it holds; a symbolic link itself, not what it names.
    func remove(_ path: String) throws
    // To a path where nothing is yet, on any volume.
    func move(_ path: String, to destination: String) throws
    // The path as its deepest existing item, with links resolved, and the names below it that do not exist yet,
    // which may not be `.`, `..` or empty (ADR-0077 point 6).
    func resolve(_ path: String) throws -> ResolvedHostPath
    // True when `folder` is `item` or holds it, both resolved, as FileManager's relationship says.
    func contains(_ folder: String, _ item: String) -> Bool
    // The path on its volume, through the deepest folder of it that exists: two paths name one item only in this form,
    // since a firmlink makes /Users and /System/Volumes/Data/Users one folder.
    func volumePath(_ path: String) -> String
    // Where a handed file is, from its descriptor.
    func path(of file: HandedFile) -> String?

    // Through descriptors that follow no link (ADR-0082 point 7); nil `names` takes everything, and each SHA-256 is
    // read from the clone.
    func cloneTree(_ names: [String]?, from folder: String, into staging: String) throws -> ClonedTree
    func cloneGitFolder(_ plan: GitFolderPlan, into folder: String) throws
    func read(_ path: String, limit: UInt64) throws -> [UInt8]
    func makeFolder(_ path: String) throws
    // As lstat sees it; nil when nothing is there.
    func status(of path: String) -> HostItemStatus?
}

public enum GuestUnpacking: Hashable, Sendable {
    // A pull: what the guest's tar makes, links kept, merged into a folder that is there, files and links replaced.
    case tree
    // The clipboard's files or a drag: exactly these names, only files and folders, none already in the folder.
    case items([String])
}

public struct ResolvedHostPath: Hashable, Sendable {
    public var existing: String
    public var missing: [String]

    public init(existing: String, missing: [String] = []) {
        self.existing = existing
        self.missing = missing
    }

    public var path: String {
        missing.reduce(existing) { ($0.hasSuffix("/") ? $0 : $0 + "/") + $1 }
    }
}

public struct HostItemStatus: Hashable, Sendable {
    public enum Kind: Sendable {
        case file, folder, link, other
    }

    public var kind: Kind
    public var size: UInt64
    public var modifiedSeconds: Int64
    public var modifiedNanoseconds: UInt32

    public init(kind: Kind, size: UInt64, modifiedSeconds: Int64, modifiedNanoseconds: UInt32) {
        self.kind = kind
        self.size = size
        self.modifiedSeconds = modifiedSeconds
        self.modifiedNanoseconds = modifiedNanoseconds
    }
}

public struct ClonedTree: Hashable, Sendable {
    public var entries: [WorkspaceEntry]
    public var leftOut: [WorkspaceLeftOut]

    public init(entries: [WorkspaceEntry] = [], leftOut: [WorkspaceLeftOut] = []) {
        self.entries = entries
        self.leftOut = leftOut
    }

    public var bytes: UInt64 { entries.reduce(0) { $0 + $1.size } }
}

// A guest's .git, below the folder it is built in: items of the Mac's git folders, folders git needs that the items
// may not have, and files of OSMates' own.
public struct GitFolderPlan: Hashable, Sendable {
    public struct Item: Hashable, Sendable {
        public var gitDir: String
        // Below `gitDir`, reached from it without following a link.
        public var name: String
        public var destination: String

        public init(gitDir: String, name: String, destination: String) {
            self.gitDir = gitDir
            self.name = name
            self.destination = destination
        }
    }

    public var items: [Item]
    public var folders: [String]
    public var files: [String: Data]

    public init(items: [Item] = [], folders: [String] = [], files: [String: Data] = [:]) {
        self.items = items
        self.folders = folders
        self.files = files
    }
}

public struct HostItem: Hashable, Sendable {
    public enum Kind: Sendable {
        case file, folder
    }

    public var kind: Kind
    // A folder's size is that of the files in it.
    public var size: UInt64
    public var mode: UInt16?
    // The item and what a folder holds.
    public var count: Int

    public init(kind: Kind, size: UInt64, mode: UInt16? = nil, count: Int = 1) {
        self.kind = kind
        self.size = size
        self.mode = mode
        self.count = count
    }
}

public protocol HostByteSource: Sendable {
    // Nil at the end.
    func read(upTo count: Int) async throws -> Data?
    // The SHA-256 of what was read, in lowercase hexadecimal, once the end was read; it also fails when the producer
    // of the bytes, such as tar, failed.
    func finish() async throws -> String
    func cancel() async
}

public protocol HostByteSink: Sendable {
    func write(_ data: Data) async throws
    // The SHA-256 of what was written, once the bytes are in place.
    func finish() async throws -> String
    func cancel() async
}
