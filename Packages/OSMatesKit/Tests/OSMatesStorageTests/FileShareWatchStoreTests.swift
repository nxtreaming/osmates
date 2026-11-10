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

    @Test func roundTripsByMachine() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let id = VirtualMachineID()
        let share = SharedFolder(name: "repo", folder: URL(filePath: "/Users/dat/repo"))
        let scan = ShareScan(
            items: [
                ".git/hooks/pre-commit": ShareScan.Item(mark: .file(sha256: "ab", executable: true), groups: [.hooks]),
                ".vscode": ShareScan.Item(mark: .link(target: "/x"), groups: [.agents, .editorAndShell]),
                "big/Makefile": ShareScan.Item(
                    mark: .unhashed(size: 9, modifiedSeconds: 2, modifiedNanoseconds: 3, executable: false),
                    groups: [.build]),
            ], stoppedAt: "zz", leftOut: "why", unread: ["u"], repositories: [""], hooksFolders: ["tools/hooks"])
        let baseline = ShareBaseline(
            machine: "deb", shares: [ShareBaseline.Share(share: share, scan: scan)],
            takenAt: Date(timeIntervalSince1970: 2_000_000_000))

        try store.save(baseline, of: id)

        #expect(try store.machines() == [id])
        #expect(try store.load(id) == baseline)
        #expect(
            FileShareWatchStore.defaultFolder.deletingLastPathComponent()
                == FileWatchdogRestartStore.defaultFile.deletingLastPathComponent())
        try store.remove(id)
        #expect(try store.machines().isEmpty)
    }
}
