import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesStorage

// A running machine's share baseline outlives osmatesd, one file a machine in OSMates' own folder (ADR-0168).
@Suite struct FileShareWatchStoreTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-shares-\(UUID().uuidString)")
    var store: FileShareWatchStore { FileShareWatchStore(folder: folder) }

    @Test func isEmptyUntilSaved() throws {
        #expect(try store.machines().isEmpty)
        #expect(try store.load(VirtualMachineID()) == nil)
        try store.remove(VirtualMachineID())
    }

    @Test func listsAndRemovesByMachine() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = VirtualMachineID()
        let baseline = ShareBaseline(machine: "deb", shares: [], takenAt: Date(timeIntervalSince1970: 2_000_000_000))

        try store.save(baseline, of: id)

        #expect(try store.machines() == [id])
        try store.remove(id)
        #expect(try store.machines().isEmpty)
    }
}
