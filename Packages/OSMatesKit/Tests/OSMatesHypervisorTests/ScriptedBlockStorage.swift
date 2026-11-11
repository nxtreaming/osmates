import Foundation

@testable import OSMatesHypervisor

// A disk image in memory whose transfers and syncs a test holds, fails or finds the volume full for.
final class ScriptedBlockStorage: BlockStorage, @unchecked Sendable {
    // Everything below is guarded by `condition`.
    enum Operation: Equatable {
        case read(offset: UInt64, count: Int)
        case write(offset: UInt64, count: Int)
        case deallocate(offset: UInt64, count: Int)
        case sync
    }

    let path = "/Volumes/Scripted/disk.img"
    let size: UInt64
    let isReadOnly: Bool
    let deallocationBlock: UInt64?
    private let condition = NSCondition()
    private var bytes: [UInt8]
    private var gatedOffsets: Set<UInt64> = []
    private var holdsSyncs = false
    // Syncs that may pass while syncs are held.
    private var syncAllowance = 0
    private var waiting: [Operation] = []
    private var log: [Operation] = []
    private var fullWrites = false
    private var fullSyncs = false
    private var shortWrite: Int?
    private var failures: [String: [Int32]] = [:]
    private var isOpen = false

    // A volume without holes has no `deallocationBlock`.
    init(size: Int = 1 << 20, readOnly: Bool = false, deallocationBlock: UInt64? = 4096) {
        bytes = [UInt8](repeating: 0, count: size)
        self.size = UInt64(size)
        isReadOnly = readOnly
        self.deallocationBlock = readOnly ? nil : deallocationBlock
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

    // While syncs are held, lets the next `count` through.
    func allowSyncs(_ count: Int) {
        condition.withLock {
            syncAllowance += count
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

    // The next read, write, deallocate or sync fails with `error`, after those queued before.
    func failNext(_ kind: String, with error: Int32) {
        condition.withLock { failures[kind, default: []].append(error) }
    }

    // With `condition` held.
    private func failure(_ kind: String) -> Int32? {
        guard let error = failures[kind]?.first else { return nil }
        failures[kind]?.removeFirst()
        return error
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

    // Until no operation waits at a gate, or a few seconds pass.
    func waitUntilNothingWaits() -> Bool {
        let deadline = Date.now.addingTimeInterval(5)
        return condition.withLock {
            while !waiting.isEmpty {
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

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> TransferResult {
        condition.withLock {
            arrive(.read(offset: offset, count: buffer.count)) { gatedOffsets.contains(offset) }
            if let error = failure("read") { return .failed(error) }
            let start = Int(offset)
            bytes.withUnsafeBytes {
                buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[start..<start + buffer.count]))
            }
            return .done
        }
    }

    func write(from buffer: UnsafeRawBufferPointer, at offset: UInt64) -> TransferResult {
        condition.withLock {
            arrive(.write(offset: offset, count: buffer.count)) { gatedOffsets.contains(offset) }
            if let error = failure("write") { return .failed(error) }
            if fullWrites { return .full(transferred: 0) }
            let written = min(shortWrite ?? buffer.count, buffer.count)
            shortWrite = nil
            let start = Int(offset)
            bytes.replaceSubrange(start..<start + written, with: buffer.prefix(written))
            return written < buffer.count ? .full(transferred: written) : .done
        }
    }

    func deallocate(_ range: Range<UInt64>) -> DeallocationResult {
        condition.withLock {
            let count = Int(range.upperBound - range.lowerBound)
            arrive(.deallocate(offset: range.lowerBound, count: count)) { gatedOffsets.contains(range.lowerBound) }
            if let error = failure("deallocate") { return DeallocationResult(punchError: error) }
            // A punch past the end of the image keeps its size.
            let start = Int(min(range.lowerBound, size))
            let end = Int(min(range.upperBound, size))
            bytes.replaceSubrange(start..<end, with: repeatElement(0, count: end - start))
            return .done
        }
    }

    func synchronize() -> SyncResult {
        condition.withLock {
            arrive(.sync) {
                guard holdsSyncs else { return false }
                guard syncAllowance > 0 else { return true }
                syncAllowance -= 1
                return false
            }
            if let error = failure("sync") { return .failed(error) }
            return fullSyncs ? .full : .done
        }
    }

    func close() {}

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
        condition.broadcast()
    }
}
