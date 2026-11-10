import CryptoKit
import Foundation

// A recording's copy of its machine's egress log, `egress.jsonl` (ADR-0101 point 17): each line that reads as a record
// of the machine, written again as the log writes it with the guest's strings capped, within the recording's budget,
// and the file's SHA-256 so far.
public struct EgressLogCopy: Sendable {
    public struct Batch: Hashable, Sendable {
        public var data: Data
        public var lines: Int
        // The machine's lines that are no egress record of it.
        public var skipped: Int
        // Lines past the budget are left out.
        public var isCut: Bool
    }

    public let machine: VirtualMachineID
    public let limit: UInt64
    public private(set) var lines = 0
    public private(set) var bytes: UInt64 = 0
    private var digest = SHA256()

    public init(machine: VirtualMachineID, limit: UInt64 = RecordingLimits().egress) {
        self.machine = machine
        self.limit = limit
    }

    public var sha256: String {
        digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public var room: UInt64 { limit - min(bytes, limit) }

    // What the machine's lines, each without its line feed, add while they fit.
    public func batch(of raw: [Data]) -> Batch {
        var batch = Batch(data: Data(), lines: 0, skipped: 0, isCut: false)
        for line in raw {
            guard let record = try? EgressRecord.decode(line: line), record.machine == machine,
                let written = try? record.bounded.line()
            else {
                batch.skipped += 1
                continue
            }
            guard UInt64(batch.data.count + written.count) <= room else {
                batch.isCut = true
                break
            }
            batch.data.append(written)
            batch.lines += 1
        }
        return batch
    }

    // Once the batch is in the file.
    public mutating func wrote(_ batch: Batch) {
        digest.update(data: batch.data)
        lines += batch.lines
        bytes += UInt64(batch.data.count)
    }
}
