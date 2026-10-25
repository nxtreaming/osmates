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

    @Test func readsAndWritesAtAnOffset() throws {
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
            #expect(storage.write(from: UnsafeRawBufferPointer(source), at: 4096) == .done)
            #expect(storage.read(into: UnsafeMutableRawBufferPointer(rebasing: target[0..<8192]), at: 8192) == .done)
            #expect(Array(target[0..<8192]) == Array(source[4096..<12288]))
            #expect(Array(target[8192...]) == [UInt8](repeating: 0, count: 4096), "nothing past the buffer")
            #expect(try Data(contentsOf: url)[4096..<16384] == Data(source))
            #expect(storage.synchronize() == .done)
        }
    }

    @Test func opensReadOnlyDisksForReading() throws {
        try withFile(size: 4096) { url in
            let storage = try FileBlockStorage(url: url, readOnly: true)
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 512, alignment: 512)
            defer { buffer.deallocate() }
            buffer.initializeMemory(as: UInt8.self, repeating: 0xAB)
            #expect(storage.write(from: UnsafeRawBufferPointer(buffer), at: 0) == .failed(EBADF))
            #expect(try Data(contentsOf: url) == Data(count: 4096))
            #expect(storage.read(into: buffer, at: 0) == .done)
            #expect(Array(buffer) == [UInt8](repeating: 0, count: 512))
        }
    }

    // What the file's blocks take on its volume.
    static func allocated(_ url: URL) throws -> UInt64 {
        var status = stat()
        try #require(stat(url.path, &status) == 0)
        return UInt64(status.st_blocks) * 512
    }

    @Test func punchesWholeBlocksOnAPFS() throws {
        try withFile(size: 0) { url in
            let data = Data((0..<(4 << 20)).map { UInt8(truncatingIfNeeded: $0 * 7 + $0 / 251) })
            try data.write(to: url)
            let storage = try FileBlockStorage(url: url, readOnly: false)
            #expect(storage.deallocationBlock == 4096)
            let before = try Self.allocated(url)

            #expect(storage.deallocate(4096..<8192) == .done)

            #expect(try Self.allocated(url) == before - 4096)
            let contents = try Data(contentsOf: url)
            #expect(contents.count == 4 << 20, "the same size")
            #expect(contents[4096..<8192].allSatisfy { $0 == 0 })
            #expect(contents[..<4096] == data[..<4096] && contents[8192...] == data[8192...])
            #expect(storage.deallocate(512..<4096) == .left(EINVAL), "not whole blocks")
            #expect(try Data(contentsOf: url)[..<4096] == data[..<4096])
            #expect(storage.deallocate(UInt64(4 << 20) - 4096..<UInt64(4 << 20) + 4096) == .done, "past the end")
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int == 4 << 20)
        }
    }

    @Test func offersNoHolesForReadOnlyDisks() throws {
        try withFile(size: 8192) { url in
            let storage = try FileBlockStorage(url: url, readOnly: true)
            #expect(storage.deallocationBlock == nil)
            #expect(storage.deallocate(0..<4096) == .left(ENOTSUP))
        }
    }

    @Test func leavesRangesOnlyForErrorsOfTheVolume() {
        for error in [ENOTSUP, ENOTTY, EINVAL, ENOSPC, EDQUOT] {
            #expect(DeallocationResult(punchError: error) == .left(error))
        }
        #expect(DeallocationResult(punchError: EIO) == .failed(EIO))
        #expect(DeallocationResult(punchError: EBADF) == .failed(EBADF))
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
