import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// The Mac's changes to a share replayed at their paths in the guest (ADR-0082 point 4).
@Suite(.timeLimit(.minutes(1))) struct ShareEventReplayTests {
    static let work = SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))
    static let docs = SharedFolder(name: "docs", folder: URL(filePath: "/Users/dat/docs"), readOnly: true)
    static let root = SharePaths.linuxRoot

    let watcher = FakeFolderWatcher()
    let files = FakeHostFileSystem()
    let sent = Sent()

    final class Sent: Sendable {
        let batches = Mutex<[[ShareReplay]]>([])
        let events = Mutex<[VirtualMachineEvent.Kind]>([])
        let fresh = Mutex(true)
        // How many items of a batch read stale while `fresh` is false; nil is all of them.
        let staleItems = Mutex<Int?>(nil)
    }

    func replay(system: GuestOperatingSystem = .linux, engine: VirtualMachineEngineKind = .virtualization)
        -> ShareEventReplay
    {
        let sent = sent
        return ShareEventReplay(
            host: ShareEventReplay.Host(watcher: watcher, files: files), engine: engine, system: system,
            send: { items in
                sent.batches.withLock { $0.append(items) }
                let fresh = sent.fresh.withLock { $0 }
                let stale = fresh ? 0 : sent.staleItems.withLock { $0 } ?? items.count
                return ShareReplayResult(replayed: items.count - stale, unchanged: stale, fresh: fresh)
            },
            record: { event in sent.events.withLock { $0.append(event) } })
    }

    var batches: [[ShareReplay]] { sent.batches.withLock { $0 } }

    func file(_ path: String, seconds: Int64 = 1_800_000_000, nanoseconds: UInt32 = 0, size: Int = 1) {
        files[file: path] = Data(count: size)
        files.setModified(path, seconds: seconds, nanoseconds: nanoseconds)
    }

    // Long enough for a batch that should not come.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }

    @Test func replaysEachPathOncePerWindow() async throws {
        let replay = replay()
        await replay.serve([Self.work], root: Self.root)
        #expect(watcher.openWatches.map(\.latency) == [.milliseconds(100)])
        file("/Users/dat/work/a.c", nanoseconds: 7)
        watcher.send([FolderChange(path: "/Users/dat/work/a.c"), FolderChange(path: "/Users/dat/work/a.c")])
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { batches.count == 1 }
        #expect(batches == [[ShareReplay(path: "/mnt/osmates/work/a.c", seconds: 1_800_000_000, nanoseconds: 7)]])
    }

    @Test func aGonePathReplaysItsFolder() async throws {
        let replay = replay()
        await replay.serve([Self.work], root: Self.root)
        files.addFolder("/Users/dat/work/src")
        files.setModified("/Users/dat/work/src", seconds: 1_800_000_100)
        watcher.send([FolderChange(path: "/Users/dat/work/src/gone.c")])
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { batches.count == 1 }
        #expect(batches.first?.map(\.path) == ["/mnt/osmates/work/src"])
    }

    // Virtualization.framework refuses a time on a share's own folder (EPERM, as root and as the account, through a
    // path or a descriptor), so a deletion there replays nothing; the engine's file server takes it.
    @Test(arguments: [VirtualMachineEngineKind.virtualization, .hypervisor])
    func aDeletionInAShareRootReplaysTheRootOnTheEngineOnly(engine: VirtualMachineEngineKind) async throws {
        let replay = replay(engine: engine)
        await replay.serve([Self.work], root: Self.root)
        files.addFolder("/Users/dat/work")
        files.setModified("/Users/dat/work", seconds: 1_800_000_100)
        file("/Users/dat/work/kept.c")
        watcher.send([FolderChange(path: "/Users/dat/work/gone.c"), FolderChange(path: "/Users/dat/work/kept.c")])
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { batches.count == 1 }
        let expected =
            engine == .virtualization
            ? ["/mnt/osmates/work/kept.c"] : ["/mnt/osmates/work", "/mnt/osmates/work/kept.c"]
        #expect(batches.first?.map(\.path) == expected)
    }

    @Test func dropsItsOwnEchoAndTakesALaterChange() async throws {
        let replay = replay()
        await replay.serve([Self.work], root: Self.root)
        file("/Users/dat/work/a.c")
        watcher.send([FolderChange(path: "/Users/dat/work/a.c")])
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { batches.count == 1 }
        watcher.send([FolderChange(path: "/Users/dat/work/a.c")])
        try await settle()
        #expect(batches.count == 1, "the same time and size again is the replay's own")
        file("/Users/dat/work/a.c", seconds: 1_800_000_001)
        watcher.send([FolderChange(path: "/Users/dat/work/a.c")])
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { batches.count == 2 }
    }

    @Test func manyPathsReplayTheirFolders() async throws {
        let replay = replay()
        await replay.serve([Self.work], root: Self.root)
        let paths = (0...ShareReplay.maximumItems).map { "/Users/dat/work/many/f\($0)" }
        for path in paths {
            file(path)
        }
        files.addFolder("/Users/dat/work/many")
        watcher.send(paths.map { FolderChange(path: $0) })
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { batches.count == 1 }
        #expect(batches.first?.map(\.path) == ["/mnt/osmates/work/many"])
        #expect(sent.events.withLock { $0 } == [.shareReplayCollapsed(paths: ShareReplay.maximumItems + 1)])
    }

    @Test func aFolderToScanAgainIsReplayed() async throws {
        let replay = replay()
        await replay.serve([Self.work], root: Self.root)
        files.addFolder("/Users/dat/work/src")
        watcher.send([FolderChange(path: "/Users/dat/work/src", mustScan: true)])
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { batches.count == 1 }
        #expect(batches.first?.map(\.path) == ["/mnt/osmates/work/src"])
    }

    @Test(arguments: [GuestOperatingSystem.linux, .windows])
    func aReadOnlyShareDropsPagesInLinuxOnly(system: GuestOperatingSystem) async throws {
        let replay = replay(system: system)
        let root = system == .windows ? "Z:\\" : Self.root
        await replay.serve([Self.docs], root: root)
        file("/Users/dat/docs/a.txt")
        watcher.send([FolderChange(path: "/Users/dat/docs/a.txt")])
        if system == .linux {
            try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { batches.count == 1 }
            #expect(batches.first?.allSatisfy(\.readOnly) == true)
        } else {
            try await settle()
            #expect(watcher.watches.isEmpty && batches.isEmpty)
        }
    }

    @Test func aShareWithoutEventsAndARemovedShareAreNotWatched() async throws {
        let replay = replay()
        let quiet = SharedFolder(name: "quiet", folder: URL(filePath: "/Users/dat/quiet"), events: false)
        await replay.serve([Self.work, Self.docs, quiet], root: Self.root)
        #expect(watcher.openWatches.map { Set($0.folders) } == [["/Users/dat/work", "/Users/dat/docs"]])
        await replay.serve([Self.docs], root: Self.root)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            watcher.openWatches.map(\.folders) == [["/Users/dat/docs"]]
        }
        await replay.stop()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { watcher.openWatches.isEmpty }
    }

    @Test func theEnginesWatchesLeaveOutTheWorkersOwnWrites() async throws {
        let replay = replay(engine: .hypervisor)
        await replay.serve([Self.work], root: Self.root)
        #expect(watcher.openWatches.first?.ignoringSelf == true)
    }

    // macOS's client may keep times stale; replay then stops rather than set an older one, once batches in a row read
    // nothing fresh.
    @Test func turnsItselfOffWhenTheGuestReadsStaleTimes() async throws {
        sent.fresh.withLock { $0 = false }
        let replay = replay(system: .macOS)
        await replay.serve([Self.work], root: SharePaths.macOSRoot)
        for index in 1...ShareEventReplay.staleBatches {
            #expect(sent.events.withLock { $0.isEmpty }, "still on after \(index - 1) stale batches")
            file("/Users/dat/work/a\(index).c")
            watcher.send([FolderChange(path: "/Users/dat/work/a\(index).c")])
            try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { batches.count == index }
        }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { sent.events.withLock { !$0.isEmpty } }
        guard case .shareReplayOff = sent.events.withLock({ $0.first }) else {
            Issue.record("Replay says it is off.")
            return
        }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { watcher.openWatches.isEmpty }
        await replay.serve([Self.work], root: SharePaths.macOSRoot)
        #expect(watcher.openWatches.isEmpty, "it stays off")
        #expect(await replay.offReason?.contains("late") == true)
    }

    // A file the Mac replaced by a rename may read stale alone while the others replay.
    @Test func staysOnWhenOnlySomeItemsReadStale() async throws {
        sent.fresh.withLock { $0 = false }
        sent.staleItems.withLock { $0 = 1 }
        let replay = replay(system: .macOS)
        await replay.serve([Self.work], root: SharePaths.macOSRoot)
        for index in 1...(ShareEventReplay.staleBatches + 1) {
            file("/Users/dat/work/a\(index).c")
            file("/Users/dat/work/b\(index).c")
            watcher.send([
                FolderChange(path: "/Users/dat/work/a\(index).c"), FolderChange(path: "/Users/dat/work/b\(index).c"),
            ])
            try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { batches.count == index }
        }
        try await settle()
        #expect(sent.events.withLock { $0.isEmpty } && !watcher.openWatches.isEmpty)
        #expect(await replay.offReason == nil)
    }
}
