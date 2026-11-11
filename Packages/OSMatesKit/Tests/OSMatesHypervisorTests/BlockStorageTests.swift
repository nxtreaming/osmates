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

    // Waiters that arrive after a change, while one sync runs, share the next.
    @Test func synchronizationGroupServesWaitersThatArrivedBeforeItStarted() {
        let storage = ScriptedBlockStorage()
        let group = SynchronizationGroup(storage: storage, label: "test.sync")
        // Each waiter's result, and how many syncs had run when it came.
        let served = Mutex<[String: Int]>([:])
        func waiter(_ name: String) -> SynchronizationGroup.Waiter {
            { result in served.withLock { $0[name] = result == .done ? storage.syncs : -1 } }
        }
        storage.holdSyncs(true)
        group.changed()
        group.synchronize(waiter("first"))
        #expect(storage.waitForGate { $0 == .sync })
        group.changed()
        group.synchronize(waiter("second"))
        group.synchronize(waiter("third"))
        #expect(group.waiting == 2)
        storage.holdSyncs(false)
        group.drain()
        #expect(served.withLock { $0 } == ["first": 1, "second": 2, "third": 2])
        #expect(storage.syncs == 2)
    }

    // A change after a sync started keeps a later waiter from it, also when the sync ends before the waiter comes.
    @Test func neverAnswersAWaiterWithASyncThatStartedBeforeAChangeItFollows() {
        let storage = ScriptedBlockStorage()
        let group = SynchronizationGroup(storage: storage, label: "test.sync")
        let answered = Mutex<[String]>([])
        storage.holdSyncs(true)
        group.changed()
        group.synchronize { _ in answered.withLock { $0.append("first after sync \(storage.syncs)") } }
        #expect(storage.waitForGate { $0 == .sync })
        group.changed()
        storage.allowSyncs(1)
        #expect(eventually { answered.withLock { $0.count } == 1 })
        group.synchronize { _ in answered.withLock { $0.append("second after sync \(storage.syncs)") } }
        #expect(storage.waitForGate { $0 == .sync })
        #expect(answered.withLock { $0 } == ["first after sync 1"], "the second waits for a sync of its own")
        storage.allowSyncs(1)
        group.drain()
        #expect(answered.withLock { $0 } == ["first after sync 1", "second after sync 2"])
    }

    @Test func sharesASyncWithWaitersThatCameAfterTheLastChange() {
        let storage = ScriptedBlockStorage()
        let group = SynchronizationGroup(storage: storage, label: "test.sync")
        let answered = Mutex<[String]>([])
        storage.holdSyncs(true)
        group.changed()
        group.synchronize { _ in answered.withLock { $0.append("first") } }
        #expect(storage.waitForGate { $0 == .sync })
        group.synchronize { _ in answered.withLock { $0.append("joined") } }
        #expect(group.waiting == 0, "it waits for the sync under way")
        settle()
        #expect(answered.withLock { $0 }.isEmpty)
        storage.holdSyncs(false)
        group.drain()
        #expect(answered.withLock { $0 } == ["first", "joined"])
        group.synchronize { result in answered.withLock { $0.append("clean \(result == .done)") } }
        #expect(answered.withLock { $0 }.last == "clean true", "answered at once")
        #expect(storage.syncs == 1)

        group.changed()
        group.synchronize { _ in answered.withLock { $0.append("changed") } }
        group.drain()
        #expect(answered.withLock { $0 }.last == "changed")
        #expect(storage.syncs == 2)
    }

    // A failed or full sync proves nothing: every waiter it served gets its result, and the next waiter syncs again.
    @Test(arguments: [SyncResult.failed(EIO), .full])
    func answersEveryWaiterWithTheResultAndSyncsAgain(outcome: SyncResult) {
        let storage = ScriptedBlockStorage()
        let group = SynchronizationGroup(storage: storage, label: "test.sync")
        let results = Mutex<[SyncResult]>([])
        storage.holdSyncs(true)
        switch outcome {
        case .failed(let error): storage.failNext("sync", with: error)
        default: storage.fill(writes: false, syncs: true)
        }
        group.changed()
        for _ in 0..<2 {
            group.synchronize { result in results.withLock { $0.append(result) } }
        }
        #expect(storage.waitForGate { $0 == .sync })
        group.synchronize { result in results.withLock { $0.append(result) } }
        storage.holdSyncs(false)
        group.drain()
        #expect(results.withLock { $0 } == [outcome, outcome, outcome])

        storage.fill(writes: false, syncs: false)
        group.synchronize { result in results.withLock { $0.append(result) } }
        group.drain()
        #expect(results.withLock { $0 }.last == .done)
        #expect(storage.syncs == 2, "the image is synced again")
    }

    // A line when a sync ends a minute after the first one counted, and at close for the syncs left.
    @Test func reportsAMinuteWithSlowSyncs() {
        let storage = ScriptedBlockStorage()
        let clock = Mutex(Duration.seconds(100))
        let lines = Mutex<[String]>([])
        // Each reading of the clock moves it on by `took`, so a sync takes that long by it.
        let took = Mutex(Duration.zero)
        let group = SynchronizationGroup(
            storage: storage, label: "test.sync", name: "TEST",
            now: {
                clock.withLock { now in
                    defer { now += took.withLock { $0 } }
                    return now
                }
            },
            notice: { line in lines.withLock { $0.append(line) } })
        func sync(taking duration: Duration) {
            took.withLock { $0 = duration }
            group.changed()
            group.synchronize { _ in }
            group.drain()
        }
        sync(taking: .milliseconds(4))
        sync(taking: .milliseconds(1500))
        group.synchronize { _ in }
        sync(taking: .milliseconds(2300))
        #expect(lines.withLock { $0 }.isEmpty)
        clock.withLock { $0 += .seconds(60) }
        sync(taking: .milliseconds(4))
        #expect(
            lines.withLock { $0 } == [
                "NVMe TEST: 2 of 3 syncs of the image took 1 s or more in 67 s, the longest 2.3 s; 1 waiters needed no sync of their own"
            ])
        clock.withLock { $0 += .seconds(60) }
        sync(taking: .milliseconds(4))
        #expect(lines.withLock { $0.count } == 1, "a minute without a slow sync says nothing")
        sync(taking: .milliseconds(1200))
        took.withLock { $0 = .zero }
        clock.withLock { $0 += .seconds(20) }
        group.close()
        #expect(
            lines.withLock { $0.last }
                == "NVMe TEST: 1 of 2 syncs of the image took 1 s or more in 22 s, the longest 1.2 s; 0 waiters needed no sync of their own"
        )
        group.close()
        #expect(lines.withLock { $0.count } == 2, "a close reports a count once")
    }

    func eventually(_ condition: () -> Bool) -> Bool {
        let deadline = Date.now.addingTimeInterval(5)
        while !condition() {
            guard Date.now < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return true
    }

    func settle() {
        Thread.sleep(forTimeInterval: 0.05)
    }
}
