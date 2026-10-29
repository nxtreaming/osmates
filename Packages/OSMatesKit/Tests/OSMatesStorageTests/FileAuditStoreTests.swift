import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesStorage

// The trail's files on a real volume, in a folder of the test's own: append-only while written, immutable once closed,
// and a file another process moved or wrote to is noticed (ADR-0098 point 5).
@Suite(.timeLimit(.minutes(1))) struct FileAuditStoreTests {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "osmates-audit-\(UUID().uuidString)", directoryHint: .isDirectory)
    static let name = AuditFile.name(first: 1, at: Date(timeIntervalSince1970: 1_790_000_000))

    func line(_ text: String = "first") -> Data {
        Data("{\"line\":\"\(text)\"}\n".utf8)
    }

    func path(_ name: String = name) -> String {
        folder.appending(path: name).path(percentEncoded: false)
    }

    func flags(_ name: String = name) -> UInt32 {
        var status = stat()
        return lstat(path(name), &status) == 0 ? status.st_flags : 0
    }

    // The flags come off first, as only within this test's folder.
    func removeFolder() {
        if let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) {
            for name in names {
                lchflags(path(name), 0)
            }
        }
        try? FileManager.default.removeItem(at: folder)
    }

    func errno(of body: () -> Int32) -> Int32 {
        body() == -1 ? Darwin.errno : 0
    }

    @Test func makesAFileOnlyItsOwnerReadsWithAppendOnly() throws {
        defer { removeFolder() }
        let store = FileAuditStore(folder: folder)
        #expect(try store.lock())
        try store.begin(Self.name, first: line())
        var status = stat()
        #expect(lstat(path(), &status) == 0)
        #expect(status.st_mode & 0o777 == 0o600)
        #expect(flags() & UInt32(UF_APPEND) != 0)
        #expect(lstat(folder.path(percentEncoded: false), &status) == 0 && status.st_mode & 0o777 == 0o700)
        try store.append(line("second"))
        #expect(try store.read(Self.name, from: 0, upTo: nil) == line() + line("second"))
        try store.close()
    }

    @Test func refusesTruncationRewriteRenameAndUnlinkOfItsFiles() throws {
        defer { removeFolder() }
        let store = FileAuditStore(folder: folder)
        try store.begin(Self.name, first: line())
        #expect(errno { open(path(), O_WRONLY | O_TRUNC) } == EPERM)
        #expect(errno { open(path(), O_WRONLY) } == EPERM)
        #expect(errno { truncate(path(), 0) } == EPERM)
        #expect(errno { rename(path(), path("other.jsonl")) } == EPERM)
        #expect(errno { unlink(path()) } == EPERM)
        #expect(try store.read(Self.name, from: 0, upTo: nil) == line())
        try store.close()
    }

    @Test func closesAFileImmutable() throws {
        defer { removeFolder() }
        let store = FileAuditStore(folder: folder)
        try store.begin(Self.name, first: line())
        try store.close()
        #expect(flags() & UInt32(UF_IMMUTABLE) != 0 && flags() & UInt32(UF_APPEND) == 0)
        #expect(errno { open(path(), O_WRONLY | O_APPEND) } == EPERM)
        #expect(errno { unlink(path()) } == EPERM)
    }

    @Test func removesAFileItClosed() throws {
        defer { removeFolder() }
        let store = FileAuditStore(folder: folder)
        try store.begin(Self.name, first: line())
        try store.close()
        try store.seal(Self.name)
        #expect(try store.list().map(\.name) == [Self.name])
        try store.remove(Self.name)
        #expect(!FileManager.default.fileExists(atPath: path()))
        #expect(try store.list().isEmpty)
    }

    @Test func noticesItsFileMovedRemovedOrGrownByAnother() throws {
        defer { removeFolder() }
        let store = FileAuditStore(folder: folder)
        try store.begin(Self.name, first: line())
        let other = open(path(), O_WRONLY | O_APPEND)
        #expect(other >= 0, "UF_APPEND takes appends")
        _ = "forged\n".withCString { Darwin.write(other, $0, 7) }
        close(other)
        #expect(throws: AuditStoreError.changed(by: 7)) { try store.append(line("second")) }
        try store.close()

        let second = AuditFile.name(first: 2, at: Date(timeIntervalSince1970: 1_790_000_100))
        try store.begin(second, first: line())
        lchflags(path(second), 0)
        #expect(rename(path(second), path("moved.jsonl")) == 0)
        #expect(throws: AuditStoreError.moved) { try store.append(line("second")) }
        try store.close()

        let third = AuditFile.name(first: 3, at: Date(timeIntervalSince1970: 1_790_000_200))
        try store.begin(third, first: line())
        lchflags(path(third), 0)
        #expect(unlink(path(third)) == 0)
        #expect(throws: AuditStoreError.moved) { try store.append(line("second")) }
        try store.close()
    }

    @Test func readsUpToALength() throws {
        defer { removeFolder() }
        let store = FileAuditStore(folder: folder)
        try store.begin(Self.name, first: line())
        try store.append(line("second"))
        #expect(try store.read(Self.name, from: 0, upTo: UInt64(line().count)) == line())
        #expect(try store.read(Self.name, from: 0, upTo: 1_000_000) == line() + line("second"))
        try store.close()
    }

    // A page seeks to its cursor instead of reading the file again (ADR-0107 point 8).
    @Test func readsARangeFromAnOffset() throws {
        defer { removeFolder() }
        let store = FileAuditStore(folder: folder)
        try store.begin(Self.name, first: line())
        try store.append(line("second"))
        try store.append(line("third"))
        let start = UInt64(line().count)
        let end = start + UInt64(line("second").count)
        #expect(try store.read(Self.name, from: start, upTo: end) == line("second"))
        #expect(try store.read(Self.name, from: start, upTo: nil) == line("second") + line("third"))
        #expect(try store.read(Self.name, from: end, upTo: start) == Data())
        try store.close()
    }

    // Names without opening: a file no read can open is still listed.
    @Test func listsNamesWithoutOpeningFiles() throws {
        defer { removeFolder() }
        let store = FileAuditStore(folder: folder)
        try store.begin(Self.name, first: line())
        try store.close()
        let other = AuditFile.name(first: 9, at: Date(timeIntervalSince1970: 1_790_100_000))
        try Data().write(to: folder.appending(path: other))
        chmod(path(other), 0)
        try Data().write(to: folder.appending(path: "notes.txt"))
        #expect(try Set(store.fileNames()) == [Self.name, other])
        #expect(throws: (any Error).self) { try store.read(other, from: 0, upTo: nil) }
    }

    // A link named as a trail file is listed by name but never read through.
    @Test func refusesALinkInTheFolder() throws {
        defer { removeFolder() }
        let store = FileAuditStore(folder: folder)
        try store.begin(Self.name, first: line())
        try store.close()
        let target = folder.appending(path: "elsewhere")
        try line("elsewhere").write(to: target)
        let link = AuditFile.name(first: 9, at: Date(timeIntervalSince1970: 1_790_100_000))
        try FileManager.default.createSymbolicLink(
            atPath: path(link), withDestinationPath: target.path(percentEncoded: false))
        #expect(try Set(store.fileNames()) == [Self.name, link])
        #expect(throws: (any Error).self) { try store.read(link, from: 0, upTo: nil) }
    }

    // Descriptors of this store's files open in the process, and whether each closes on exec.
    func descriptors() -> [(descriptor: Int32, closesOnExec: Bool)] {
        (0..<getdtablesize()).compactMap { descriptor in
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
            let path = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            guard path.hasSuffix(".jsonl"), path.contains(folder.lastPathComponent) else { return nil }
            return (descriptor, fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0)
        }
    }

    // No child osmatesd starts inherits a descriptor that can still append to a file made immutable, and a new file
    // ends the one still open.
    @Test func keepsItsDescriptorsFromChildrenAndEndsTheFileBeforeTheNext() throws {
        defer { removeFolder() }
        let store = FileAuditStore(folder: folder)
        try store.begin(Self.name, first: line())
        let open = descriptors()
        #expect(open.count == 2, "the file and the sync queue's duplicate")
        #expect(open.allSatisfy { $0.closesOnExec })

        let second = AuditFile.name(first: 2, at: Date(timeIntervalSince1970: 1_790_000_100))
        try store.begin(second, first: line())
        #expect(flags() & UInt32(UF_IMMUTABLE) != 0)
        #expect(flags(second) & UInt32(UF_APPEND) != 0)
        #expect(descriptors().count == 2)
        try store.close()
        #expect(descriptors().isEmpty)
    }

    @Test func runsWhatWaitsForTheDriveAfterTheLines() async throws {
        defer { removeFolder() }
        let store = FileAuditStore(folder: folder)
        try store.begin(Self.name, first: line())
        try store.append(line("second"))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.whenDurable { continuation.resume() }
        }
        try store.close()
    }

    @Test func takesTheLockOnce() throws {
        defer { removeFolder() }
        let first = FileAuditStore(folder: folder)
        let second = FileAuditStore(folder: folder)
        #expect(try first.lock())
        #expect(try first.lock())
        #expect(try !second.lock())
        first.unlock()
        #expect(try second.lock())
        second.unlock()
    }

    @Test func listsWhatEachFileHolds() throws {
        defer { removeFolder() }
        let store = FileAuditStore(folder: folder)
        var hash = AuditLine.genesis
        var data = Data()
        for seq in 1...3 {
            let record = AuditRecord(
                seq: UInt64(seq), time: "2026-10-28T07:03:1\(seq).000Z", type: .call, op: "x", prev: hash)
            let encoded = try AuditLine.encode(record)
            hash = encoded.hash
            data += encoded.line
        }
        try store.begin(Self.name, first: data)
        let summary = try #require(try store.list().first)
        #expect(summary.first == 1 && summary.last == 3 && summary.lastHash == hash)
        #expect(summary.size == UInt64(data.count) && summary.lastTime != nil)
        #expect(abs(summary.modified?.timeIntervalSinceNow ?? .infinity) < 60)
        try store.close()
    }
}
