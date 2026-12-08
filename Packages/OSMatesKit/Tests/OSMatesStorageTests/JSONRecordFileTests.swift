import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesStorage

// The contract of the stores on JSONRecordFile; each store's own suite keeps its own rules.
@Suite struct JSONRecordFileTests {
    struct Store: Sendable, CustomTestStringConvertible {
        var name: String
        // The record's file, under a folder of its own.
        var path: String
        // Loads nothing, saves a record and loads it, then saves an empty one over it and loads that.
        var keepsItsRecord: @Sendable (URL) throws -> Void
        var load: @Sendable (URL) throws -> Void

        var testDescription: String { name }
    }

    static let machine = VirtualMachineID()

    static let stores: [Store] = [
        Store(
            name: "CI runners", path: "OSMates/runners.json",
            keepsItsRecord: { file in
                let store = FileCIRunnerStore(file: file)
                #expect(try store.load() == CIRunnerRecord())
                let pool = CIRunnerPool(
                    name: "linux-ci", source: "debian-ci", slots: 2,
                    github: GitHubRunnerScope(owner: "octo-org", repository: "app"), credential: "github-runners")
                let record = CIRunnerRecord(
                    pools: [pool],
                    registrations: [
                        CIRunnerRegistration(
                            pool: pool.name, runner: 23, github: pool.github, api: pool.api, credential: pool.credential
                        )
                    ])
                try store.save(record)
                #expect(try store.load() == record)
                try store.save(CIRunnerRecord())
                #expect(try store.load() == CIRunnerRecord())
            }, load: { _ = try FileCIRunnerStore(file: $0).load() }),
        Store(
            name: "networks", path: "OSMates/networks.json",
            keepsItsRecord: { file in
                let store = FileNetworkRecordStore(file: file)
                #expect(try store.load() == NetworkRecords())
                let fixed = FixedAddress(
                    machine: machine, macAddress: .randomLocallyAdministered(), address: IPv4Address(0xC0A8_460A))
                let records = NetworkRecords([
                    NetworkRecord(
                        name: "lab", mode: .hostOnly, subnet: try #require(IPv4Subnet("192.168.70.0/24")),
                        addresses: [fixed])
                ])
                try store.save(records)
                #expect(try store.load() == records)
                try store.save(NetworkRecords())
                #expect(try store.load() == NetworkRecords())
            }, load: { _ = try FileNetworkRecordStore(file: $0).load() }),
        Store(
            name: "watchdog restarts", path: "OSMates/watchdog.json",
            keepsItsRecord: { file in
                let store = FileWatchdogRestartStore(file: file)
                #expect(try store.load().isEmpty)
                let restarts = [machine: WatchdogRestarts(dates: [Date(timeIntervalSince1970: 2_000_000_000)])]
                try store.save(restarts)
                #expect(try store.load() == restarts)
                try store.save([:])
                #expect(try store.load().isEmpty)
            }, load: { _ = try FileWatchdogRestartStore(file: $0).load() }),
        Store(
            name: "Remote's tokens", path: "Remote/tokens.json",
            keepsItsRecord: { file in
                let store = FileRemoteStore(folder: file.deletingLastPathComponent())
                #expect(try store.loadTokens() == RemoteTokenBook())
                let token = RemoteToken(
                    name: "ci", profile: .readOnly, createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                    expiresAt: Date(timeIntervalSince1970: 1_900_000_000))
                let book = RemoteTokenBook(tokens: [
                    RemoteTokenRecord(token: token, digest: RemoteTokenSecret.make().digest)
                ])
                try store.saveTokens(book)
                #expect(try store.loadTokens() == book)
                try store.saveTokens(RemoteTokenBook())
                #expect(try store.loadTokens() == RemoteTokenBook())
            }, load: { _ = try FileRemoteStore(folder: $0.deletingLastPathComponent()).loadTokens() }),
        Store(
            name: "Remote's settings", path: "Remote/settings.json",
            keepsItsRecord: { file in
                let store = FileRemoteStore(folder: file.deletingLastPathComponent())
                #expect(try store.loadSettings() == RemoteSettings(), "off until the person turns it on")
                try store.saveSettings(RemoteSettings(local: true, network: true))
                #expect(try store.loadSettings() == RemoteSettings(local: true, network: true))
                try store.saveSettings(RemoteSettings())
                #expect(try store.loadSettings() == RemoteSettings())
            }, load: { _ = try FileRemoteStore(folder: $0.deletingLastPathComponent()).loadSettings() }),
        Store(
            name: "share baselines", path: "Shares/\(machine.rawValue.uuidString).json",
            keepsItsRecord: { file in
                let store = FileShareWatchStore(folder: file.deletingLastPathComponent())
                #expect(try store.load(machine) == nil)
                let share = SharedFolder(name: "repo", folder: URL(filePath: "/Users/me/repo"))
                let scan = ShareScan(
                    items: [
                        ".git/hooks/pre-commit": ShareScan.Item(
                            mark: .file(sha256: "ab", executable: true), groups: [.hooks]),
                        ".vscode": ShareScan.Item(mark: .link(target: "/x"), groups: [.agents, .editorAndShell]),
                        "big/Makefile": ShareScan.Item(
                            mark: .unhashed(size: 9, modifiedSeconds: 2, modifiedNanoseconds: 3, executable: false),
                            groups: [.build]),
                    ], stoppedAt: "zz", leftOut: "why", unread: ["u"], repositories: [""],
                    hooksFolders: ["tools/hooks"])
                let baseline = ShareBaseline(
                    machine: "deb", shares: [ShareBaseline.Share(share: share, scan: scan)],
                    takenAt: Date(timeIntervalSince1970: 2_000_000_000))
                try store.save(baseline, of: machine)
                #expect(try store.load(machine) == baseline)
                let empty = ShareBaseline(machine: "deb", shares: [], takenAt: baseline.takenAt)
                try store.save(empty, of: machine)
                #expect(try store.load(machine) == empty)
            }, load: { _ = try FileShareWatchStore(folder: $0.deletingLastPathComponent()).load(machine) }),
    ]

    static func folder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "osmates-records-\(UUID().uuidString)")
    }

    @Test(arguments: stores) func keepsItsRecordWhole(_ store: Store) throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try store.keepsItsRecord(folder.appending(path: store.path))
    }

    @Test(arguments: stores) func aFileThatDoesNotDecodeIsAStorageError(_ store: Store) throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: store.path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: file)

        #expect(throws: StorageError.self) { try store.load(file) }
    }

    @Test func theRecordsLiveBesideEachOther() {
        let records = FilePermissionStore.defaultFile.deletingLastPathComponent()
        #expect(FileNetworkRecordStore.defaultFile.deletingLastPathComponent() == records)
        #expect(FileWatchdogRestartStore.defaultFile.deletingLastPathComponent() == records)
        #expect(FileCIRunnerStore.defaultFile.deletingLastPathComponent().deletingLastPathComponent() == records)
        #expect(FileShareWatchStore.defaultFolder.deletingLastPathComponent() == records)
    }
}
