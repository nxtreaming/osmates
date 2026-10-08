import Foundation
import OSMatesDomain

// The Mac's files, which osmatesd copies into and out of guests (ADR-0032).
public protocol HostFileSystem: Sendable {
    func item(at path: String) throws -> HostItem?
    func openFile(_ path: String) throws -> any HostByteSource
    // A tar stream of a folder, whose entries are under `name` in it.
    func archive(_ folder: String, as name: String) throws -> any HostByteSource
    // Replaces the file once every byte is written and `finish` succeeds.
    func createFile(_ path: String) throws -> any HostByteSink
    // Unpacks a tar stream into a folder, which it creates.
    func extract(into folder: String) throws -> any HostByteSink
}

public struct HostItem: Hashable, Sendable {
    public enum Kind: Sendable {
        case file, folder
    }

    public var kind: Kind
    // A folder's size is that of the files in it.
    public var size: UInt64
    public var mode: UInt16?

    public init(kind: Kind, size: UInt64, mode: UInt16? = nil) {
        self.kind = kind
        self.size = size
        self.mode = mode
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
