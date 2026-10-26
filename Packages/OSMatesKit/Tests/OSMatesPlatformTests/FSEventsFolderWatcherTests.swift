import Foundation
import OSMatesApplication
import Synchronization
import Testing

@testable import OSMatesPlatform

// FSEvents of a share's folder, for the guest's watchers (ADR-0082 point 4).
@Suite(.timeLimit(.minutes(1))) struct FSEventsFolderWatcherTests {
    final class Heard: Sendable {
        let paths = Mutex<[String]>([])
    }

    // Collects what the watch hears until the test ends it.
    func listen(_ stream: AsyncStream<[FolderChange]>) -> (Heard, Task<Void, Never>) {
        let heard = Heard()
        let task = Task {
            for await batch in stream {
                heard.paths.withLock { $0 += batch.map(\.path) }
            }
        }
        return (heard, task)
    }

    func eventually(_ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func hearsAWriteACreateAndADeleteWithinASecond() async throws {
        let root = try HostFilesTests.temporaryRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "a.txt")
        try Data("a".utf8).write(to: file)
        let folder = root.path(percentEncoded: false)
        let (heard, task) = listen(
            FSEventsFolderWatcher().watch([folder], latency: .milliseconds(100), ignoringSelf: false))
        defer { task.cancel() }
        try await Task.sleep(for: .milliseconds(200))

        try Data("b".utf8).write(to: file)
        #expect(try await eventually { heard.paths.withLock { $0.contains(file.path(percentEncoded: false)) } })
        let created = root.appending(path: "new.txt")
        try Data().write(to: created)
        #expect(try await eventually { heard.paths.withLock { $0.contains(created.path(percentEncoded: false)) } })
        heard.paths.withLock { $0 = [] }
        try FileManager.default.removeItem(at: file)
        #expect(try await eventually { heard.paths.withLock { $0.contains(file.path(percentEncoded: false)) } })
    }

    // The engine's worker writes the guest's changes itself; another process's writes still come.
    @Test func leavesOutItsOwnWritesWhenAsked() async throws {
        let root = try HostFilesTests.temporaryRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (heard, task) = listen(
            FSEventsFolderWatcher().watch(
                [root.path(percentEncoded: false)], latency: .milliseconds(100), ignoringSelf: true))
        defer { task.cancel() }
        try await Task.sleep(for: .milliseconds(200))

        let own = root.appending(path: "own.txt")
        try Data("own".utf8).write(to: own)
        let other = root.appending(path: "other.txt")
        let touch = try Process.run(URL(filePath: "/usr/bin/touch"), arguments: [other.path(percentEncoded: false)])
        touch.waitUntilExit()
        #expect(try await eventually { heard.paths.withLock { $0.contains(other.path(percentEncoded: false)) } })
        #expect(!heard.paths.withLock { $0.contains(own.path(percentEncoded: false)) })
    }
}
