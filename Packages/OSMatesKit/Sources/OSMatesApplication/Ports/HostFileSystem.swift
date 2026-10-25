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
    // Unpacks a tar stream into a folder, which it creates with the folders it needs, as `createFile` does.
    func extract(into folder: String) throws -> any HostByteSink
    // Throws unless each of `names` in `folder` is a file or a folder, and so is everything such a folder holds: no
    // symbolic link, file with another hard link, device, pipe or socket.
    func checkPlainItems(_ names: [String], in folder: String) throws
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
    // Where a handed file is, from its descriptor.
    func path(of file: HandedFile) -> String?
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
