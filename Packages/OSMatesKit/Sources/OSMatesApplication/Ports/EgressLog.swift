import Foundation
import OSMatesDomain

// Machines' egress logs, a JSON Lines file each with its rotations, which outlive their machines until a purge
// (ADR-0086 decision 16).
public protocol EgressLog: Sendable {
    // Whole lines at the file's end; the file rotates at its size limit.
    func append(_ records: [EgressRecord], to file: URL) throws
    // The last records across the file and its rotations, oldest first, without a partial last line.
    func tail(of file: URL, limit: Int) throws -> [EgressRecord]
    // Deletes the logs in `folder` last written before `cutoff`, but not those of `keeping`; returns what went.
    func purge(in folder: URL, writtenBefore cutoff: Date, keeping: Set<VirtualMachineID>) throws -> [URL]
    // Where the log ends now, for a reader that takes only what comes after (ADR-0101 point 17).
    func end(of file: URL) -> EgressLogPosition
    // The whole lines written after `position`, oldest first and across the rotations, up to `maxBytes` of them; no
    // file is no line.
    func read(_ file: URL, after position: EgressLogPosition, maxBytes: Int) throws -> EgressLogRead
}

// Where a reader of a log stopped: in which file, by an identity its rotations keep, and after how many bytes. A log
// without a file yet is read from its first file's start.
public struct EgressLogPosition: Hashable, Sendable {
    public struct File: Hashable, Sendable {
        public var device: UInt64
        public var inode: UInt64

        public init(device: UInt64, inode: UInt64) {
            self.device = device
            self.inode = inode
        }
    }

    public var file: File?
    public var offset: UInt64

    public init(file: File?, offset: UInt64) {
        self.file = file
        self.offset = offset
    }

    public static let noFile = EgressLogPosition(file: nil, offset: 0)
}

public struct EgressLogRead: Hashable, Sendable {
    // Without their line feeds.
    public var lines: [Data]
    public var next: EgressLogPosition
    // The file of the position rotated away, with lines that were never read.
    public var lost: Bool
    // Whole lines past `maxBytes` wait.
    public var more: Bool

    public init(lines: [Data], next: EgressLogPosition, lost: Bool = false, more: Bool = false) {
        self.lines = lines
        self.next = next
        self.lost = lost
        self.more = more
    }
}

// Four files of 8 MiB a machine, deleted 14 days after their last write.
public enum EgressLogs {
    public static let fileLimit = 8 << 20
    public static let filesKept = 4
    public static let kept = Duration.seconds(14 * 24 * 60 * 60)

    // A machine's log in the library's folder, by its identifier, which a deleted machine's still has.
    public static func file(of machine: VirtualMachineID, in folder: URL) -> URL {
        folder.appending(path: "\(machine).jsonl")
    }
}
