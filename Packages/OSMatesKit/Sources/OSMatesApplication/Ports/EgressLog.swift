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
