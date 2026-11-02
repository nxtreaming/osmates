import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesStorage

// Recordings on a real volume, in a folder of the test's own: only their owner reads them, backups leave them out,
// lines and events are whole appends, and a screen is written once (ADR-0101 point 9).
@Suite(.timeLimit(.minutes(1))) struct FileRecordingStoreTests {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "osmates-recordings-\(UUID().uuidString)", directoryHint: .isDirectory)
    static let machine = RecordedMachine(
        id: VirtualMachineID(), name: "dev", system: .linux, engine: .virtualization, setting: .on)
    static let actor = AuditActor(kind: .agent, session: "500@1", client: "claude-code")
    static let date = Date(timeIntervalSince1970: 1_790_000_000)

    var store: FileRecordingStore {
        FileRecordingStore(folder: folder)
    }

    func mode(_ url: URL) -> mode_t {
        var status = stat()
        return lstat(url.path(percentEncoded: false), &status) == 0 ? status.st_mode & 0o777 : 0
    }

    func open(_ store: FileRecordingStore, closing: Bool = false) throws -> RecordingID {
        let id = RecordingID()
        try store.create(id, machine: Self.machine.id)
        try store.append(
            try RecordingIndexLine.open(at: Self.date, seq: 1, by: Self.actor, machine: Self.machine).line,
            to: RecordingFiles.index, of: id, machine: Self.machine.id)
        if closing {
            try store.append(
                try RecordingIndexLine.close(at: Self.date, reason: .sessionEnded, calls: 1, files: 0, bytes: 1).line,
                to: RecordingFiles.index, of: id, machine: Self.machine.id)
        }
        return id
    }

    @Test func makesAFolderOnlyItsOwnerReadsAndBackupsLeaveOut() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = store
        try store.prepare()
        #expect(mode(folder) == 0o700)
        let values = try URL(filePath: folder.path(percentEncoded: false)).resourceValues(forKeys: [
            .isExcludedFromBackupKey
        ])
        #expect(values.isExcludedFromBackup == true)
        let id = try open(store)
        let recording = store.folder(of: id, machine: Self.machine.id)
        #expect(mode(recording) == 0o700 && mode(recording.deletingLastPathComponent()) == 0o700)
        #expect(mode(recording.appending(path: "screens")) == 0o700)
        #expect(mode(recording.appending(path: RecordingFiles.index)) == 0o600)
        #expect(
            FileRecordingStore.defaultFolder.path(percentEncoded: false).hasSuffix(
                "Library/Application Support/OSMates/Recordings/"))
    }

    @Test func writesAScreenOnce() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = store
        let id = try open(store)
        #expect(try store.writeOnce(Data([1]), named: "screens/a.png", of: id, machine: Self.machine.id))
        #expect(try !store.writeOnce(Data([2]), named: "screens/a.png", of: id, machine: Self.machine.id))
        let file = store.folder(of: id, machine: Self.machine.id).appending(path: "screens/a.png")
        #expect(try Data(contentsOf: file) == Data([1]) && mode(file) == 0o600)
        let names = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        #expect(names == ["a.png"], "no temporary file is left")
    }

    // A video the worker wrote is measured where it lies, and a link is not followed (ADR-0101 point 13).
    @Test func measuresAVideoTheWorkerWrote() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = store
        let id = try open(store)
        let recording = store.folder(of: id, machine: Self.machine.id)
        try Data(count: 1234).write(to: recording.appending(path: "video-1.mp4"))
        #expect(try store.size(of: "video-1.mp4", of: id, machine: Self.machine.id) == 1234)
        try FileManager.default.createSymbolicLink(
            at: recording.appending(path: "video-2.mp4"), withDestinationURL: recording.appending(path: "video-1.mp4"))
        #expect(throws: (any Error).self) { try store.size(of: "video-2.mp4", of: id, machine: Self.machine.id) }
        #expect(throws: (any Error).self) { try store.size(of: "video-3.mp4", of: id, machine: Self.machine.id) }
    }

    // A process of the person's can put a pipe or a link where the index names a file; osmatesd's close of a recording
    // left open then neither waits nor reads elsewhere (ADR-0101 point 10).
    @Test func readsAndAppendsOnlyPlainFiles() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = store
        let id = try open(store)
        let machine = Self.machine.id
        let recording = store.folder(of: id, machine: machine)
        let cast = "exec/\(JobID()).cast"
        #expect(mkfifo(recording.appending(path: cast).path(percentEncoded: false), 0o600) == 0)
        try Data("outside".utf8).write(to: folder.appending(path: "outside"))
        try FileManager.default.createSymbolicLink(
            at: recording.appending(path: "video-1.mp4"), withDestinationURL: folder.appending(path: "outside"))
        let refused = Locked<[Bool]?>(nil)
        Thread {
            let marker = Data("[1,\"m\",\"recording closed\"]\n".utf8)
            let calls: [() throws -> Void] = [
                { _ = try store.sha256(of: cast, of: id, machine: machine) },
                { _ = try store.size(of: cast, of: id, machine: machine) },
                { try store.append(marker, to: cast, of: id, machine: machine) },
                { _ = try store.sha256(of: "video-1.mp4", of: id, machine: machine) },
            ]
            let outcomes = calls.map { (try? $0()) == nil }
            refused.withLock { $0 = outcomes }
        }.start()
        let done = try await Waiting.until(on: ContinuousClock(), timeout: .seconds(10), every: .milliseconds(10)) {
            refused.value != nil
        }
        #expect(done && refused.value == [true, true, true, true])
    }

    @Test func appendsWholeLines() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = store
        let id = try open(store)
        let cast = "exec/\(JobID()).cast"
        for index in 0..<3 {
            try store.append(Data("[\(index),\"o\",\"x\"]\n".utf8), to: cast, of: id, machine: Self.machine.id)
        }
        let data = try Data(contentsOf: store.folder(of: id, machine: Self.machine.id).appending(path: cast))
        #expect(String(decoding: data, as: UTF8.self) == "[0,\"o\",\"x\"]\n[1,\"o\",\"x\"]\n[2,\"o\",\"x\"]\n")
        #expect(try store.sha256(of: cast, of: id, machine: Self.machine.id) == AuditDigest.sha256Hex(data))
    }

    // As a power loss or a short write leaves one; the close after it stays a line of its own.
    @Test func endsATornLineBeforeTheNext() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = store
        let id = try open(store)
        try store.append(Data("{\"type\":\"scr".utf8), to: RecordingFiles.index, of: id, machine: Self.machine.id)
        let close = try RecordingIndexLine.close(at: Self.date, reason: .leftOpen, calls: 0, files: 0, bytes: 1).line
        try store.append(close, to: RecordingFiles.index, of: id, machine: Self.machine.id)
        let listed = try #require(try store.list().first { $0.id == id })
        #expect(listed.close?.closeReason == .leftOpen)
        let page = try store.index(of: id, after: 0, limit: 10, maxBytes: 1 << 20)
        #expect(page.lines.count == 3 && !page.isOpen && page.lines[1] == Data("{\"type\":\"scr".utf8))
    }

    @Test func listsSizesAndTheFirstAndLastLine() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = store
        let running = try open(store)
        let ended = try open(store, closing: true)
        try store.append(Data("{\"type\":".utf8), to: RecordingFiles.index, of: running, machine: Self.machine.id)
        _ = try store.writeOnce(Data(count: 100), named: "screens/b.png", of: ended, machine: Self.machine.id)
        let listed = try store.list()
        let first = try #require(listed.first { $0.id == running })
        let second = try #require(listed.first { $0.id == ended })
        #expect(first.open?.machine == Self.machine && first.close == nil, "an incomplete line is not a close")
        #expect(second.close?.closeReason == .sessionEnded && second.opened == Self.date)
        let index = try Data(
            contentsOf: store.folder(of: ended, machine: Self.machine.id).appending(path: "index.jsonl"))
        #expect(second.bytes == UInt64(index.count) + 100 && second.machine == Self.machine.id)
    }

    @Test func pagesTheIndex() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = store
        let id = try open(store)
        for seq in 2...6 {
            try store.append(
                try RecordingIndexLine.input(at: Self.date, seq: UInt64(seq), pointer: [], more: 0).line,
                to: RecordingFiles.index, of: id, machine: Self.machine.id)
        }
        let first = try store.index(of: id, after: 0, limit: 4, maxBytes: 1 << 20)
        #expect(first.lines.count == 4 && first.next == 4 && first.isOpen)
        #expect(
            try RecordingIndexLine.parse(first.lines[0]).type == .open && first.lines.allSatisfy { $0.last != 0x0A })
        let rest = try store.index(of: id, after: 4, limit: 4, maxBytes: 1 << 20)
        #expect(rest.lines.count == 2 && rest.next == nil)
        #expect(try store.index(of: id, after: 0, limit: 100, maxBytes: 10).lines.count == 1, "at least one line")
        #expect(first.folder == store.folder(of: id, machine: Self.machine.id))
        #expect(throws: ServiceError.self) { try store.index(of: RecordingID(), after: 0, limit: 1, maxBytes: 1) }
    }

    @Test func removesARecordingAndAnEmptyMachineFolder() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = store
        let first = try open(store)
        let second = try open(store)
        let machineFolder = store.folder(of: first, machine: Self.machine.id).deletingLastPathComponent()
        try store.remove(first, machine: Self.machine.id)
        #expect(FileManager.default.fileExists(atPath: machineFolder.path(percentEncoded: false)))
        try store.remove(second, machine: Self.machine.id)
        #expect(!FileManager.default.fileExists(atPath: machineFolder.path(percentEncoded: false)))
        #expect(try store.list().isEmpty)
    }

    @Test func measuresRoomAsTheLibraryDoes() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = store
        try store.prepare()
        let room = try #require(store.availableRoom())
        let library = try FileMachineStore.volume(holding: folder).free
        // Both read f_bavail of one volume; other writers move it between the two reads.
        #expect(room.distance(to: library).magnitude < 64 << 20)
    }
}
