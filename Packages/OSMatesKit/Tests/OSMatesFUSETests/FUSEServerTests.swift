import Darwin
import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesFUSE

// The file server as virtiofs.exe, Linux and EDK2's VirtioFsDxe drive it, on temporary folders (ADR-0043). Flags and
// error numbers are Linux's.
@Suite(.timeLimit(.minutes(1))) struct FUSEServerTests {
    static let readOnly: UInt32 = 0
    static let writeOnly: UInt32 = 1
    static let readWrite: UInt32 = 2
    static let exclusive: UInt32 = 0o200
    static let truncate: UInt32 = 0o1000

    let folder: TemporaryFolder
    let server: FUSEServer
    let client: FUSEClient

    init() throws {
        folder = try TemporaryFolder()
        server = FUSEServer()
        client = FUSEClient(server)
        _ = server.setShares([SharedFolder(name: "work", folder: folder.url)], outside: [])
        client.initialize()
    }

    func share(_ name: String = "work") throws -> UInt64 {
        try #require(client.node(name))
    }

    func text(_ reply: FUSEClient.Reply?) -> String? {
        reply.map { String(decoding: $0.payload, as: UTF8.self) }
    }

    @Test func initializes() throws {
        let fresh = FUSEClient(FUSEServer())
        #expect(fresh.lookup(1, "work")?.error == LinuxErrno.inputOutput, "a request before INIT fails")
        // What virtiofs.exe asks, and a flag the server does not take.
        let reply = try #require(fresh.initialize(flags: 1 << 13 | 1 << 22 | 1 << 16))
        #expect(reply.error == 0 && reply.payload.count == 64)
        #expect(reply.u32(at: 0) == 7 && reply.u32(at: 4) == 31)
        #expect(reply.u32(at: 12) == 1 << 13 | 1 << 22, "only the flags asked for that it takes")
        #expect(reply.u32(at: 20) == 1 << 20, "max_write")
        #expect(reply.u32(at: 24) == 1, "time_gran")
        #expect(reply.u16(at: 28) == 256, "max_pages")
        // EDK2's VirtioFsDxe: 7.31 and DO_READDIRPLUS only.
        let firmware = try #require(FUSEClient(FUSEServer()).initialize(flags: 1 << 13))
        #expect(firmware.error == 0 && firmware.u32(at: 12) == 1 << 13 && firmware.u16(at: 28) == 0)
        #expect(FUSEClient(FUSEServer()).initialize(minor: 26)?.error == LinuxErrno.protocolError)
    }

    @Test func rootListsTheShares() throws {
        let other = try TemporaryFolder()
        let statuses = server.setShares(
            [
                SharedFolder(name: "work", folder: folder.url), SharedFolder(name: "docs", folder: other.url),
            ], outside: [])
        #expect(statuses.allSatisfy { $0.problem == nil })
        #expect(client.list(1)?.map(\.name) == ["docs", "work"])
        #expect(client.list(1, plus: false)?.map(\.name) == ["docs", "work"])
        let root = try #require(client.getattr(1))
        #expect(root.error == 0 && root.attributes.isDirectory && root.attributes.mode & 0o222 == 0)
        // The root changes only with the shares.
        #expect(client.mkdir(1, "new")?.error == LinuxErrno.accessDenied)
        #expect(client.create(1, "file", flags: Self.writeOnly)?.error == LinuxErrno.accessDenied)
        #expect(client.rmdir(1, "work")?.error == LinuxErrno.accessDenied)
        #expect(client.rename(1, "work", to: 1, "play")?.error == LinuxErrno.accessDenied)
        #expect(client.setattr(1, valid: 1, mode: 0o777)?.error == LinuxErrno.accessDenied)
        #expect(client.lookup(1, "missing")?.error == LinuxErrno.noEntry)
    }

    @Test func sharesComeAndGoWhileItRuns() throws {
        try folder.write("kept", to: "a.txt")
        let file = try #require(client.node("work/a.txt"))
        let handle = try #require(client.open(file, flags: Self.readOnly)).u64(at: 0)
        let directory = try #require(client.opendir(try share())).u64(at: 0)
        let other = try TemporaryFolder()
        _ = server.setShares(
            [
                SharedFolder(name: "work", folder: folder.url), SharedFolder(name: "new", folder: other.url),
            ], outside: [])
        #expect(client.list(1)?.map(\.name) == ["new", "work"])

        _ = server.setShares([SharedFolder(name: "new", folder: other.url)], outside: [])
        #expect(client.list(1)?.map(\.name) == ["new"])
        #expect(client.lookup(1, "work")?.error == LinuxErrno.noEntry)
        #expect(client.getattr(file)?.error == LinuxErrno.noEntry, "its nodes are gone")
        #expect(client.read(handle, size: 4)?.error == LinuxErrno.noEntry, "and its files closed")
        #expect(client.readdir(directory, plus: true)?.error == LinuxErrno.noEntry)
        #expect(client.release(handle)?.error == 0)
        // Its folder again, as a new share.
        _ = server.setShares([SharedFolder(name: "work", folder: folder.url)], outside: [])
        let again = try #require(client.node("work/a.txt"))
        #expect(again != file)
    }

    @Test func leavesOutWhatItCannotOpen() throws {
        let inside = try TemporaryFolder()
        let library = try TemporaryFolder()
        // The image cache need not exist yet.
        let protected = [library.url, inside.url.appending(path: "Caches/Images")]
        let guarded = FUSEServer()
        let statuses = guarded.setShares(
            [
                SharedFolder(name: "gone", folder: folder.url.appending(path: "missing")),
                SharedFolder(name: "ok", folder: folder.url),
            ], outside: protected)
        #expect(statuses.map(\.share.name) == ["gone", "ok"])
        #expect(statuses[0].problem?.contains("cannot open") == true)
        #expect(statuses[1].problem == nil)
        let machines = library.url.appending(path: "Machines")
        try FileManager.default.createDirectory(at: machines, withIntermediateDirectories: true)
        let caches = inside.url.appending(path: "Caches")
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let refused = guarded.setShares(
            [
                SharedFolder(name: "ok", folder: folder.url), SharedFolder(name: "library", folder: machines),
                SharedFolder(name: "caches", folder: caches),
            ], outside: protected)
        #expect(refused[1].problem?.contains("machine library") == true)
        #expect(refused[2].problem?.contains("image cache") == true)
        let sub = folder.url.appending(path: "sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let nested = guarded.setShares(
            [SharedFolder(name: "ok", folder: folder.url), SharedFolder(name: "nested", folder: sub)],
            outside: protected)
        #expect(nested[1].problem?.contains("another share") == true)
        // A share it serves goes when it turns out to hold a protected folder.
        let moved = guarded.setShares([SharedFolder(name: "ok", folder: folder.url)], outside: [sub])
        #expect(moved[0].problem?.contains("machine library") == true)
        let client = FUSEClient(guarded)
        client.initialize()
        #expect(client.lookup(1, "ok")?.error == LinuxErrno.noEntry)
    }

    // The Data volume's own path reaches every user's folders without passing a firmlink, so paths compare as the
    // volume names them.
    @Test func keepsOutAProtectedFolderBehindAFirmlink() throws {
        let guarded = FUSEServer()
        let statuses = guarded.setShares(
            [SharedFolder(name: "data", folder: URL(filePath: "/System/Volumes/Data"))], outside: [folder.url])
        #expect(statuses[0].problem?.contains("machine library") == true)
    }

    @Test func refusesNamesThatLeaveTheFolder() throws {
        let work = try share()
        #expect(client.lookup(work, "")?.error == LinuxErrno.invalid)
        for name in [".", ".."] {
            #expect(client.create(work, name, flags: Self.writeOnly)?.error == LinuxErrno.invalid)
            #expect(client.mkdir(work, name)?.error == LinuxErrno.invalid)
            #expect(client.unlink(work, name)?.error == LinuxErrno.invalid)
            #expect(client.rename(work, name, to: work, "moved")?.error == LinuxErrno.invalid)
        }
        #expect(client.send(1, node: work, Array("a/b".utf8) + [0])?.error == LinuxErrno.invalid)
        #expect(client.send(1, node: work, Array("unterminated".utf8))?.error == LinuxErrno.invalid)
        #expect(client.lookup(work, String(repeating: "x", count: 256))?.error == LinuxErrno.nameTooLong)
        #expect(client.create(work, "a\u{0}b", flags: Self.writeOnly)?.error == 0, "a name ends at its NUL")
        #expect(folder.exists("a"))
    }

    // virtiofs.exe opens a volume's root by looking up `.` in it.
    @Test func looksUpDotsWithinTheShares() throws {
        let root = try #require(client.lookup(1, "."))
        #expect(root.error == 0 && root.node == 1 && root.entryAttributes.isDirectory)
        #expect(client.lookup(1, "..")?.node == 1, "the root is its own parent")
        let work = try share()
        #expect(client.lookup(work, ".")?.node == work)
        #expect(client.lookup(work, "..")?.node == 1)
        try FileManager.default.createDirectory(
            at: folder.url.appending(path: "sub/inner"), withIntermediateDirectories: true)
        let sub = try #require(client.node("work/sub"))
        let inner = try #require(client.node("work/sub/inner"))
        let parent = try #require(client.lookup(inner, ".."))
        #expect(parent.error == 0 && parent.node == sub && parent.entryAttributes.isDirectory)
        try folder.write("text", to: "a.txt")
        let file = try #require(client.node("work/a.txt"))
        #expect(client.lookup(file, ".")?.error == LinuxErrno.notDirectory)
        // Each lookup counts, so the guest forgets the node with what it got.
        client.forget(sub, 3)
        #expect(client.getattr(sub)?.error == LinuxErrno.noEntry)
    }

    @Test func neverFollowsALink() throws {
        try FileManager.default.createSymbolicLink(
            atPath: folder.url.appending(path: "etc").path(percentEncoded: false), withDestinationPath: "/etc")
        let work = try share()
        let link = try #require(client.lookup(work, "etc"))
        #expect(link.error == 0 && link.entryAttributes.isLink)
        #expect(client.open(link.node, flags: Self.readOnly)?.error == LinuxErrno.loop)
        #expect(client.lookup(link.node, "hosts")?.error == LinuxErrno.notDirectory)
        #expect(client.opendir(link.node)?.error == LinuxErrno.notDirectory)
        #expect(text(client.readlink(link.node)) == "/etc")
        // A link the guest made would be followed by the Mac's programs.
        let symlink = client.send(6, node: work, FUSEClient.name("l") + FUSEClient.name("/"))
        #expect(symlink?.error == LinuxErrno.notPermitted)
        let file = try #require(client.create(work, "f", flags: Self.writeOnly))
        let hardLink = client.send(13, node: work, FUSEClient.u64(file.node) + FUSEClient.name("hard"))
        #expect(hardLink?.error == LinuxErrno.notPermitted)
        let node = client.send(
            8, node: work, FUSEClient.u32(0o10644) + [UInt8](repeating: 0, count: 12) + FUSEClient.name("p"))
        #expect(node?.error == LinuxErrno.notPermitted)
        #expect(!folder.exists("l") && !folder.exists("hard") && !folder.exists("p"))
    }

    @Test func refusesPipesAndSocketsWithoutBlocking() throws {
        #expect(mkfifo(folder.url.appending(path: "fifo").path(percentEncoded: false), 0o644) == 0)
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(socket) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(folder.url.appending(path: "s").path(percentEncoded: false).utf8) + [0]
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0)
        let work = try share()
        for name in ["fifo", "s"] {
            let node = try #require(client.lookup(work, name))
            #expect(node.error == 0)
            for flags in [Self.readOnly, Self.writeOnly] {
                #expect(client.open(node.node, flags: flags)?.error == LinuxErrno.accessDenied)
            }
        }
        #expect(client.create(work, "fifo", flags: Self.writeOnly)?.error == LinuxErrno.accessDenied)
    }

    @Test func keepsANodeInItsShare() throws {
        let other = try TemporaryFolder()
        _ = server.setShares(
            [
                SharedFolder(name: "work", folder: folder.url), SharedFolder(name: "other", folder: other.url),
            ], outside: [])
        try folder.write("a", to: "a.txt")
        let work = try share()
        let otherShare = try share("other")
        #expect(client.rename(work, "a.txt", to: otherShare, "a.txt")?.error == LinuxErrno.crossDevice)
        #expect(client.rename2(work, "a.txt", to: otherShare, "a.txt", flags: 0)?.error == LinuxErrno.crossDevice)
        #expect(folder.exists("a.txt") && !other.exists("a.txt"))
        let inode = try #require(client.lookup(work, "a.txt")).entryAttributes.inode
        #expect(inode >> 56 != 0, "an inode carries its share's slot")
    }

    @Test func clearsSetIDBitsAndKeepsTheOwner() throws {
        let work = try share()
        let file = try #require(client.create(work, "tool", flags: Self.writeOnly, mode: 0o755))
        let changed = try #require(client.setattr(file.node, valid: 1, mode: 0o6755))
        #expect(changed.error == 0 && changed.attributes.mode & 0o7777 == 0o755)
        let owner = changed.attributes.uid
        #expect(client.setattr(file.node, valid: 2, uid: owner + 1)?.error == LinuxErrno.notPermitted)
        #expect(client.setattr(file.node, valid: 2, uid: owner)?.error == 0)
        #expect(client.setattr(file.node, valid: 4, gid: getgid() + 1)?.error == LinuxErrno.notPermitted)
    }

    @Test func renamesWithRename2Flags() throws {
        try folder.write("one", to: "a")
        try folder.write("two", to: "b")
        let work = try share()
        let a = try #require(client.node("work/a"))
        #expect(client.rename2(work, "a", to: work, "b", flags: 1)?.error == LinuxErrno.exists, "RENAME_NOREPLACE")
        #expect(client.rename2(work, "a", to: work, "b", flags: 2)?.error == 0, "RENAME_EXCHANGE")
        #expect(folder.contents(of: "a") == "two" && folder.contents(of: "b") == "one")
        #expect(client.lookup(work, "b")?.node == a, "the node follows its file")
        #expect(client.rename2(work, "b", to: work, "c", flags: 4)?.error == LinuxErrno.invalid, "RENAME_WHITEOUT")
        #expect(client.rename2(work, "b", to: work, "c", flags: 0)?.error == 0)
        #expect(folder.contents(of: "c") == "one" && !folder.exists("b"))
        #expect(client.rename(work, "c", to: work, "a")?.error == 0)
        #expect(folder.contents(of: "a") == "one")
    }

    @Test func aReadOnlyShareTakesNoChange() throws {
        try folder.write("text", to: "a.txt")
        try FileManager.default.createDirectory(
            at: folder.url.appending(path: "dir"), withIntermediateDirectories: true)
        let opened = try #require(client.node("work/a.txt").flatMap { client.open($0, flags: Self.readWrite) })
        let writable = opened.u64(at: 0)
        _ = server.setShares([SharedFolder(name: "work", folder: folder.url, readOnly: true)], outside: [])
        let before = folder.snapshot()
        let work = try share()
        let file = try #require(client.node("work/a.txt"))
        let denied = LinuxErrno.accessDenied
        #expect(client.create(work, "new", flags: Self.writeOnly)?.error == denied)
        #expect(client.open(file, flags: Self.writeOnly)?.error == denied)
        #expect(client.open(file, flags: Self.readOnly | Self.truncate)?.error == denied)
        #expect(client.write(writable, Array("x".utf8))?.error == denied, "a file opened before the switch")
        #expect(client.fallocate(writable, length: 100)?.error == denied)
        #expect(client.setattr(file, valid: 8, size: 0)?.error == denied)
        #expect(client.mkdir(work, "d")?.error == denied)
        #expect(client.rmdir(work, "dir")?.error == denied)
        #expect(client.unlink(work, "a.txt")?.error == denied)
        #expect(client.rename(work, "a.txt", to: work, "b.txt")?.error == denied)
        #expect(client.rename2(work, "a.txt", to: work, "b.txt", flags: 0)?.error == denied)
        let reading = try #require(client.open(file, flags: Self.readOnly))
        #expect(reading.error == 0)
        #expect(text(client.read(reading.u64(at: 0), size: 100)) == "text")
        #expect(folder.snapshot() == before)
        // No write permission shows, as virtiofs.exe refuses a delete by that alone.
        #expect(try #require(client.getattr(file)).attributes.mode & 0o222 == 0)
        #expect(try #require(client.lookup(work, "dir")).entryAttributes.mode & 0o222 == 0)
        let listed = try #require(client.list(work))
        #expect(listed.count == 4 && listed.allSatisfy { ($0.attributes?.mode ?? 0o222) & 0o222 == 0 })
    }

    @Test func translatesFlagsAndErrors() {
        #expect(
            LinuxOpenFlags.darwin(0o100 | 0o200 | 0o1000 | 0o2000 | 2) == O_CREAT | O_EXCL | O_TRUNC | O_APPEND | O_RDWR
        )
        #expect(LinuxOpenFlags.darwin(1) == O_WRONLY)
        // O_DIRECTORY, O_NOFOLLOW and O_DIRECT, as arm64 Linux and virtiofs.exe number them, change nothing.
        #expect(LinuxOpenFlags.darwin(0o40000 | 0o100000 | 0o200000) == O_RDONLY)
        #expect(LinuxOpenFlags.darwin(0o4010000) == O_SYNC && LinuxOpenFlags.darwin(0o10000) == O_DSYNC)
        #expect(LinuxErrno.of(darwin: ENOTEMPTY) == 39)
        #expect(LinuxErrno.of(darwin: ELOOP) == 40)
        #expect(LinuxErrno.of(darwin: ENAMETOOLONG) == 36)
        #expect(LinuxErrno.of(darwin: ENOSYS) == 38)
        #expect(LinuxErrno.of(darwin: EAGAIN) == 11 && LinuxErrno.of(darwin: EDEADLK) == 35)
        #expect(LinuxErrno.of(darwin: EACCES) == 13 && LinuxErrno.of(darwin: EXDEV) == 18)
        #expect(LinuxErrno.of(darwin: EOPNOTSUPP) == 95 && LinuxErrno.of(darwin: EDQUOT) == 122)
    }

    @Test func createAddsOCreat() throws {
        let work = try share()
        // virtiofs.exe sends the access mode and O_EXCL only.
        let created = try #require(client.create(work, "made.txt", flags: Self.writeOnly | Self.exclusive))
        #expect(created.error == 0 && folder.exists("made.txt"))
        #expect(client.create(work, "made.txt", flags: Self.writeOnly | Self.exclusive)?.error == LinuxErrno.exists)
        #expect(client.unlink(work, "missing")?.error == LinuxErrno.noEntry)
        try folder.write("x", to: "full/x")
        #expect(client.rmdir(work, "full")?.error == LinuxErrno.notEmpty)
        #expect(client.send(99, node: work, [])?.error == LinuxErrno.notImplemented, "an opcode it does not serve")
        let xattr = client.send(22, node: work, [UInt8](repeating: 0, count: 8) + FUSEClient.name("user.x"))
        #expect(xattr?.error == LinuxErrno.notImplemented)
    }

    // Windows gives times in 100 ns: the agent's replay sets the time the file has, which keeps its nanoseconds
    // (ADR-0082).
    @Test func leavesATimeEqualAtAHundredNanoseconds() throws {
        let work = try share()
        try folder.write("x", to: "a.txt")
        let path = folder.url.appending(path: "a.txt").path(percentEncoded: false)
        var times = [
            timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: 1_800_000_000, tv_nsec: 123_456_789),
        ]
        #expect(utimensat(AT_FDCWD, path, &times, 0) == 0)
        let file = try #require(client.lookup(work, "a.txt")).node
        let modified = { () -> timespec in
            var status = stat()
            _ = lstat(path, &status)
            return status.st_mtimespec
        }

        #expect(client.setattr(file, valid: 32, mtime: 1_800_000_000, mtimeNanoseconds: 123_456_700)?.error == 0)
        #expect(modified().tv_sec == 1_800_000_000 && modified().tv_nsec == 123_456_789, "left as it is")
        #expect(client.setattr(file, valid: 32, mtime: 1_800_000_000, mtimeNanoseconds: 123_456_600)?.error == 0)
        #expect(modified().tv_nsec == 123_456_600, "another time is set")
    }

    @Test func roundTripsFiles() throws {
        let work = try share()
        let created = try #require(client.create(work, "data.bin", flags: Self.readWrite | Self.exclusive))
        #expect(created.error == 0)
        let handle = created.u64(at: 128)
        let bytes = (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        #expect(client.write(handle, bytes)?.u32(at: 0) == UInt32(bytes.count))
        #expect(client.write(handle, offset: 300_000, Array("end".utf8))?.error == 0)
        #expect(client.fsync(handle)?.error == 0)
        #expect(client.read(handle, size: 1 << 20)?.payload == bytes + Array("end".utf8))
        #expect(client.read(handle, offset: 299_998, size: 4)?.payload == Array(bytes.suffix(2)) + Array("en".utf8))
        let resized = try #require(
            client.setattr(created.node, valid: 8 | 32 | 64, handle: handle, size: 10, mtime: 1_000_000_000))
        #expect(resized.error == 0 && resized.attributes.size == 10)
        #expect(resized.attributes.modificationTime == 1_000_000_000)
        let path = folder.url.appending(path: "data.bin").path(percentEncoded: false)
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int == 10)
        #expect(client.fallocate(handle, length: 4096)?.error == 0)
        #expect(client.getattr(created.node, handle: handle)?.attributes.size == 4096)
        #expect(client.release(handle)?.error == 0)
        #expect(client.read(handle, size: 1)?.error == LinuxErrno.badHandle)

        #expect(client.mkdir(work, "sub")?.error == 0)
        let sub = try #require(client.node("work/sub"))
        #expect(client.rename(work, "data.bin", to: sub, "moved.bin")?.error == 0)
        #expect(folder.exists("sub/moved.bin"))
        let entries = try #require(client.list(sub))
        #expect(entries.map(\.name) == [".", "..", "moved.bin"])
        #expect(entries[2].node == created.node, "READDIRPLUS gives the node the file had")
        #expect(entries[2].offset == 3)
        #expect(client.list(sub, plus: false)?.map(\.name) == [".", "..", "moved.bin"])
        #expect(client.unlink(sub, "moved.bin")?.error == 0)
        #expect(client.rmdir(work, "sub")?.error == 0)
        #expect(!folder.exists("sub"))

        let volume = try #require(client.statfs(work))
        #expect(volume.error == 0 && volume.payload.count == 80 && volume.u64(at: 0) > 0)
        #expect(client.statfs(1)?.u64(at: 0) == volume.u64(at: 0), "the root reports the first share's volume")
    }

    @Test func findsADecomposedNameComposed() throws {
        try folder.write("v", to: "Ba\u{301}o ca\u{301}o.txt")
        let work = try share()
        #expect(client.lookup(work, "Báo cáo.txt".precomposedStringWithCanonicalMapping)?.error == 0)
    }

    @Test func pagesThroughALongListing() throws {
        for index in 0..<200 {
            try folder.write("\(index)", to: "file-\(index).txt")
        }
        let handle = try #require(client.opendir(try share())).u64(at: 0)
        var names: [String] = []
        var offset: UInt64 = 0
        var replies = 0
        while let reply = client.readdir(handle, offset: offset, size: 4096, plus: true), !reply.payload.isEmpty {
            #expect(reply.payload.count <= 4096)
            let entries = FUSEClient.entries(of: reply.payload, plus: true)
            names += entries.map(\.name)
            offset = entries.last?.offset ?? offset
            replies += 1
        }
        #expect(replies > 1)
        #expect(names.count == 202 && Set(names).count == 202)
    }

    @Test func nodesFollowTheirIdentity() throws {
        try folder.write("old", to: "dir/inner/file.txt")
        let inner = try #require(client.node("work/dir/inner"))
        #expect(client.list(inner) != nil, "its descriptor is cached")
        // The host renames the directory: the guest's node still reaches it.
        try FileManager.default.moveItem(
            at: folder.url.appending(path: "dir"), to: folder.url.appending(path: "renamed"))
        let file = try #require(client.lookup(inner, "file.txt"))
        #expect(file.error == 0)
        // The host replaces the file: the node of the old one is gone, its name has a new node.
        try FileManager.default.removeItem(at: folder.url.appending(path: "renamed/inner/file.txt"))
        try folder.write("new", to: "renamed/inner/file.txt")
        #expect(client.getattr(file.node)?.error == LinuxErrno.noEntry)
        #expect(client.open(file.node, flags: Self.readOnly)?.error == LinuxErrno.noEntry)
        #expect(client.lookup(inner, "file.txt")?.node != file.node)
        #expect(client.getattr(123_456)?.error == LinuxErrno.noEntry, "an unknown node")
    }

    @Test func reopensAnEvictedDirectoryThroughItsParent() throws {
        let small = FUSEServer(limits: FUSEServer.Limits(directoryDescriptors: 2))
        let client = FUSEClient(small)
        _ = small.setShares([SharedFolder(name: "work", folder: folder.url)], outside: [])
        client.initialize()
        for name in ["a", "b", "c", "d"] {
            try folder.write(name, to: "\(name)/x/f")
        }
        let nodes = try ["a", "b", "c", "d"].map { try #require(client.node("work/\($0)/x")) }
        for node in nodes {
            #expect(client.lookup(node, "f")?.error == 0)
        }
        // The first was closed by now, and opens again through its parent's name.
        #expect(client.lookup(nodes[0], "f")?.error == 0)
        // Replaced on the host while closed: gone.
        try FileManager.default.removeItem(at: folder.url.appending(path: "a/x"))
        try folder.write("a", to: "a/x/f")
        for node in nodes.dropFirst() {
            _ = client.lookup(node, "f")
        }
        #expect(client.lookup(nodes[0], "f")?.error == LinuxErrno.noEntry)
    }

    @Test func forgetsNodesAndBoundsThem() throws {
        let small = FUSEServer(limits: FUSEServer.Limits(nodes: 4, handles: 2))
        let client = FUSEClient(small)
        _ = small.setShares([SharedFolder(name: "work", folder: folder.url)], outside: [])
        client.initialize()
        for index in 0..<4 {
            try folder.write("\(index)", to: "\(index)")
        }
        let work = try #require(client.node("work"))
        let first = try #require(client.lookup(work, "0")).node
        let second = try #require(client.lookup(work, "1")).node
        let third = try #require(client.lookup(work, "2")).node
        // The share's node and three files: the bound is reached.
        #expect(client.lookup(work, "3")?.error == LinuxErrno.tooManyNodes)
        #expect(client.lookup(work, "0")?.node == first, "a node looked up again needs no room")
        client.forget(first, 2)
        #expect(client.getattr(first)?.error == LinuxErrno.noEntry)
        client.batchForget([(second, 1), (third, 1)])
        #expect(client.getattr(second)?.error == LinuxErrno.noEntry)
        let last = try #require(client.lookup(work, "3"))
        #expect(last.error == 0)
        client.forget(999, 1)
        client.forget(work, 10)
        #expect(client.getattr(work)?.error == 0, "a share's folder is never forgotten")
        #expect(client.open(last.node, flags: Self.readOnly)?.error == 0)
        #expect(client.open(last.node, flags: Self.readOnly)?.error == 0)
        #expect(client.open(last.node, flags: Self.readOnly)?.error == LinuxErrno.tooManyFiles)
        #expect(client.opendir(work)?.error == LinuxErrno.tooManyFiles)
    }

    @Test func aResetEndsTheSession() throws {
        try folder.write("a", to: "a")
        let file = try #require(client.node("work/a"))
        let handle = try #require(client.open(file, flags: Self.readOnly)).u64(at: 0)
        server.endSession()
        #expect(client.getattr(file)?.error == LinuxErrno.inputOutput, "INIT comes first again")
        client.initialize()
        #expect(client.getattr(file)?.error == LinuxErrno.noEntry)
        #expect(client.read(handle, size: 1)?.error == LinuxErrno.badHandle)
        #expect(client.node("work/a") != nil)
        #expect(client.send(38, node: 1, [])?.error == 0, "DESTROY")
        #expect(client.lookup(1, "work")?.error == LinuxErrno.inputOutput)
    }

    // Random and truncated requests, lengths that disagree with their bytes, names without an end and unknown nodes
    // get an error or nothing, and change nothing outside the share (SF-10).
    @Test func survivesMalformedRequests() throws {
        try folder.write("keep", to: "keep.txt")
        let outside = try TemporaryFolder()
        try outside.write("outside", to: "o.txt")
        let before = outside.snapshot()
        var random = SystemRandomNumberGenerator()
        let opcodes: [UInt32] = [
            1, 2, 3, 4, 5, 6, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 20, 25, 26, 27, 28, 29, 30, 35, 36, 38, 42, 43,
            44, 45, 99,
        ]
        for round in 0..<3000 {
            let opcode = opcodes[Int(random.next() % UInt64(opcodes.count))]
            let body = (0..<Int(random.next() % 96)).map { _ in
                random.next() % 4 == 0 ? 0 : UInt8(truncatingIfNeeded: random.next())
            }
            let node = [0, 1, 2, 3, 4, UInt64.max, random.next()][Int(random.next() % 7)]
            switch round % 4 {
            case 0:
                _ = client.send(opcode, node: node, body)
            case 1:
                let header =
                    FUSEClient.u32(UInt32(random.next() % 4096)) + FUSEClient.u32(opcode)
                    + FUSEClient.u64(UInt64(round))
                    + FUSEClient.u64(node) + [UInt8](repeating: 0, count: 16)
                _ = client.exchange(header + body)
            case 2:
                _ = client.exchange(Array((FUSEClient.u32(40) + FUSEClient.u32(opcode)).prefix(Int(random.next() % 8))))
            default:
                _ = client.send(opcode, node: node, body, room: Int(random.next() % 64))
            }
            if round % 500 == 0 { client.initialize() }
        }
        #expect(outside.snapshot() == before)
        #expect(client.initialize()?.error == 0)
    }

    // virtiofs.exe keeps every node it is given until a delete, its service's stop or a restart: a listing gives
    // none but a link's, which it reads the target of by its node, and those it already has.
    @Test func listsWithoutTakingNodes() throws {
        let small = FUSEServer(limits: FUSEServer.Limits(nodes: 3))
        let client = FUSEClient(small)
        _ = small.setShares([SharedFolder(name: "work", folder: folder.url)], outside: [])
        client.initialize()
        for index in 0..<20 {
            try folder.write("\(index)", to: "file-\(index)")
        }
        try FileManager.default.createSymbolicLink(
            atPath: folder.url.appending(path: "link").path(percentEncoded: false), withDestinationPath: "/etc")
        let work = try #require(client.node("work"))
        let known = try #require(client.node("work/file-3"))
        let entries = try #require(client.list(work))
        #expect(entries.count == 23, "every entry, past the bound")
        #expect(entries.first { $0.name == "file-3" }?.node == known)
        #expect(entries.first { $0.name == "link" }.map { $0.node != 0 && $0.attributes?.isLink == true } == true)
        #expect(entries.filter { $0.name.hasPrefix("file-") && $0.name != "file-3" }.allSatisfy { $0.node == 0 })
        #expect(entries.dropFirst(2).allSatisfy { ($0.attributes?.inode ?? 0) >> 56 != 0 }, "with the share's inodes")
        // The share, file-3 and the link: the bound is reached; another link gets none.
        try FileManager.default.createSymbolicLink(
            atPath: folder.url.appending(path: "other").path(percentEncoded: false), withDestinationPath: "/tmp")
        let again = try #require(client.list(work))
        #expect(again.first { $0.name == "other" }?.node == 0)
        #expect(client.lookup(work, "file-4")?.error == LinuxErrno.tooManyNodes)
    }

    // At the bound, a node whose name the Mac gave another file goes, unless a file of it is open.
    @Test func dropsNodesWhoseNameWentElsewhere() throws {
        let small = FUSEServer(limits: FUSEServer.Limits(nodes: 3))
        let client = FUSEClient(small)
        _ = small.setShares([SharedFolder(name: "work", folder: folder.url)], outside: [])
        client.initialize()
        try folder.write("a", to: "a")
        try folder.write("b", to: "b")
        let work = try share()
        let first = try #require(client.lookup(work, "a")).node
        let opened = try #require(client.open(first, flags: Self.readOnly)).u64(at: 0)
        try FileManager.default.removeItem(at: folder.url.appending(path: "a"))
        try folder.write("A", to: "a")
        let second = try #require(client.lookup(work, "a"))
        #expect(second.error == 0 && second.node != first)
        #expect(client.lookup(work, "b")?.error == LinuxErrno.tooManyNodes, "the open file keeps its node")
        #expect(text(client.read(opened, size: 1)) == "a")
        #expect(client.release(opened)?.error == 0)
        let b = try #require(client.lookup(work, "b"))
        #expect(b.error == 0)
        #expect(client.getattr(first)?.error == LinuxErrno.noEntry)
        #expect(client.getattr(second.node)?.error == 0)
    }

    // A listing is read from the host as the guest pages through it, from where each handle is.
    @Test func pagesThroughListingsOfManyHandles() throws {
        for index in 0..<300 {
            try folder.write("\(index)", to: "file-\(index).txt")
        }
        let work = try share()
        let handles = try (0..<3).map { _ in try #require(client.opendir(work)).u64(at: 0) }
        func page(_ handle: UInt64, from offset: UInt64) -> [FUSEClient.Entry] {
            client.readdir(handle, offset: offset, size: 2048, plus: true).map {
                FUSEClient.entries(of: $0.payload, plus: true)
            } ?? []
        }
        var offsets = [UInt64](repeating: 0, count: handles.count)
        var names = [[String]](repeating: [], count: handles.count)
        var firstPage: [String] = []
        while true {
            var read = false
            for (index, handle) in handles.enumerated() {
                let entries = page(handle, from: offsets[index])
                if index == 0 && offsets[index] == 0 { firstPage = entries.map(\.name) }
                guard let last = entries.last else { continue }
                names[index] += entries.map(\.name)
                offsets[index] = last.offset
                read = true
            }
            guard read else { break }
        }
        for listed in names {
            #expect(listed.count == 302 && Set(listed).count == 302)
        }
        #expect(page(handles[0], from: 0).map(\.name) == firstPage, "from the start again")
        let middle = page(handles[1], from: 150)
        #expect(middle.first?.offset == 151 && middle.first?.name == names[1][150])
        for handle in handles {
            #expect(client.release(handle, directory: true)?.error == 0)
        }
    }

    // A node deep below directories whose descriptors were closed opens down from the nearest open one.
    @Test func reachesADeepNodeWithItsAncestorsClosed() throws {
        let small = FUSEServer(limits: FUSEServer.Limits(directoryDescriptors: 2))
        let client = FUSEClient(small)
        _ = small.setShares([SharedFolder(name: "work", folder: folder.url)], outside: [])
        client.initialize()
        var node = try #require(client.node("work"))
        for _ in 0..<400 {
            let made = try #require(client.mkdir(node, "d"))
            try #require(made.error == 0)
            node = made.node
        }
        let work = try #require(client.node("work"))
        for name in ["a", "b", "c"] {
            let made = try #require(client.mkdir(work, name))
            #expect(client.lookup(made.node, "x")?.error == LinuxErrno.noEntry)
        }
        #expect(client.getattr(node)?.attributes.isDirectory == true)
        #expect(client.create(node, "deep.txt", flags: Self.writeOnly)?.error == 0)
        let path = (0..<400).map { _ in "d" }.joined(separator: "/") + "/deep.txt"
        #expect(folder.exists(path))
    }

    // The Mac moves directories, and the guest renames one into what it still thinks is below it.
    @Test func refusesANodeThatWouldBeItsOwnAncestor() throws {
        let small = FUSEServer(limits: FUSEServer.Limits(directoryDescriptors: 2))
        let client = FUSEClient(small)
        _ = small.setShares([SharedFolder(name: "work", folder: folder.url)], outside: [])
        client.initialize()
        try FileManager.default.createDirectory(
            at: folder.url.appending(path: "a/b"), withIntermediateDirectories: true)
        let work = try share()
        let a = try #require(client.node("work/a"))
        let b = try #require(client.node("work/a/b"))
        _ = client.lookup(b, "z")
        try FileManager.default.moveItem(at: folder.url.appending(path: "a/b"), to: folder.url.appending(path: "b"))
        #expect(client.rename(work, "a", to: b, "a")?.error == 0)
        for name in ["x", "y"] {
            let made = try #require(client.mkdir(work, name))
            _ = client.lookup(made.node, "z")
        }
        #expect(client.getattr(a)?.error == LinuxErrno.noEntry)
        #expect(client.getattr(b)?.error == LinuxErrno.noEntry)
        #expect(folder.exists("b/a"))
    }

    // F_PREALLOCATE counts from what the file has allocated, and F_PUNCHHOLE takes whole blocks.
    @Test func allocatesAndPunchesHolesAsLinuxDoes() throws {
        let work = try share()
        let created = try #require(client.create(work, "big", flags: Self.readWrite))
        let handle = created.u64(at: 128)
        #expect(client.write(handle, [UInt8](repeating: 0xFF, count: 65536))?.error == 0)
        #expect(client.fallocate(handle, length: 1 << 20, mode: 1)?.error == 0, "FALLOC_FL_KEEP_SIZE")
        var status = stat()
        #expect(stat(folder.url.appending(path: "big").path(percentEncoded: false), &status) == 0)
        #expect(status.st_size == 65536 && status.st_blocks * 512 <= 1 << 20)

        #expect(client.fallocate(handle, offset: 100, length: 10000, mode: 3)?.error == 0, "PUNCH_HOLE | KEEP_SIZE")
        #expect(client.fallocate(handle, offset: 60000, length: 1 << 20, mode: 3)?.error == 0, "past the end")
        let data = try #require(client.read(handle, size: 1 << 17)).payload
        #expect(data.count == 65536)
        #expect(data[..<100].allSatisfy { $0 == 0xFF } && data[100..<10100].allSatisfy { $0 == 0 })
        #expect(data[10100..<60000].allSatisfy { $0 == 0xFF } && data[60000...].allSatisfy { $0 == 0 })
        #expect(client.fallocate(handle, length: 10, mode: 8)?.error == LinuxErrno.notSupported, "ZERO_RANGE")
    }

    @Test func twoServersShareOneFolderWithoutCaching() throws {
        let other = FUSEServer()
        let second = FUSEClient(other)
        _ = other.setShares([SharedFolder(name: "work", folder: folder.url)], outside: [])
        second.initialize()
        let created = try #require(client.create(try share(), "shared.txt", flags: Self.readWrite))
        #expect(client.write(created.u64(at: 128), Array("first".utf8))?.error == 0)
        let file = try #require(second.node("work/shared.txt"))
        let opened = try #require(second.open(file, flags: Self.readOnly)).u64(at: 0)
        #expect(text(second.read(opened, size: 100)) == "first")
        #expect(client.write(created.u64(at: 128), Array("FIRST".utf8))?.error == 0)
        #expect(text(second.read(opened, size: 100)) == "FIRST")
    }
}
