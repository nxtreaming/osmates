import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesStorage

// The machines of the trail's closed files, a file each in a folder of the test's own (ADR-0098 point 10).
@Suite(.timeLimit(.minutes(1))) struct FileAuditIndexStoreTests {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "osmates-audit-machines-\(UUID().uuidString)", directoryHint: .isDirectory)
    static let name = AuditFile.name(first: 1, at: Date(timeIntervalSince1970: 1_790_000_000))

    func summary() -> AuditFileMachines {
        var summary = AuditFileMachines()
        summary.add(
            AuditRecord(
                seq: 2, time: "2026-10-28T07:03:12.000Z", type: .event,
                machine: AuditMachine(id: VirtualMachineID(), name: "dev"),
                op: "created", detail: ["ephemeral": .bool(true)], prev: ""))
        summary.size = 512
        summary.lastHash = String(repeating: "a", count: 64)
        return summary
    }

    @Test func keepsASummaryOnlyItsOwnerReads() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FileAuditIndexStore(folder: folder)
        #expect(try store.summaries().isEmpty)
        let summary = summary()
        try store.save(summary, of: Self.name)
        #expect(try store.summaries() == [Self.name: summary])
        #expect(AuditFileMachines.machines([summary]).first?.isEphemeral == true)
        var status = stat()
        #expect(lstat(folder.appending(path: Self.name + ".json").path(percentEncoded: false), &status) == 0)
        #expect(status.st_mode & 0o777 == 0o600)
        #expect(lstat(folder.path(percentEncoded: false), &status) == 0 && status.st_mode & 0o777 == 0o700)
        try store.remove(Self.name)
        try store.remove(Self.name)
        #expect(try store.summaries().isEmpty)
    }

    // A name that is not the trail's never names a path.
    @Test func refusesANameThatIsNotATrailFile() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = FileAuditIndexStore(folder: folder)
        #expect(throws: StorageError.self) { try store.save(summary(), of: "../escape.jsonl") }
        #expect(throws: StorageError.self) { try store.save(summary(), of: "lock") }
    }
}
