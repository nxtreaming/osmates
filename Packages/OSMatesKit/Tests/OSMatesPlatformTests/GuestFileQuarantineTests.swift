import CoreServices
import Foundation
import OSMatesApplication
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesPlatform

// Every mark adds a row to the account's quarantine events database, as a download does (ADR-0129).
@Suite(.timeLimit(.minutes(1))) struct GuestFileQuarantineTests {
    let root: URL

    init() throws {
        root = try HostFilesTests.temporaryRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    @Test func marksAFileAsADownloadByOSMates() throws {
        defer { cleanUp() }
        let file = root.appending(path: "a.txt")
        try Data().write(to: file)

        _ = try GuestFileQuarantine.system.start(at: file, for: file.path)

        #expect(QuarantineReading.isFromAGuest(file))
    }

    @Test func marksWhatAFolderHoldsWithTheRootsMark() throws {
        defer { cleanUp() }
        let manager = FileManager.default
        try manager.createDirectory(at: root.appending(path: "a/b"), withIntermediateDirectories: true)
        try manager.createDirectory(
            at: root.appending(path: "App.app/Contents/MacOS"), withIntermediateDirectories: true)
        try Data("c".utf8).write(to: root.appending(path: "a/b/c.txt"))
        try Data("#!/bin/sh\n".utf8).write(to: root.appending(path: "run.sh"))
        chmod(root.appending(path: "run.sh").path, 0o755)
        try Data("#!/bin/sh\n".utf8).write(to: root.appending(path: "App.app/Contents/MacOS/App"))

        let mark = try GuestFileQuarantine.system.start(at: root, for: root.path)
        let below = try manager.subpathsOfDirectory(atPath: root.path).map { root.appending(path: $0) }
        for item in below {
            try mark.apply(to: item)
        }

        #expect(below.count == 8)
        for item in [root] + below {
            #expect(QuarantineReading.isFromAGuest(item), "\(item.path)")
        }
    }

    // Without the lock, LaunchServices lost the events of 64 to 212 of these 640 quarantines (ADR-0129).
    @Test func marksCopiesThatFinishAtOnce() async throws {
        defer { cleanUp() }
        let copies = (0..<128).map { copy in (0..<5).map { root.appending(path: "\(copy)-\($0).txt") } }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for files in copies {
                let io = BlockingIO()
                group.addTask {
                    try await io.run {
                        for file in files {
                            try Data().write(to: file)
                            _ = try GuestFileQuarantine.system.start(at: file, for: file.path)
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        let incomplete = copies.joined().filter { !QuarantineReading.isFromAGuest($0) }
        #expect(incomplete.isEmpty, "\(incomplete.count) of \(copies.joined().count) read back incomplete")
    }

    // The properties go where xattr -w fails.
    @Test func marksReadOnlyItems() throws {
        defer { cleanUp() }
        let file = root.appending(path: "r.txt")
        let folder = root.appending(path: "ro")
        try Data("r".utf8).write(to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        chmod(file.path, 0o444)
        chmod(folder.path, 0o555)

        let mark = try GuestFileQuarantine.system.start(at: file, for: file.path)
        try mark.apply(to: folder)

        #expect(QuarantineReading.isFromAGuest(file))
        #expect(QuarantineReading.isFromAGuest(folder))
    }

    // Gatekeeper judges what a link names, which is not the guest's.
    @Test func leavesLinksAndWhatTheyNameAlone() async throws {
        defer { cleanUp() }
        let outside = root.appending(path: "outside")
        try FileManager.default.createDirectory(
            at: outside.appending(path: "folder"), withIntermediateDirectories: true)
        try Data("o".utf8).write(to: outside.appending(path: "file.txt"))
        try Data("i".utf8).write(to: outside.appending(path: "folder/inside.txt"))
        let stream = try GuestCopyFixtures.tar(
            spec: [
                "./link type=link mode=0755 link=\(outside.path)/file.txt",
                "./dir-link type=link mode=0755 link=\(outside.path)/folder",
            ], in: root)
        let copy = root.appending(path: "copy")

        let sink = try HostFiles().extractFromGuest(into: copy.path, .tree)
        try await GuestCopyFixtures.send(stream, to: sink)
        _ = try await sink.finish()

        #expect(QuarantineReading.isFromAGuest(copy))
        for link in ["link", "dir-link"] {
            #expect(
                (try? FileManager.default.destinationOfSymbolicLink(atPath: copy.appending(path: link).path)) != nil)
            #expect(!QuarantineReading.attributeNames(of: copy.appending(path: link)).contains("com.apple.quarantine"))
        }
        for item in ["file.txt", "folder", "folder/inside.txt"] {
            #expect(QuarantineReading.properties(of: outside.appending(path: item)) == nil, "\(item)")
        }
    }

    // The read-back carries more than LSQuarantine.h's keys, which an item may refuse.
    @Test func fallsBackToTheDocumentedKeysWithTheRootsTime() throws {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let documented = Set(
            [
                kLSQuarantineAgentNameKey, kLSQuarantineAgentBundleIdentifierKey, kLSQuarantineTypeKey,
                kLSQuarantineTimeStampKey,
            ].map { $0 as String })
        let written = Mutex<[(item: String, keys: Set<String>, time: Date?)]>([])
        let quarantine = GuestFileQuarantine(
            write: { properties, url in
                let keys = Set(properties.keys)
                let stamp = properties[kLSQuarantineTimeStampKey as String] as? Date
                written.withLock { $0.append((url.lastPathComponent, keys, stamp)) }
                guard keys.isSubset(of: documented) else { throw POSIXError(.EPERM) }
            },
            read: { _ in
                let added: [String: Any] = [
                    "LSQuarantineEventIdentifier": "event", kLSQuarantineTimeStampKey as String: time,
                ]
                return GuestFileQuarantine.properties.merging(added) { $1 }
            })

        let mark = try quarantine.start(at: URL(filePath: "/copy"), for: "/copy")
        try mark.apply(to: URL(filePath: "/copy/a.txt"))

        let writes = written.withLock { $0 }
        #expect(writes.map(\.item) == ["copy", "a.txt", "a.txt"])
        #expect(writes[1].keys.contains("LSQuarantineEventIdentifier"), "the read-back first")
        #expect(writes[2].keys == documented)
        #expect(writes[2].time == time)
    }

    @Test func anItemThatTakesNoMarkIsNamed() throws {
        let writes = Mutex(0)
        let quarantine = GuestFileQuarantine(
            write: { _, _ in
                guard
                    writes.withLock({ count in
                        count += 1
                        return count
                    }) == 1
                else { throw POSIXError(.EPERM) }
            },
            read: { _ in GuestFileQuarantine.properties })

        let mark = try quarantine.start(at: URL(filePath: "/copy"), for: "/copy")
        #expect {
            try mark.apply(to: URL(filePath: "/copy/sub/b.txt"))
        } throws: { error in
            guard case .unwritable("/copy", let text) = error as? HostFileError else { return false }
            return text.contains("b.txt cannot be quarantined")
        }
        #expect(writes.withLock { $0 } == 3, "the root, then the read-back and the documented keys on b.txt")
    }

    // The test plays the guest, which may set its own quarantine with flags that let anything open.
    @Test func replacesAQuarantineTheGuestSet() throws {
        defer { cleanUp() }
        let file = root.appending(path: "Made.command")
        try Data("#!/bin/sh\n".utf8).write(to: file)
        try GuestCopyFixtures.setAttribute("com.apple.quarantine", "01c2;00000000;Guest;", on: file)

        _ = try GuestFileQuarantine.system.start(at: file, for: file.path)

        #expect(QuarantineReading.isFromAGuest(file))
    }
}
