import CoreServices
import Foundation
import OSMatesApplication
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesPlatform

// FSEvents of a share's folder, for the guest's watchers (ADR-0082 point 4): the watcher's own part over events a test
// hands it, and one real stream.
@Suite(.timeLimit(.minutes(2))) struct FSEventsFolderWatcherTests {
    // FSEvents as a test plays it: what the watcher asked for, and its batches handed back in order.
    final class Played: Sendable {
        struct Asked: Sendable {
            var folders: [String]
            var latency: Double
            var flags: FSEventStreamCreateFlags
        }

        // A struct, not a tuple, for the closure it holds.
        private struct State {
            var asked: [Asked] = []
            var deliver: (@Sendable ([FSEventsFolderWatcher.Event]) -> Void)?
            var ended = 0
        }

        private let state = Mutex(State())
        private let starts: Bool

        init(starts: Bool = true) {
            self.starts = starts
        }

        var asked: [Asked] { state.withLock { $0.asked } }
        var ended: Int { state.withLock { $0.ended } }

        var source: FSEventsFolderWatcher.Source {
            { [self] folders, latency, flags, deliver in
                state.withLock { state in
                    state.asked.append(Asked(folders: folders, latency: latency, flags: flags))
                    state.deliver = deliver
                }
                guard starts else { return nil }
                return { [self] in state.withLock { $0.ended += 1 } }
            }
        }

        func play(_ events: [(String, Int)]) {
            let deliver = state.withLock { $0.deliver }
            deliver?(events.map { FSEventsFolderWatcher.Event(path: $0.0, flags: $0.1) })
        }
    }

    static let modified = kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile
    static let created = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile
    static let removed = kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsFile

    // A folder given by a link to it, so its path is not its real one on any host.
    static func linkedFolder() throws -> (folder: String, target: String, container: URL) {
        let container = FileManager.default.temporaryDirectory.appending(path: "osmates-watch-\(UUID().uuidString)")
        let target = container.appending(path: "folder")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = container.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        return (link.path(percentEncoded: false), target.path(percentEncoded: false), container)
    }

    // FSEvents names a folder by its real path, and the watcher hands each change back below the folder as given.
    @Test func reportsAWriteACreateAndADeleteBelowTheFolderAsItWasGiven() async throws {
        let (folder, target, container) = try Self.linkedFolder()
        defer { try? FileManager.default.removeItem(at: container) }
        let real = FSEventsFolderWatcher.realPath(of: folder)
        #expect(real == FSEventsFolderWatcher.realPath(of: target), "\(folder) is \(real)")
        let played = Played()
        var batches = FSEventsFolderWatcher(source: played.source).watch(
            [folder], latency: .milliseconds(100), ignoringSelf: false
        ).makeAsyncIterator()

        #expect(played.asked.map(\.folders) == [[real]])
        #expect(played.asked.first?.latency == 0.1)
        played.play([("\(real)/a.txt", Self.modified)])
        let written = await batches.next()
        played.play([("\(real)/sub/new.txt", Self.created), ("\(real)/a.txt", Self.removed)])
        let createdAndDeleted = await batches.next()

        #expect(written == [FolderChange(path: "\(folder)/a.txt")])
        #expect(
            createdAndDeleted == [FolderChange(path: "\(folder)/sub/new.txt"), FolderChange(path: "\(folder)/a.txt")])
    }

    // A batch keeps FSEvents' coalesced order, leaves out a path beside the folder, and says when the folder must be
    // looked at again; a batch of paths outside the folders is no batch at all.
    @Test func leavesOutPathsOutsideTheFolderAndTellsWhatMustBeScanned() async throws {
        let played = Played()
        var batches = FSEventsFolderWatcher(source: played.source).watch(
            ["/Users/me/work", "/Users/me/docs"], latency: .milliseconds(250), ignoringSelf: false
        ).makeAsyncIterator()

        played.play([("/Users/me/workshop/a.txt", Self.modified), ("/Users/me/other.txt", Self.modified)])
        played.play([
            ("/Users/me/work", kFSEventStreamEventFlagRootChanged),
            ("/Users/me/docs/deep", kFSEventStreamEventFlagMustScanSubDirs),
            ("/Users/me/work/b.txt", Self.modified),
            ("/Users/me/work/b.txt", Self.modified | kFSEventStreamEventFlagItemInodeMetaMod),
        ])

        let batch = await batches.next()

        #expect(played.asked.first?.latency == 0.25)
        #expect(
            batch == [
                FolderChange(path: "/Users/me/work", mustScan: true),
                FolderChange(path: "/Users/me/docs/deep", mustScan: true),
                FolderChange(path: "/Users/me/work/b.txt"),
                FolderChange(path: "/Users/me/work/b.txt"),
            ])
    }

    // The engine's worker writes the guest's changes itself, so a watch for the guest asks FSEvents to leave this
    // process's own writes out; any other asks for them all, and every watch asks per file, at once.
    @Test func asksFSEventsToLeaveOutItsOwnWritesOnlyWhenTold() {
        let played = Played()
        _ = FSEventsFolderWatcher(source: played.source).watch(["/a"], latency: .zero, ignoringSelf: true)
        _ = FSEventsFolderWatcher(source: played.source).watch(["/a"], latency: .zero, ignoringSelf: false)

        let always = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagUseCFTypes)
        let ignoreSelf = FSEventStreamCreateFlags(kFSEventStreamCreateFlagIgnoreSelf)
        #expect(played.asked.map(\.flags) == [always | ignoreSelf, always])
    }

    // A reader that falls behind gets the newest 64 batches; a reader that stops ends the stream, and a stream FSEvents
    // would not start ends the watch at once.
    @Test func keepsTheNewestBatchesAndEndsWithTheReader() async throws {
        let played = Played()
        let stream = FSEventsFolderWatcher(source: played.source).watch(
            ["/w"], latency: .milliseconds(100), ignoringSelf: false)
        for index in 0..<70 {
            played.play([("/w/\(index)", Self.modified)])
        }
        let heard = Mutex<[String]>([])
        let reading = Task {
            for await batch in stream {
                heard.withLock { $0 += batch.map(\.path) }
            }
        }
        #expect(
            try await Waiting.until(on: ContinuousClock(), timeout: .seconds(30), every: .milliseconds(5)) {
                heard.withLock { $0.count } == 64
            })
        #expect(heard.withLock { $0 } == (6..<70).map { "/w/\($0)" })
        #expect(played.ended == 0)

        reading.cancel()
        await reading.value
        #expect(played.ended == 1)

        var refused = FSEventsFolderWatcher(source: Played(starts: false).source).watch(
            ["/w"], latency: .zero, ignoringSelf: false
        ).makeAsyncIterator()
        let none = await refused.next()
        #expect(none == nil)
    }

    // A real stream: fseventsd hands this process another process's write below a folder given by a path that is not
    // its real one, and leaves out this process's own write made before it.
    @Test func fseventsdDeliversAnotherProcesssWriteAndLeavesOutThisOnesOwn() async throws {
        let (folder, _, container) = try Self.linkedFolder()
        defer { try? FileManager.default.removeItem(at: container) }
        let stream = FSEventsFolderWatcher().watch([folder], latency: .milliseconds(100), ignoringSelf: true)

        let own = "\(folder)/own.txt"
        try Data("own".utf8).write(to: URL(filePath: own))
        let other = "\(folder)/other.txt"
        #expect(try await HostTool.run("/usr/bin/touch", [other]).status == 0)

        // fseventsd, another process, took 4 s to hand on a write under load; the wait is for it, batch by batch.
        let heard = Mutex<[String]>([])
        let came = try? await withDeadline(.seconds(60)) {
            for await batch in stream {
                let paths = heard.withLock { heard in
                    heard += batch.map(\.path)
                    return heard
                }
                if paths.contains(other) { return true }
            }
            return false
        }
        #expect(came == true, "fseventsd handed on \(heard.withLock { $0 }) in 60 s, not \(other)")
        // FSEvents hands events on in their order, so the earlier write would have come by now.
        #expect(!heard.withLock { $0.contains(own) })
    }
}
