import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesStorage

// The watchdog's restarts outlive osmatesd, beside its other records (ADR-0158).
@Suite struct FileWatchdogRestartStoreTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-watchdog-\(UUID().uuidString)")
    var store: FileWatchdogRestartStore {
        FileWatchdogRestartStore(file: folder.appending(path: "OSMates/\(Watchdog.record)"))
    }

    @Test func isEmptyUntilSaved() throws {
        #expect(try store.load().isEmpty)
    }

    @Test func roundTripsByMachine() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (dev, ci) = (VirtualMachineID(), VirtualMachineID())
        let saved = [
            dev: WatchdogRestarts(dates: [Date(timeIntervalSince1970: 2_000_000_000)]),
            ci: WatchdogRestarts(dates: [600.0, 1_200].map { Date(timeIntervalSince1970: 2_000_000_000 + $0) }),
        ]

        try store.save(saved)

        #expect(try store.load() == saved)
        let text = try String(contentsOf: store.file, encoding: .utf8)
        #expect(text.contains("\"\(dev)\"") && text.contains("2033-05-18T03:33:20Z"))
        #expect(
            FilePermissionStore.defaultFile.deletingLastPathComponent()
                == FileWatchdogRestartStore.defaultFile.deletingLastPathComponent())
    }

    @Test func anUnreadableRecordSaysSo() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(
            at: store.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.file)

        #expect(throws: StorageError.self) { try store.load() }
    }
}
