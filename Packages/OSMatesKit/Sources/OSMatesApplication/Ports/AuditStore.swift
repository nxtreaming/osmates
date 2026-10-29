import Foundation
import OSMatesDomain

// The trail's folder: files only osmatesd writes, append-only while written and immutable once closed (ADR-0098
// point 5). The adapter syncs on its own.
public protocol AuditStore: Sendable {
    // Each file with its size and, from its first line and its last, the records it holds.
    func list() throws -> [AuditFileSummary]
    // The files' names, without opening them.
    func fileNames() throws -> [String]
    // The bytes from `offset` up to `end`; nil reads to the file's end.
    func read(_ file: String, from offset: UInt64, upTo end: UInt64?) throws -> Data
    // False while another osmatesd holds the trail.
    func lock() throws -> Bool
    // Ends a file still open first; a file it cannot begin is not left behind.
    func begin(_ file: String, first line: Data) throws
    // Throws `AuditStoreError.moved` or `.changed` when the file is not the one it wrote.
    func append(_ line: Data) throws
    // Runs `body` once every line written so far is on the drive, in the order asked, without holding a write.
    func whenDurable(_ body: @escaping @Sendable () -> Void)
    // Ends the file being written: synced to the drive and immutable.
    func close() throws
    func unlock()
    func seal(_ file: String) throws
    func remove(_ file: String) throws
}

public enum AuditStoreError: Error, Hashable, Sendable, CustomStringConvertible {
    // The file is no longer at its path.
    case moved
    // The file's size is not what was written: bytes more, or fewer when negative.
    case changed(by: Int64)
    case failed(String)

    public var description: String {
        switch self {
        case .moved: "the file was moved or removed"
        case .changed(let bytes) where bytes > 0: "\(bytes) bytes osmatesd did not write were added to the file"
        case .changed(let bytes): "\(-bytes) bytes were removed from the file"
        case .failed(let reason): reason
        }
    }
}
