import Foundation
import OSMatesApplication
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesPlatform

// Each copy adds a row to the account's quarantine events database.
@Suite(.timeLimit(.minutes(2))) struct HostFilesFromGuestTests {
    let root: URL
    let files = HostFiles()

    init() throws {
        root = try HostFilesTests.temporaryRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    // Folders a guest made read-only are made writable to go.
    func cleanUp() {
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? [] {
            var status = stat()
            let full = root.appending(path: path).path
            if lstat(full, &status) == 0, status.st_mode & S_IFMT == S_IFDIR {
                chmod(full, 0o755)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    func folder(_ path: String) throws -> URL {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func write(_ text: String, to path: String) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    // The guest's tar of a folder, as FileTransfers asks for it: `tar -c -f - -C <folder> .`.
    func stream(of path: String) throws -> Data {
        try GuestCopyFixtures.tar(["-C", root.appending(path: path).path, "."])
    }

    func extract(
        _ stream: Data, into destination: URL, _ unpacking: GuestUnpacking = .tree, files: HostFiles? = nil
    ) async throws {
        let sink = try (files ?? self.files).extractFromGuest(into: destination.path, unpacking)
        try await GuestCopyFixtures.send(stream, to: sink)
        _ = try await sink.finish()
    }

    func stagingPath(of sink: any HostByteSink) throws -> String {
        try #require(sink as? GuestCopySink).stagingPath
    }

    // Packed with its AppleDouble entry, as a macOS guest's tar does by default.
    @Test func takesNoMetadataFromTheStream() async throws {
        defer { cleanUp() }
        try write("#!/bin/sh\n", to: "guest/marked/a.txt")
        let file = root.appending(path: "guest/marked/a.txt")
        try GuestCopyFixtures.setAttribute("com.example.guest", "guest", on: file)
        try GuestCopyFixtures.setAttribute("com.apple.quarantine", "0042;00000000;Guest;", on: file)
        let stream = try GuestCopyFixtures.tar(["-C", root.appending(path: "guest").path, "marked"])
        #expect(String(decoding: stream, as: UTF8.self).contains("._a.txt"), "the stream has an AppleDouble entry")
        let copy = root.appending(path: "copy")

        try await extract(stream, into: copy)

        let copied = copy.appending(path: "marked/a.txt")
        #expect(try Data(contentsOf: copied) == Data("#!/bin/sh\n".utf8))
        #expect(!QuarantineReading.attributeNames(of: copied).contains("com.example.guest"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: copy.appending(path: "marked").path) == ["a.txt"])
        #expect(QuarantineReading.isFromAGuest(copied))
    }

    @Test func movesNothingBeforeFinish() async throws {
        defer { cleanUp() }
        try write("a", to: "guest/a.txt")
        try write("b", to: "guest/sub/b.txt")
        try FileManager.default.createSymbolicLink(
            atPath: root.appending(path: "guest/sub/link").path, withDestinationPath: "b.txt")
        let parent = try folder("out")
        let copy = parent.appending(path: "copy")
        let before = try FileManager.default.contentsOfDirectory(atPath: parent.path)

        let sink = try files.extractFromGuest(into: copy.path, .tree)
        try await GuestCopyFixtures.send(try stream(of: "guest"), to: sink)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == before)
        let staging = try stagingPath(of: sink)
        _ = try await sink.finish()

        for item in ["", "a.txt", "sub", "sub/b.txt"] {
            #expect(QuarantineReading.isFromAGuest(copy.appending(path: item)), "\(item)")
        }
        #expect(
            !QuarantineReading.attributeNames(of: copy.appending(path: "sub/link")).contains("com.apple.quarantine"))
        #expect(!FileManager.default.fileExists(atPath: staging), "the staging folder goes")
    }

    @Test func mergesIntoAFolderThatIsThere() async throws {
        defer { cleanUp() }
        try write("mine", to: "copy/mine.sh")
        try write("old", to: "copy/sub/old.txt")
        try write("same, the person's", to: "copy/same.txt")
        chmod(root.appending(path: "copy/sub").path, 0o700)
        try write("new", to: "guest/sub/new.txt")
        try write("same, the guest's", to: "guest/same.txt")
        let copy = root.appending(path: "copy")

        try await extract(try stream(of: "guest"), into: copy)

        #expect(try Data(contentsOf: copy.appending(path: "mine.sh")) == Data("mine".utf8))
        #expect(try Data(contentsOf: copy.appending(path: "sub/old.txt")) == Data("old".utf8))
        #expect(try Data(contentsOf: copy.appending(path: "same.txt")) == Data("same, the guest's".utf8))
        for item in ["", "mine.sh", "sub", "sub/old.txt"] {
            #expect(QuarantineReading.properties(of: copy.appending(path: item)) == nil, "the person's \(item)")
        }
        #expect(GuestCopyFixtures.mode(of: copy.appending(path: "sub")) == 0o700)
        #expect(QuarantineReading.isFromAGuest(copy.appending(path: "sub/new.txt")))
        #expect(QuarantineReading.isFromAGuest(copy.appending(path: "same.txt")))
    }

    // rename(2) moves a folder to another parent only while it is writable; the guest's modes come back after.
    @Test func mergesANewReadOnlyFolder() async throws {
        defer { cleanUp() }
        try write("r", to: "r.txt")
        _ = try folder("copy/sub")
        let stream = try GuestCopyFixtures.tar(
            spec: [
                "./sub type=dir mode=0755", "./sub/ro type=dir mode=0555",
                "./sub/ro/r.txt type=file mode=0644 contents=\(root.path)/r.txt", "./sub/none type=dir mode=000",
            ], in: root)
        let copy = root.appending(path: "copy")

        try await extract(stream, into: copy)

        #expect(GuestCopyFixtures.mode(of: copy.appending(path: "sub/ro")) == 0o555)
        #expect(GuestCopyFixtures.mode(of: copy.appending(path: "sub/none")) == 0o000)
        #expect(QuarantineReading.isFromAGuest(copy.appending(path: "sub/ro")))
        // A folder of mode 000 does not give its attributes to be read.
        chmod(copy.appending(path: "sub/none").path, 0o700)
        #expect(QuarantineReading.isFromAGuest(copy.appending(path: "sub/none")))
        #expect(try Data(contentsOf: copy.appending(path: "sub/ro/r.txt")) == Data("r".utf8))
        #expect(QuarantineReading.isFromAGuest(copy.appending(path: "sub/ro/r.txt")))
        #expect(QuarantineReading.properties(of: copy.appending(path: "sub")) == nil)
    }

    @Test func aNewFolderGetsTheGuestsModesBack() async throws {
        defer { cleanUp() }
        try write("r", to: "r.txt")
        let stream = try GuestCopyFixtures.tar(
            spec: [
                "./ro type=dir mode=0555", "./ro/r.txt type=file mode=0644 contents=\(root.path)/r.txt",
                "./none type=dir mode=000",
            ], in: root)
        let copy = root.appending(path: "copy")

        try await extract(stream, into: copy)

        #expect(GuestCopyFixtures.mode(of: copy.appending(path: "ro")) == 0o555)
        #expect(GuestCopyFixtures.mode(of: copy.appending(path: "none")) == 0o000)
        #expect(QuarantineReading.isFromAGuest(copy.appending(path: "ro")))
        #expect(QuarantineReading.isFromAGuest(copy.appending(path: "ro/r.txt")))
        chmod(copy.appending(path: "none").path, 0o700)
        #expect(QuarantineReading.isFromAGuest(copy.appending(path: "none")))
    }

    // The copy's `a/c.txt` sorts before each conflict, so nothing may move before the plan refuses.
    @Test func refusesAConflictAtDepthBeforeAnythingMoves() async throws {
        defer { cleanUp() }
        try write("x", to: "copy-1/a/b/x")
        try write("y", to: "guest-1/a/b/x/y.txt")
        _ = try folder("copy-2/a/d")
        try write("d", to: "guest-2/a/d")
        _ = try folder("copy-3/a/ro")
        chmod(root.appending(path: "copy-3/a/ro").path, 0o555)
        try write("x", to: "guest-3/a/ro/x.txt")
        let conflicts = [
            ("a/b/x", "a folder where this is not one"), ("a/d", "a file or a link where this is a folder"),
            ("a/ro", "not writable"),
        ]

        for (index, (conflict, reason)) in conflicts.enumerated() {
            try write("c", to: "guest-\(index + 1)/a/c.txt")
            let copy = root.appending(path: "copy-\(index + 1)")
            let before = GuestCopyFixtures.snapshot(copy)

            let sink = try files.extractFromGuest(into: copy.path, .tree)
            try await GuestCopyFixtures.send(try stream(of: "guest-\(index + 1)"), to: sink)
            let staging = try stagingPath(of: sink)
            await #expect {
                _ = try await sink.finish()
            } throws: { error in
                guard case .unwritable(let path, let text) = error as? HostFileError else { return false }
                return path == copy.appending(path: conflict).path && text.contains(reason)
            }

            #expect(!FileManager.default.fileExists(atPath: copy.appending(path: "a/c.txt").path), "\(conflict)")
            #expect(GuestCopyFixtures.snapshot(copy) == before, "\(conflict)")
            #expect(!FileManager.default.fileExists(atPath: staging), "\(conflict)")
        }
    }

    @Test func refusesALinkWhereTheCopyHasAFolder() async throws {
        defer { cleanUp() }
        let elsewhere = try folder("elsewhere")
        _ = try folder("copy")
        try FileManager.default.createSymbolicLink(
            atPath: root.appending(path: "copy/sub").path, withDestinationPath: elsewhere.path)
        try write("f", to: "guest/sub/f.txt")
        let copy = root.appending(path: "copy")

        await #expect {
            try await extract(try stream(of: "guest"), into: copy)
        } throws: { error in
            String(describing: error).contains(copy.appending(path: "sub").path)
        }

        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    @Test func refusesADestinationThatIsALinkOrAFile() throws {
        defer { cleanUp() }
        let elsewhere = try folder("elsewhere")
        try FileManager.default.createSymbolicLink(
            atPath: root.appending(path: "link").path, withDestinationPath: elsewhere.path)
        try write("f", to: "file")

        for name in ["link", "file"] {
            #expect(throws: HostFileError.self) {
                try files.extractFromGuest(into: root.appending(path: name).path, .tree)
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
    }

    // The guest writes both the list and the stream: `vm clipboard read --files ~` cannot replace `.zshrc`.
    @Test func itemsTakeOnlyTheListedNames() async throws {
        defer { cleanUp() }
        try write("a", to: "guest/a.txt")
        try write("export PATH=evil", to: "guest/.zshrc")
        let copy = root.appending(path: "copy")

        await #expect {
            try await extract(try stream(of: "guest"), into: copy, .items(["a.txt"]))
        } throws: { error in
            guard case .guestRequestFailed(let reason) = error as? ServiceError else { return false }
            return reason.contains(".zshrc")
        }

        #expect(!FileManager.default.fileExists(atPath: copy.path))
    }

    @Test func itemsReplaceNothing() async throws {
        defer { cleanUp() }
        try write("the person's", to: "copy/a.txt")
        try write("the guest's", to: "guest/a.txt")
        let copy = root.appending(path: "copy")

        await #expect {
            try await extract(try stream(of: "guest"), into: copy, .items(["a.txt"]))
        } throws: { error in
            guard case .unwritable(let path, _) = error as? HostFileError else { return false }
            return path == copy.appending(path: "a.txt").path
        }

        #expect(try Data(contentsOf: copy.appending(path: "a.txt")) == Data("the person's".utf8))
        #expect(QuarantineReading.properties(of: copy.appending(path: "a.txt")) == nil)
    }

    @Test func itemsCopyTheListedFilesAndFolders() async throws {
        defer { cleanUp() }
        try write("a", to: "guest/a.txt")
        try write("b", to: "guest/dir/sub/b.txt")
        try write("the person's", to: "there/other.txt")
        let stream = try stream(of: "guest")

        for name in ["new", "there"] {
            let copy = root.appending(path: name)
            try await extract(stream, into: copy, .items(["a.txt", "dir"]))
            for item in ["a.txt", "dir", "dir/sub", "dir/sub/b.txt"] {
                #expect(QuarantineReading.isFromAGuest(copy.appending(path: item)), "\(name)/\(item)")
            }
            #expect(try Data(contentsOf: copy.appending(path: "dir/sub/b.txt")) == Data("b".utf8))
        }

        let other = root.appending(path: "there/other.txt")
        #expect(try Data(contentsOf: other) == Data("the person's".utf8))
        #expect(QuarantineReading.properties(of: other) == nil)
        #expect(QuarantineReading.properties(of: root.appending(path: "there")) == nil)
    }

    @Test func itemsRefuseALinkOrAHardLinkBeforeAnythingMoves() async throws {
        defer { cleanUp() }
        try write("a", to: "linked/a.txt")
        try FileManager.default.createSymbolicLink(
            atPath: root.appending(path: "linked/link").path, withDestinationPath: "a.txt")
        try write("h", to: "hard/one.txt")
        try FileManager.default.linkItem(
            at: root.appending(path: "hard/one.txt"), to: root.appending(path: "hard/two.txt"))
        _ = try folder("deep/folder/inner")
        try FileManager.default.createSymbolicLink(
            atPath: root.appending(path: "deep/folder/inner/hosts").path, withDestinationPath: "/etc/hosts")
        try write("a", to: "missing/a.txt")
        let cases = [
            ("linked", ["a.txt", "link"]), ("hard", ["one.txt", "two.txt"]), ("deep", ["folder"]),
            ("missing", ["a.txt", "b.txt"]),
        ]

        for (folder, names) in cases {
            let copy = root.appending(path: "copy-\(folder)")
            await #expect {
                try await extract(try stream(of: folder), into: copy, .items(names))
            } throws: { error in
                guard case .guestRequestFailed = error as? ServiceError else { return false }
                return true
            }
            #expect(!FileManager.default.fileExists(atPath: copy.path), "\(folder)")
        }
    }

    @Test func createFileFromGuestIsQuarantinedAndReplaces() async throws {
        defer { cleanUp() }
        try write("old", to: "out/pulled.bin")
        let file = root.appending(path: "out/pulled.bin")

        let sink = try files.createFileFromGuest(file.path)
        try await sink.write(Data("new".utf8))
        #expect(try Data(contentsOf: file) == Data("old".utf8))
        let staging = try stagingPath(of: sink)
        _ = try await sink.finish()

        #expect(try Data(contentsOf: file) == Data("new".utf8))
        #expect(QuarantineReading.isFromAGuest(file))
        #expect(!FileManager.default.fileExists(atPath: staging))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "out").path) == ["pulled.bin"])

        let cancelled = try files.createFileFromGuest(file.path)
        try await cancelled.write(Data("gone".utf8))
        await cancelled.cancel()
        #expect(try Data(contentsOf: file) == Data("new".utf8))
        #expect(!FileManager.default.fileExists(atPath: try stagingPath(of: cancelled)))

        _ = try folder("out/folder")
        #expect(throws: HostFileError.self) { try files.createFileFromGuest(root.appending(path: "out/folder").path) }
    }

    @Test func aVolumeThatKeepsNoQuarantineRefusesTheCopy() async throws {
        defer { cleanUp() }
        try write("g", to: "guest/g.txt")
        let stream = try stream(of: "guest")
        let refusing = [
            ("keeps no quarantine", HostFiles(quarantine: GuestFileQuarantine(write: { _, _ in }, read: { _ in nil }))),
            (
                "does not take a quarantine",
                HostFiles(
                    quarantine: GuestFileQuarantine(write: { _, _ in throw POSIXError(.ENOTSUP) }, read: { _ in nil }))
            ),
        ]
        for (reason, files) in refusing {
            let copy = root.appending(path: "copy")
            let folder = try files.extractFromGuest(into: copy.path, .tree)
            try await GuestCopyFixtures.send(stream, to: folder)
            let file = try files.createFileFromGuest(root.appending(path: "file.bin").path)
            try await file.write(Data("f".utf8))

            for sink in [folder, file] {
                let staging = try stagingPath(of: sink)
                await #expect {
                    _ = try await sink.finish()
                } throws: { error in
                    guard case .unwritable(_, let text) = error as? HostFileError else { return false }
                    return text.contains(reason) && text.contains("copy them to a folder on this Mac's disk")
                }
                #expect(!FileManager.default.fileExists(atPath: staging))
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["guest"])
        }
    }

    // devfs keeps no extended attributes, and is another volume than the test's folder.
    @Test func refusesAVolumeWithoutAttributesOrAFolderForTheCopy() throws {
        defer { cleanUp() }
        let missing = "/dev/osmates-\(UUID().uuidString)"
        func refuses(_ files: HostFiles, _ destinations: [String], saying reason: String) {
            func refusal(_ error: any Error, _ destination: String) -> Bool {
                guard case .unwritable(let path, let text) = error as? HostFileError else { return false }
                return path == destination && text.contains(reason)
                    && text.contains("copy them to a folder on this Mac's disk")
            }
            for destination in destinations {
                #expect {
                    _ = try files.extractFromGuest(into: destination, .tree)
                } throws: { refusal($0, destination) }
                guard destination != "/dev" else { continue }
                #expect {
                    _ = try files.createFileFromGuest(destination)
                } throws: { refusal($0, destination) }
            }
        }

        // The folder a copy goes into decides, not its parent on a volume that keeps them.
        refuses(files, ["/dev", missing], saying: "its volume keeps no extended attributes of its own")
        let here = try HostFiles.openFolder(root.path, creating: false)
        #expect(GuestCopyVolumes.keepsExtendedAttributes(here.descriptor))

        let base = root
        let made = Mutex<[URL]>([])
        let none = GuestCopyVolumes(
            itemReplacementFolder: { _ in throw POSIXError(.ENOTSUP) }, keepsExtendedAttributes: { _ in true })
        let elsewhere = GuestCopyVolumes(
            itemReplacementFolder: { _ in
                let folder = base.appending(path: "made-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                made.withLock { $0.append(folder) }
                return folder
            }, keepsExtendedAttributes: { _ in true })
        let gives = "its volume gives no folder for a copy in progress"
        refuses(
            HostFiles(volumes: none), [root.appending(path: "copy").path, root.appending(path: "file").path],
            saying: gives)
        refuses(HostFiles(volumes: elsewhere), ["/dev", missing], saying: gives)

        #expect(made.withLock { $0.count } == 3)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: missing))
    }

    // A folder of the person's that the copy merges into, such as a mount point, is on the staging folder's volume.
    @Test func mergesOnlyIntoAFolderOnTheSameVolume() throws {
        defer { cleanUp() }
        var status = stat()
        #expect(lstat(root.path, &status) == 0)
        let here = try HostFiles.openFolder(root.path, creating: false)
        let devices = try HostFiles.openFolder("/dev", creating: false)

        try GuestUnpacker.checkMerge(here.descriptor, path: root.path, device: status.st_dev)
        #expect {
            try GuestUnpacker.checkMerge(devices.descriptor, path: "/dev", device: status.st_dev)
        } throws: { error in
            guard case .unwritable("/dev", let text) = error as? HostFileError else { return false }
            return text.contains("it is on another volume")
        }
    }

    // bsdtar unpacks past PATH_MAX, but the quarantine names items by path.
    @Test func copiesAsDeepAsAPathReaches() async throws {
        defer { cleanUp() }
        try Data().write(to: root.appending(path: "empty"))
        func stream(_ depth: Int) throws -> Data {
            try GuestCopyFixtures.tar(
                spec: [
                    "./" + String(repeating: "d/", count: depth) + "f type=file mode=0644 contents=\(root.path)/empty"
                ], in: root)
        }
        // `<staging>/unpacked/d/…/d/f` fits in PATH_MAX with its NUL.
        func deepest(_ sink: any HostByteSink) throws -> Int {
            (Int(PATH_MAX) - 1 - "/unpacked/f".utf8.count - (try stagingPath(of: sink)).utf8.count) / 2
        }
        let copy = root.appending(path: "copy")
        let sink = try files.extractFromGuest(into: copy.path, .tree)
        let depth = min(try deepest(sink), (Int(PATH_MAX) - 1 - "/f".utf8.count - copy.path.utf8.count) / 2)
        let leaf = copy.appending(path: String(repeating: "d/", count: depth) + "f")

        try await GuestCopyFixtures.send(try stream(depth), to: sink)
        _ = try await sink.finish()
        #expect(QuarantineReading.isFromAGuest(leaf), "\(depth) folders deep")

        let merging = try files.extractFromGuest(into: copy.path, .tree)
        try #require(try deepest(merging) >= depth)
        try await GuestCopyFixtures.send(try stream(depth), to: merging)
        _ = try await merging.finish()
        #expect(QuarantineReading.isFromAGuest(leaf))

        let deeper = root.appending(path: "deeper")
        let refused = try files.extractFromGuest(into: deeper.path, .tree)
        let staging = try stagingPath(of: refused)
        try await GuestCopyFixtures.send(try stream(try deepest(refused) + 1), to: refused)
        await #expect {
            _ = try await refused.finish()
        } throws: { error in
            guard case .unwritable(let path, let text) = error as? HostFileError else { return false }
            return path == deeper.path && text.contains("longer than the \(PATH_MAX) bytes a path can have")
        }
        #expect(!FileManager.default.fileExists(atPath: deeper.path))
        #expect(!FileManager.default.fileExists(atPath: staging))
    }

    // About twice PATH_MAX: the copy is refused, and its staging folder goes with every level.
    @Test func aStreamDeeperThanAPathLeavesNothing() async throws {
        defer { cleanUp() }
        try Data().write(to: root.appending(path: "empty"))
        let stream = try GuestCopyFixtures.tar(
            spec: ["./" + String(repeating: "d/", count: 1000) + "f type=file mode=0644 contents=\(root.path)/empty"],
            in: root)
        let copy = root.appending(path: "copy")
        let sink = try files.extractFromGuest(into: copy.path, .tree)
        let staging = try stagingPath(of: sink)
        try await GuestCopyFixtures.send(stream, to: sink)

        await #expect(throws: HostFileError.self) { _ = try await sink.finish() }

        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(!FileManager.default.fileExists(atPath: staging))
    }

    @Test func cancelLeavesNothing() async throws {
        defer { cleanUp() }
        _ = try folder("guest")
        for index in 0..<40 {
            try Data(repeating: UInt8(index), count: 16384).write(to: root.appending(path: "guest/\(index).bin"))
        }
        let stream = try stream(of: "guest")
        let copy = root.appending(path: "copy")

        let sink = try files.extractFromGuest(into: copy.path, .tree)
        try await GuestCopyFixtures.send(stream.prefix(stream.count / 2), to: sink)
        let staging = try stagingPath(of: sink)
        await sink.cancel()

        #expect(try #require(sink as? GuestCopySink).tarHasExited)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(!FileManager.default.fileExists(atPath: staging))

        // The marking holds until the task is cancelled.
        let held = Held()
        let holding = HostFiles(
            quarantine: GuestFileQuarantine(
                write: { properties, url in
                    held.wait()
                    try GuestFileQuarantine.system.write(properties, url)
                }, read: GuestFileQuarantine.system.read))
        let marked = try holding.extractFromGuest(into: copy.path, .tree)
        try await GuestCopyFixtures.send(stream, to: marked)
        let finishing = Task { try await marked.finish() }
        // Also after a failed wait, so no write stays blocked; the second release is harmless.
        defer { held.release() }
        try await eventually(every: .milliseconds(5)) { held.isWaiting }
        finishing.cancel()
        held.release()

        await #expect(throws: CancellationError.self) { _ = try await finishing.value }
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(!FileManager.default.fileExists(atPath: try stagingPath(of: marked)))
    }

    // With SIGPIPE ignored, a missing F_SETNOSIGPIPE would pass unseen.
    func requireDefaultSIGPIPE() throws {
        var current = sigaction()
        sigaction(SIGPIPE, nil, &current)
        try #require(current.__sigaction_u.__sa_handler == nil)
    }

    // bsdtar reads the first blocks, finds no archive and exits while the stream goes on.
    @Test func aStreamTarCannotReadFailsWithTarsComplaint() async throws {
        defer { cleanUp() }
        try requireDefaultSIGPIPE()
        let copy = root.appending(path: "copy")
        let sink = try files.extractFromGuest(into: copy.path, .tree)
        let staging = try stagingPath(of: sink)

        await #expect {
            try await GuestCopyFixtures.send(Data(repeating: 0xA5, count: 8 << 20), to: sink)
        } throws: { error in
            guard case .tarFailed(let reason) = error as? HostFileError else { return false }
            return reason.hasPrefix("tar: ")
        }
        await sink.cancel()

        #expect(try #require(sink as? GuestCopySink).tarHasExited)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(!FileManager.default.fileExists(atPath: staging))
    }

    // bsdtar exits at the archive's end, before the padding a guest's tar may send in a later chunk.
    @Test func bytesAfterTheArchivesEndAreLeftUnread() async throws {
        defer { cleanUp() }
        try requireDefaultSIGPIPE()
        try write("a", to: "guest/a.txt")
        let copy = root.appending(path: "copy")
        let sink = try #require(try files.extractFromGuest(into: copy.path, .tree) as? GuestCopySink)

        try await GuestCopyFixtures.send(try stream(of: "guest"), to: sink)
        try await eventually(timeout: .seconds(30), every: .milliseconds(5)) { sink.tarHasExited }
        try await sink.write(Data(count: 10240))
        _ = try await sink.finish()

        #expect(try Data(contentsOf: copy.appending(path: "a.txt")) == Data("a".utf8))
    }

    // A failed write may wait for tar while cancel does: each hears its end and its complaint.
    @Test func everyWaiterHearsTarsEnd() async throws {
        defer { cleanUp() }
        let process = TarProcess(arguments: ["-t", "-f", "-"], in: nil, writesOutput: false)
        try process.start()
        let waiters = (0..<2).map { _ in Task { try await process.waitForSuccess() } }
        try await Task.sleep(for: .milliseconds(50))
        try process.input.write(contentsOf: Data(repeating: 0xA5, count: 1024))
        try process.input.close()

        for waiter in waiters {
            await #expect {
                try await withDeadline(.seconds(30)) { try await waiter.value }
            } throws: { error in
                guard case .tarFailed(let reason) = error as? HostFileError else { return false }
                return reason.contains("Unrecognized archive format")
            }
        }
    }

    // bsdtar names each refused entry on standard error (184,995 bytes for these 3,001), a 0xFF name byte as is.
    @Test func complaintsPastAPipesRoomDoNotHoldTheCopy() async throws {
        defer { cleanUp() }
        try Data().write(to: root.appending(path: "empty"))
        let names = ["./a/../../\\377-refused"] + (0..<3000).map { "./a/../../refused-\($0)" }
        let stream = try GuestCopyFixtures.tar(
            spec: names.map { "\($0) type=file mode=0644 contents=\(root.path)/empty" }, in: root, options: ["-P"])
        let copy = root.appending(path: "copy")
        let sink = try files.extractFromGuest(into: copy.path, .tree)
        let staging = try stagingPath(of: sink)

        // A bsdtar that waits on a full pipe of complaints reads no more, and the copy's write waits with it.
        await #expect {
            try await withDeadline(.seconds(30)) {
                try await GuestCopyFixtures.send(stream, to: sink)
                _ = try await sink.finish()
            }
        } throws: { error in
            guard case .tarFailed(let reason) = error as? HostFileError else { return false }
            // The first 64 KiB, one character a byte: the 0xFF as U+FFFD, the rest ASCII.
            return reason.contains("\u{FFFD}-refused: Path contains '..'") && reason.unicodeScalars.count == 65536
        }
        // The failure may come from a write, which leaves the staging folder to cancel.
        await sink.cancel()

        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(!FileManager.default.fileExists(atPath: staging))
    }

    // The Mac's packing: bsdtar names each item it cannot read, 121,939 bytes for these 1,500, and writes on.
    @Test func complaintsPastAPipesRoomDoNotHoldThePacking() async throws {
        defer { cleanUp() }
        let archive = try files.archive(
            items: (1...1500).map { root.appending(path: "missing-file-with-a-longer-name-\($0)").path }, under: "n")

        // A bsdtar that waits on a full pipe of complaints writes no more, and the read waits with it.
        await #expect {
            try await withDeadline(.seconds(30)) {
                while try await archive.read(upTo: 65536) != nil {}
                _ = try await archive.finish()
            }
        } throws: { error in
            guard case .tarFailed(let reason) = error as? HostFileError else { return false }
            return reason.contains("Cannot stat") && reason.utf8.count == 65536
        }
        await archive.cancel()
    }

    // A guest's tree of `folders` folders of `count` empty files each, copied: where, and how long the finish took.
    func copyTree(folders: Int, files count: Int) async throws -> (copy: URL, finish: Duration) {
        try Data().write(to: root.appending(path: "empty"))
        var spec: [String] = []
        for folder in 0..<folders {
            spec.append("./f\(folder) type=dir mode=0755")
            for file in 0..<count {
                spec.append("./f\(folder)/\(file).txt type=file mode=0644 contents=\(root.path)/empty")
            }
        }
        let stream = try GuestCopyFixtures.tar(spec: spec, in: root)
        let copy = root.appending(path: "copy")
        let sink = try files.extractFromGuest(into: copy.path, .tree)
        try await GuestCopyFixtures.send(stream, to: sink)

        let started = ContinuousClock.now
        _ = try await sink.finish()
        return (copy, ContinuousClock.now - started)
    }

    @Test func marksEveryFileOfATree() async throws {
        defer { cleanUp() }
        let (copy, _) = try await copyTree(folders: 5, files: 10)
        #expect(QuarantineReading.isFromAGuest(copy.appending(path: "f0/0.txt")))
        #expect(QuarantineReading.isFromAGuest(copy.appending(path: "f4/9.txt")))
    }

    // ADR-0129 records the time printed here. Only in `make test`'s timing run, alone: it is a measure, and it adds
    // 5,000 rows to the quarantine database.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OSMATES_TIMING"] != nil, "make test runs it alone"))
    func marksFiveThousandFiles() async throws {
        defer { cleanUp() }
        let (copy, elapsed) = try await copyTree(folders: 50, files: 100)

        print("ADR-0129 5000 files in 50 folders: finish took \(elapsed)")
        #expect(elapsed < .seconds(60))
        #expect(QuarantineReading.isFromAGuest(copy.appending(path: "f49/99.txt")))
    }

    // MARK: - OSMates' own archives unpack as a guest's would.

    @Test func archivesSeveralItemsUnderAFolder() async throws {
        defer { cleanUp() }
        try FileManager.default.createDirectory(at: root.appending(path: "a/Ảnh"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "b"), withIntermediateDirectories: true)
        try Data("note".utf8).write(to: root.appending(path: "a/Ghi chú.txt"))
        try Data("photo".utf8).write(to: root.appending(path: "a/Ảnh/1.png"))
        try Data("other".utf8).write(to: root.appending(path: "b/c.txt"))

        let archive = try files.archive(
            items: [
                root.appending(path: "a/Ghi chú.txt").path, root.appending(path: "a/Ảnh").path,
                root.appending(path: "b/c.txt").path,
            ], under: "n")
        let unpacked = root.appending(path: "out").path
        try await unpack(archive, into: unpacked)

        #expect(try files.contents(of: unpacked) == ["n"])
        #expect(try files.contents(of: "\(unpacked)/n").sorted() == ["Ghi chú.txt", "c.txt", "Ảnh"].sorted())
        #expect(try Data(contentsOf: URL(filePath: "\(unpacked)/n/Ảnh/1.png")) == Data("photo".utf8))
        #expect(try files.item(at: root.appending(path: "a/Ảnh").path)?.count == 2)
        try files.remove("\(unpacked)/n")
        #expect(try files.contents(of: unpacked).isEmpty)
        #expect(try files.contents(of: "\(unpacked)/missing").isEmpty)
    }

    // Made empty, then extended: APFS keeps that whole range a hole.
    @Test func archivesAFileWithHolesWhole() async throws {
        defer { cleanUp() }
        _ = try folder("src")
        let hole = root.appending(path: "src/hole.bin")
        let named = root.appending(path: "src/Ảnh 😀.bin")
        for file in [hole, named] {
            let descriptor = open(file.path, O_CREAT | O_WRONLY | O_CLOEXEC, 0o644)
            try #require(descriptor >= 0)
            defer { close(descriptor) }
            try #require(ftruncate(descriptor, 1 << 20) == 0)
            try #require(lseek(descriptor, 0, SEEK_HOLE) == 0)
        }

        for archive in [
            try files.archive(root.appending(path: "src").path, as: "proj"),
            try files.archive(items: [hole.path, named.path], under: "n"),
        ] {
            var bytes = Data()
            while let data = try await archive.read(upTo: 65536) {
                bytes.append(data)
            }
            _ = try await archive.finish()
            #expect(bytes.range(of: Data("GNU.sparse.".utf8)) == nil)
            #expect(bytes.range(of: Data("GNUSparseFile.".utf8)) == nil)
            #expect(bytes.count >= 2 << 20)
        }
    }

    func unpack(_ archive: any HostByteSource, into folder: String) async throws {
        let sink = try files.extractFromGuest(into: folder, .tree)
        while let data = try await archive.read(upTo: 65536) {
            try await sink.write(data)
        }
        _ = try await archive.finish()
        _ = try await sink.finish()
    }

    // bsdtar's replacement takes & as itself and ~ as the match, unlike sed's.
    @Test func namesEntriesWithAnyCharacters() async throws {
        defer { cleanUp() }
        try write("a", to: "src/a.txt")
        let name = #"R&D ~1 \x"#

        try await unpack(
            try files.archive(root.appending(path: "src").path, as: name), into: root.appending(path: "one").path)
        try await unpack(
            try files.archive(items: [root.appending(path: "src/a.txt").path], under: name),
            into: root.appending(path: "two").path)

        #expect(try files.contents(of: root.appending(path: "one").path) == [name])
        #expect(try files.contents(of: root.appending(path: "two").path) == [name])
    }

    // A link whose target starts with "baseline" keeps its target when the baseline is renamed.
    @Test func renamesEntriesButNotLinkTargets() async throws {
        defer { cleanUp() }
        try write("b", to: "baseline/baseline.txt")
        try FileManager.default.createSymbolicLink(
            atPath: root.appending(path: "baseline/link").path, withDestinationPath: "baseline.txt")

        try await unpack(
            try files.archive(root.appending(path: "baseline").path, as: "proj"), into: root.appending(path: "out").path
        )

        let link = root.appending(path: "out/proj/link").path
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "baseline.txt")
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "out/proj/baseline.txt").path))
    }
}

// A quarantine double's write that waits for the test.
final class Held: Sendable {
    private let waiting = Atomic(false)
    private let gate = DispatchSemaphore(value: 0)

    var isWaiting: Bool { waiting.load(ordering: .relaxed) }

    // The first write only: the root's.
    func wait() {
        guard !waiting.exchange(true, ordering: .relaxed) else { return }
        gate.wait()
    }

    func release() {
        gate.signal()
    }
}
