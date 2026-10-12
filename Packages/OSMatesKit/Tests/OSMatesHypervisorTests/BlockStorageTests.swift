import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

@Suite(.timeLimit(.minutes(1))) struct BlockStorageTests {
    // A file of `size` bytes in the temporary directory, removed with `body`'s end.
    func withFile(size: Int, _ body: (URL) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-storage-\(UUID().uuidString)")
        try Data(count: size).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try body(url)
    }

    @Test func readsAndWritesScatteredRanges() throws {
        try withFile(size: 64 << 10) { url in
            let storage = try FileBlockStorage(url: url, readOnly: false)
            #expect(storage.size == 64 << 10)
            let source = UnsafeMutableRawBufferPointer.allocate(byteCount: 12288, alignment: 4096)
            let target = UnsafeMutableRawBufferPointer.allocate(byteCount: 12288, alignment: 4096)
            defer {
                source.deallocate()
                target.deallocate()
            }
            for index in source.indices {
                source[index] = UInt8(truncatingIfNeeded: index * 13)
            }
            target.initializeMemory(as: UInt8.self, repeating: 0)
            guard let from = source.baseAddress, let into = target.baseAddress else { return }
            // Three pieces out of order in memory, written to one run of the file.
            var written = GuestRanges()
            written.append(from.advanced(by: 8192), count: 4096)
            written.append(from, count: 1000)
            written.append(from.advanced(by: 5000), count: 3096)
            #expect(storage.write(from: written, at: 4096) == .done)

            var read = GuestRanges()
            read.append(into, count: 6000)
            read.append(into.advanced(by: 9000), count: 2192)
            #expect(storage.read(into: read, at: 4096) == .done)
            let expected = Array(source[8192..<12288]) + Array(source[0..<1000]) + Array(source[5000..<8096])
            #expect(Array(target[0..<6000]) + Array(target[9000..<11192]) == expected)
            #expect(storage.synchronize() == .done)
        }
    }

    @Test func joinsRangesThatFollowEachOther() {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 8192, alignment: 4096)
        defer { buffer.deallocate() }
        guard let base = buffer.baseAddress else { return }
        var ranges = GuestRanges()
        ranges.append(base, count: 4096)
        ranges.append(base.advanced(by: 4096), count: 4096)
        #expect(ranges.vectors.count == 1 && ranges.count == 8192)
        let rest = ranges.dropping(5000)
        #expect(rest.vectors.first?.iov_base == base.advanced(by: 5000) && rest.count == 3192)
    }

    @Test func opensReadOnlyDisksForReading() throws {
        try withFile(size: 4096) { url in
            let storage = try FileBlockStorage(url: url, readOnly: true)
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 512, alignment: 512)
            defer { buffer.deallocate() }
            buffer.initializeMemory(as: UInt8.self, repeating: 0xAB)
            guard let base = buffer.baseAddress else { return }
            var ranges = GuestRanges()
            ranges.append(base, count: 512)
            #expect(storage.write(from: ranges, at: 0) == .failed(EBADF))
            #expect(try Data(contentsOf: url) == Data(count: 4096))
            #expect(storage.read(into: ranges, at: 0) == .done)
            #expect(Array(buffer) == [UInt8](repeating: 0, count: 512))
        }
    }

    @Test func refusesAnImageThatIsMissing() {
        #expect(throws: HypervisorError.self) {
            try FileBlockStorage(url: URL(filePath: "/nonexistent/osmates.img"), readOnly: false)
        }
    }

    // Waiters that arrive while one sync runs share the next.
    @Test func synchronizationGroupServesWaitersThatArrivedBeforeItStarted() {
        let storage = ScriptedBlockStorage()
        let group = SynchronizationGroup(storage: storage, label: "test.sync")
        // Each waiter's result, and how many syncs had run when it came.
        let served = Mutex<[String: Int]>([:])
        func waiter(_ name: String) -> SynchronizationGroup.Waiter {
            { result in served.withLock { $0[name] = result == .done ? storage.syncs : -1 } }
        }
        storage.holdSyncs(true)
        group.synchronize(waiter("first"))
        #expect(storage.waitForGate { $0 == .sync })
        group.synchronize(waiter("second"))
        group.synchronize(waiter("third"))
        #expect(group.waiting == 2)
        storage.holdSyncs(false)
        group.drain()
        #expect(served.withLock { $0 } == ["first": 1, "second": 2, "third": 2])
        #expect(storage.syncs == 2)
    }

    @Test func synchronizationGroupAnswersEveryWaiterWithItsResult() {
        let storage = ScriptedBlockStorage()
        let group = SynchronizationGroup(storage: storage, label: "test.sync")
        let results = Mutex<[SyncResult]>([])
        storage.holdSyncs(true)
        storage.fill(writes: false, syncs: true)
        for _ in 0..<2 {
            group.synchronize { result in results.withLock { $0.append(result) } }
        }
        storage.holdSyncs(false)
        group.drain()
        #expect(results.withLock { $0 }.allSatisfy { $0 == .full } && results.withLock { $0.count } == 2)
    }
}
