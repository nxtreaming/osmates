import Foundation

@testable import OSMatesHypervisor

// A disk image in memory whose transfers and syncs a test holds, fails or finds the volume full for.
final class ScriptedBlockStorage: BlockStorage, @unchecked Sendable {
    // Everything below is guarded by `condition`.
    enum Operation: Equatable {
        case read(offset: UInt64, vectors: Int)
        case write(offset: UInt64, vectors: Int)
        case sync
    }

    let path = "/Volumes/Scripted/disk.img"
    let size: UInt64
    let isReadOnly: Bool
    private let condition = NSCondition()
    private var bytes: [UInt8]
    private var gatedOffsets: Set<UInt64> = []
    private var holdsSyncs = false
    private var waiting: [Operation] = []
    private var log: [Operation] = []
    private var fullWrites = false
    private var fullSyncs = false
    private var shortWrite: Int?
    private var failures: [String: Int32] = [:]
    private var isOpen = false

    init(size: Int = 1 << 20, readOnly: Bool = false) {
        bytes = [UInt8](repeating: 0, count: size)
        self.size = UInt64(size)
        isReadOnly = readOnly
    }

    var operations: [Operation] { condition.withLock { log } }
    var syncs: Int { operations.filter { $0 == .sync }.count }

    func contents(at offset: Int, count: Int) -> [UInt8] {
        condition.withLock { Array(bytes[offset..<offset + count]) }
    }

    func store(_ data: [UInt8], at offset: Int) {
        condition.withLock { bytes.replaceSubrange(offset..<offset + data.count, with: data) }
    }

    // MARK: - Script

    // Transfers at `offset` wait until it is opened.
    func hold(offset: UInt64) {
        condition.withLock { _ = gatedOffsets.insert(offset) }
    }

    func open(offset: UInt64) {
        condition.withLock {
            gatedOffsets.remove(offset)
            condition.broadcast()
        }
    }

    func holdSyncs(_ holds: Bool) {
        condition.withLock {
            holdsSyncs = holds
            condition.broadcast()
        }
    }

    // Syncs alone find the volume full when the writes overwrote blocks a clone shares.
    func fill(writes: Bool, syncs: Bool) {
        condition.withLock {
            fullWrites = writes
            fullSyncs = syncs
        }
    }

    // The next write stops after `count` bytes and finds the volume full.
    func stopNextWrite(after count: Int) {
        condition.withLock { shortWrite = count }
    }

    // The next read, write or sync fails with `error`.
    func failNext(_ kind: String, with error: Int32) {
        condition.withLock { failures[kind] = error }
    }

    // Opens every gate for good, so that nothing waits on it.
    func openEverything() {
        condition.withLock {
            isOpen = true
            condition.broadcast()
        }
    }

    // Until `count` operations like `operation` wait at a gate, or a few seconds pass.
    func waitForGate(_ matches: (Operation) -> Bool, count: Int = 1) -> Bool {
        let deadline = Date.now.addingTimeInterval(5)
        return condition.withLock {
            while waiting.filter(matches).count < count {
                guard condition.wait(until: deadline) else { return false }
            }
            return true
        }
    }

    // Until `count` operations have reached the storage, or a few seconds pass.
    func waitForOperations(_ count: Int) -> Bool {
        let deadline = Date.now.addingTimeInterval(5)
        return condition.withLock {
            while log.count < count {
                guard condition.wait(until: deadline) else { return false }
            }
            return true
        }
    }

    // MARK: - BlockStorage

    func read(into ranges: GuestRanges, at offset: UInt64) -> TransferResult {
        let operation = Operation.read(offset: offset, vectors: ranges.vectors.count)
        return condition.withLock {
            arrive(operation) { gatedOffsets.contains(offset) }
            if let error = failures.removeValue(forKey: "read") { return .failed(error) }
            var position = Int(offset)
            for vector in ranges.vectors {
                bytes.withUnsafeBytes { source in
                    guard let base = vector.iov_base, let start = source.baseAddress else { return }
                    base.copyMemory(from: start.advanced(by: position), byteCount: vector.iov_len)
                }
                position += vector.iov_len
            }
            return .done
        }
    }

    func write(from ranges: GuestRanges, at offset: UInt64) -> TransferResult {
        let operation = Operation.write(offset: offset, vectors: ranges.vectors.count)
        return condition.withLock {
            arrive(operation) { gatedOffsets.contains(offset) }
            if let error = failures.removeValue(forKey: "write") { return .failed(error) }
            if fullWrites { return .full(transferred: 0) }
            let limit = shortWrite ?? ranges.count
            shortWrite = nil
            var position = Int(offset)
            var written = 0
            for vector in ranges.vectors where written < limit {
                let count = min(vector.iov_len, limit - written)
                bytes.withUnsafeMutableBytes { target in
                    guard let base = vector.iov_base, let start = target.baseAddress else { return }
                    start.advanced(by: position).copyMemory(from: base, byteCount: count)
                }
                position += count
                written += count
            }
            return written < ranges.count ? .full(transferred: written) : .done
        }
    }

    func synchronize() -> SyncResult {
        condition.withLock {
            arrive(.sync) { holdsSyncs }
            if let error = failures.removeValue(forKey: "sync") { return .failed(error) }
            return fullSyncs ? .full : .done
        }
    }

    // With `condition` held: logs the operation, then waits at its gate.
    private func arrive(_ operation: Operation, while gated: () -> Bool) {
        log.append(operation)
        waiting.append(operation)
        condition.broadcast()
        while gated(), !isOpen {
            condition.wait()
        }
        if let index = waiting.firstIndex(of: operation) {
            waiting.remove(at: index)
        }
    }
}
