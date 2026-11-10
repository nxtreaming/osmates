import Foundation
import OSMatesDomain

// A writable share's folder as osmatesd reads it for the files that run on the Mac (ADR-0168). A path is the names
// below `root`, each opened from the folder before it and never through a symbolic link, so a link the guest makes
// leads nowhere out of the share.
public protocol ShareFiles: Sendable {
    // What the folder holds, each item as lstat sees it and a link with its target; at most `limit` items.
    func entries(of folder: [String], in root: String, limit: Int) throws -> ShareListing
    // A regular file's SHA-256 in lowercase hexadecimal; nil when it has more than `limit` bytes.
    func sha256(of file: [String], in root: String, limit: UInt64) throws -> String?
    // A regular file's bytes; nil when it has more than `limit`.
    func read(_ file: [String], in root: String, limit: UInt64) throws -> [UInt8]?
}

public struct ShareEntry: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case file, folder, link, other
    }

    public var name: String
    public var kind: Kind
    public var size: UInt64
    // Any execute bit, which a hook needs to run.
    public var executable: Bool
    public var modifiedSeconds: Int64
    public var modifiedNanoseconds: UInt32
    // A link's.
    public var target: String?

    public init(
        name: String, kind: Kind, size: UInt64 = 0, executable: Bool = false, modifiedSeconds: Int64 = 0,
        modifiedNanoseconds: UInt32 = 0, target: String? = nil
    ) {
        self.name = name
        self.kind = kind
        self.size = size
        self.executable = executable
        self.modifiedSeconds = modifiedSeconds
        self.modifiedNanoseconds = modifiedNanoseconds
        self.target = target
    }
}

public struct ShareListing: Hashable, Sendable {
    public var entries: [ShareEntry]
    // The folder held more than the limit, and the entries are some of them in no order.
    public var isCut: Bool

    public init(entries: [ShareEntry], isCut: Bool = false) {
        self.entries = entries
        self.isCut = isCut
    }
}
