import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesImages

// The unpacker: osmatesd's side runs a process and reads its one line, and the child's side unpacks every format into
// a sparse RAW disk that a new machine's firmware starts (ADR-0090).
@Suite(.serialized, .timeLimit(.minutes(1))) final class ImageUnpackerTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-unpacker-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func file(_ data: Data, named name: String = UUID().uuidString) throws -> URL {
        let url = root.appending(path: name)
        try data.write(to: url)
        return url
    }

    func folder() throws -> URL {
        let folder = root.appending(path: "staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func unpack(_ url: URL, limit: UInt64 = .max, check: Bool = false, format: ImageFormat? = nil) throws
        -> (DiskImageInfo, URL)
    {
        let folder = try folder()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let info = try ImageUnpacker.unpack(
            handle, into: folder, options: ImageUnpacker.Options(format: format, limit: limit, check: check),
            diskutil: ASIFImage.diskutil, stop: StopSignal())
        return (info, folder.appending(path: ImageUnpacker.diskName))
    }

    // A stub of osmatesd that prints `output` and `error` and exits with `status`, or sleeps to be cancelled.
    func stub(output: String = "", error: String = "", status: Int32 = 0, sleeps: Bool = false) throws -> URL {
        let script = root.appending(path: "stub-\(UUID().uuidString).sh")
        let body =
            sleeps
            ? "exec /bin/sleep 30\n"
            : "printf '%s' '\(output)'\nprintf '%s' '\(error)' >&2\nexit \(status)\n"
        try Data("#!/bin/sh\n\(body)".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    func runParent(_ executable: URL, folder: URL) async throws -> DiskImageInfo {
        try await Self.runParent(executable, folder: folder, input: try file(Data(count: 512)))
    }

    static func runParent(_ executable: URL, folder: URL, input file: URL) async throws -> DiskImageInfo {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        return try await ImageUnpacker(executable: executable).run(
            input, into: folder, options: ImageUnpacker.Options(format: nil, limit: 1 << 30, check: false))
    }

    // An outdated osmatesd runs nothing of its bundle, which an update replaced (ADR-0093 point 5): a child it tried
    // to start would fail for its missing executable instead.
    @Test func runsNoChildWhatTheDaemonDoesNotAllow() async throws {
        let child = URL(filePath: "/nonexistent/osmatesd")
        let input = try FileHandle(forReadingFrom: try file(Data(count: 512)))
        defer { try? input.close() }
        let unpacker = ImageUnpacker(executable: child, allow: { throw ImageError.unpackerFailed("updating") })

        await #expect(throws: ImageError.unpackerFailed("updating")) {
            _ = try await unpacker.run(
                input, into: try self.folder(),
                options: ImageUnpacker.Options(format: nil, limit: 1 << 30, check: false))
        }
    }

    @Test func theParentReadsTheChildsLine() async throws {
        let info = DiskImageInfo(
            format: .qcow2, fileSize: 512, virtualSize: 1 << 30, allocated: 1 << 20, bootLoader: "x")
        let line = String(decoding: try JSONEncoder().encode(ImageUnpacker.Outcome.unpacked(info)), as: UTF8.self)
        let folder = try folder()
        #expect(try await runParent(try stub(output: line + "\n"), folder: folder) == info)
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func theParentMapsTheChildsRefusalAndFailure() async throws {
        let refused = String(
            decoding: try JSONEncoder().encode(ImageUnpacker.Outcome.refused(.x86Only)), as: UTF8.self)
        var folder = try folder()
        await #expect(throws: ImageError.unsupportedImage(.x86Only)) {
            _ = try await runParent(try stub(output: refused, status: 1), folder: folder)
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path), "the parent deletes the staging folder")
        folder = try self.folder()
        await #expect(throws: ImageError.unpackerFailed("the unpacker ended with status 1: it broke")) {
            _ = try await runParent(try stub(error: "it broke", status: 1), folder: folder)
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    // ADR-0104: a volume that fills while the child writes the disk is a full volume to the library, not a failure.
    @Test func theParentTellsAFullVolumeFromTheChildsLine() async throws {
        #expect(ImageUnpacker.Outcome(VolumeFilled(volume: "Data")) == .volumeFilled(volume: "Data"))
        let filled = String(
            decoding: try JSONEncoder().encode(ImageUnpacker.Outcome.volumeFilled(volume: "Data")), as: UTF8.self)
        let folder = try folder()
        await #expect(throws: VolumeFilled(volume: "Data")) {
            _ = try await runParent(try stub(output: filled, status: 1), folder: folder)
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func tellsAFullVolumeFromOtherWriteFailures() {
        #expect(OutOfSpace.matches(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))))
        #expect(OutOfSpace.matches(NSError(domain: NSPOSIXErrorDomain, code: Int(EDQUOT))))
        #expect(OutOfSpace.matches(CocoaError(.fileWriteOutOfSpace)))
        let wrapped = NSError(
            domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
        #expect(OutOfSpace.matches(wrapped))
        #expect(!OutOfSpace.matches(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
        #expect(OutOfSpace.matches(code: ENOSPC) && !OutOfSpace.matches(code: EIO))
        let filled = OutOfSpace.filled(writing: root.appending(path: "disk.img"))
        #expect(
            !filled.volume.isEmpty && !filled.volume.hasPrefix("/"), "the volume's name, as the room checks give it")
    }

    @Test func aCancelEndsTheChild() async throws {
        let folder = try folder()
        let (script, pids) = try sleeper()
        let started = ContinuousClock.now
        let input = try file(Data(count: 512))
        let run = Task { try await Self.runParent(script, folder: folder, input: input) }
        try await eventually { FileManager.default.fileExists(atPath: pids.path) }
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func passesItsOptionsAsArguments() throws {
        let folder = URL(filePath: "/tmp/staging", directoryHint: .isDirectory)
        let arguments = ImageUnpacker.arguments(
            folder: folder, options: ImageUnpacker.Options(format: .tarXZ(member: "disk.raw"), limit: 42, check: true))
        #expect(
            arguments == [
                "--unpack-image", "--output", "/tmp/staging", "--limit", "42", "--format", "tar-xz:disk.raw", "--check",
            ])
        let (parsed, options) = try ImageUnpacker.parse(Array(arguments.dropFirst()))
        #expect(
            parsed.path == "/tmp/staging"
                && options == ImageUnpacker.Options(format: .tarXZ(member: "disk.raw"), limit: 42, check: true))
    }

    @Test func unpacksARawDiskWithHoles() throws {
        let disk = SyntheticImages.bootableDisk(size: 34 << 20, extra: [(20 << 20, Data(repeating: 0xCD, count: 8192))])
        let url = root.appending(path: "sparse.raw")
        try SyntheticImages.writeSparse(disk, to: url)
        let (info, unpacked) = try unpack(url)
        #expect(try Data(contentsOf: unpacked) == disk)
        #expect(info.format == .raw && info.virtualSize == UInt64(disk.count))
        #expect(info.bootLoader == "\\EFI\\BOOT\\BOOTAA64.EFI on partition 1 (EFI system)")
        let runs = SyntheticImages.dataRuns(disk).reduce(0) { $0 + $1.count }
        #expect((info.allocated ?? 0) <= UInt64(runs + (64 << 10) * 16))
        let (checked, _) = try unpack(url, check: true)
        #expect(checked.bootLoader == info.bootLoader)
    }

    @Test func unpacksQCOW2XZAndTarXZ() throws {
        let disk = SyntheticImages.bootableDisk(size: 34 << 20, extra: [(30 << 20, Data(repeating: 0x5A, count: 4096))])
        for (name, bytes, format) in [
            ("disk.qcow2", SyntheticImages.qcow2(disk), DiskImageFormat.qcow2),
            ("disk.raw.xz", try SyntheticImages.xz(disk), .xz),
            ("disk.tar.xz", try SyntheticImages.xz(SyntheticImages.gnuSparseTar(name: "disk.raw", disk: disk)), .xz),
            (
                "one.tar.xz", try SyntheticImages.xz(SyntheticImages.gnuSparseTar(name: "image.img", disk: disk)), .xz
            ),
        ] {
            let (info, unpacked) = try unpack(try file(bytes, named: name))
            #expect(info.format == format, "\(name)")
            #expect(try Data(contentsOf: unpacked) == disk, "\(name)")
            #expect(info.bootLoader != nil, "\(name)")
        }
    }

    @Test func refusesAnArchiveWithoutOneDisk() throws {
        let disk = SyntheticImages.bootableDisk(size: 34 << 20)
        let two = SyntheticImages.gnuSparseTar(name: "a.img", disk: disk, others: [("readme", Data("x".utf8))])
        #expect(throws: DiskImageProblem.noDisk) { try unpack(try file(try SyntheticImages.xz(two))) }
        // disk.raw wins over any other file.
        let named = SyntheticImages.gnuSparseTar(name: "disk.raw", disk: disk, others: [("readme", Data("x".utf8))])
        #expect(try Data(contentsOf: try unpack(try file(try SyntheticImages.xz(named))).1) == disk)
    }

    @Test func refusesMoreThanTheLimitBeforeItWrites() throws {
        let disk = SyntheticImages.bootableDisk(size: 34 << 20, extra: [(20 << 20, Data(repeating: 1, count: 1 << 20))])
        let folder = try folder()
        let handle = try FileHandle(forReadingFrom: try file(SyntheticImages.qcow2(disk)))
        defer { try? handle.close() }
        #expect {
            try ImageUnpacker.unpack(
                handle, into: folder, options: ImageUnpacker.Options(format: nil, limit: 1 << 20, check: false),
                diskutil: ASIFImage.diskutil, stop: StopSignal())
        } throws: { error in
            if case ImageError.roomExceeded = error { true } else { false }
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: ImageUnpacker.diskName).path))
    }

    @Test func refusesADiskTheFirmwareCannotStart() throws {
        var disk = SyntheticImages.bootableDisk(size: 34 << 20)
        disk.replaceSubrange(0..<(1 << 20), with: Data(count: 1 << 20))
        #expect(throws: DiskImageProblem.noPartitionTable) { try unpack(try file(disk)) }
        #expect(throws: DiskImageProblem.gzip) { try unpack(try file(Data([0x1F, 0x8B]) + Data(count: 1 << 20))) }
    }

    // The catalog names its format; content detection is for disk images the person names.
    @Test func takesTheCatalogsFormat() throws {
        let disk = SyntheticImages.bootableDisk(size: 34 << 20)
        let tar = try SyntheticImages.xz(SyntheticImages.gnuSparseTar(name: "disk.raw", disk: disk))
        let (info, unpacked) = try unpack(try file(tar), format: .tarXZ(member: "disk.raw"))
        #expect(info.format == .xz)
        #expect(try Data(contentsOf: unpacked) == disk)
        #expect(throws: ImageError.memberMissing("other.raw")) {
            try unpack(try file(tar), format: .tarXZ(member: "other.raw"))
        }
    }

    // FreeBSD's RAW disk in xz, which the catalog names as such (ADR-0207).
    @Test func takesTheCatalogsRawInXZ() throws {
        let disk = SyntheticImages.bootableDisk(size: 34 << 20)
        let (info, unpacked) = try unpack(try file(try SyntheticImages.xz(disk)), format: .xz)
        #expect(info.format == .xz && info.virtualSize == UInt64(disk.count))
        #expect(try Data(contentsOf: unpacked) == disk)
        let folder = URL(filePath: "/tmp/staging", directoryHint: .isDirectory)
        let arguments = ImageUnpacker.arguments(
            folder: folder, options: ImageUnpacker.Options(format: .xz, limit: 42, check: false))
        #expect(arguments.suffix(2) == ["--format", "xz"])
        #expect(try ImageUnpacker.parse(Array(arguments.dropFirst())).1.format == .xz)
    }

    // MARK: - Files before the disk, what an xz stream holds, and the writer's bounds

    // macOS's tar writes a file's extended attributes as `._<name>` before it, and a README may come first too.
    @Test func findsTheDiskAfterOtherFiles() throws {
        let disk = SyntheticImages.bootableDisk(size: 34 << 20)
        for leading in [[("._disk.raw", Data(count: 219))], [("README", Data("x".utf8))]] {
            let archive = SyntheticImages.gnuSparseTar(name: "disk.raw", disk: disk, leading: leading)
            #expect(try Data(contentsOf: try unpack(try file(try SyntheticImages.xz(archive))).1) == disk)
        }
        let one = SyntheticImages.gnuSparseTar(
            name: "image.img", disk: disk, leading: [("._image.img", Data(count: 163))])
        #expect(try Data(contentsOf: try unpack(try file(try SyntheticImages.xz(one))).1) == disk)
        let small = SyntheticImages.gnuSparseTar(name: "notes.txt", disk: Data("x".utf8))
        #expect(throws: DiskImageProblem.rawSize(1)) { try unpack(try file(try SyntheticImages.xz(small))) }
    }

    @Test func namesWhatAnXZStreamHolds() throws {
        let disk = SyntheticImages.bootableDisk(size: 34 << 20)
        #expect(throws: DiskImageProblem.insideXZ("a qcow2 image")) {
            try unpack(try file(try SyntheticImages.xz(SyntheticImages.qcow2(disk))))
        }
        var vhd = disk
        vhd.replaceSubrange(vhd.count - 512..<vhd.count - 504, with: Data("conectix".utf8))
        #expect(throws: DiskImageProblem.insideXZ("a VHD disk image")) {
            try unpack(try file(try SyntheticImages.xz(vhd)))
        }
        #expect(
            DiskImageProblem.insideXZ("a qcow2 image").description
                == "It is a qcow2 image compressed with xz: decompress it with unxz first and use the file inside.")
    }

    // xz has no map of what the disk allocates, so the writer's limit is what stops it.
    @Test func stopsAnXZDiskAtTheLimit() throws {
        let disk = SyntheticImages.bootableDisk(
            size: 34 << 20, extra: [(8 << 20, Data((0..<(4 << 20)).map { UInt8(truncatingIfNeeded: $0 | 1) }))])
        let raw = try SyntheticImages.xz(disk)
        let tar = try SyntheticImages.xz(SyntheticImages.gnuSparseTar(name: "disk.raw", disk: disk))
        for bytes in [raw, tar] {
            let folder = try folder()
            let handle = try FileHandle(forReadingFrom: try file(bytes))
            defer { try? handle.close() }
            #expect {
                try ImageUnpacker.unpack(
                    handle, into: folder, options: ImageUnpacker.Options(format: nil, limit: 1 << 20, check: false),
                    diskutil: ASIFImage.diskutil, stop: StopSignal())
            } throws: { error in
                // It stops at the first block past the limit.
                if case ImageError.roomExceeded(let needed, 1 << 20) = error {
                    needed <= (1 << 20) + UInt64(SparseFileWriter.blockSize)
                } else {
                    false
                }
            }
        }
    }

    @Test func theWriterRefusesADiskPastTheLargest() throws {
        let writer = try SparseFileWriter(creating: root.appending(path: "large.img"))
        #expect(throws: ImageError.unsupportedImage(.tooLarge(SparseFileWriter.largestDisk + 1))) {
            try writer.write(Data([1]), at: SparseFileWriter.largestDisk)
        }
        #expect(throws: ImageError.unsupportedImage(.tooLarge(SparseFileWriter.largestDisk + 512))) {
            try writer.finish(size: SparseFileWriter.largestDisk + 512)
        }
    }

    // A volume that fills as the writer sets the disk's size, which ExFAT allocates, is a full volume as a full write
    // is, so the error must report lack of space rather than unreadable files (ADR-0104).
    @Test func theWriterTellsAVolumeThatFillsAsItFinishes() async throws {
        try await AttachedVolume.attach(in: root, size: "32m", fileSystem: .exFAT) { volume in
            let writer = try SparseFileWriter(creating: volume.mountPoint.appending(path: "disk.img"))
            try writer.write(Data(repeating: 1, count: SparseFileWriter.blockSize), at: 0)
            #expect(throws: VolumeFilled(volume: AttachedVolume.name)) { try writer.finish(size: 64 << 20) }
        }
    }

    // No real volume fills on demand at a hole or a flush, so the calls fail here: for room, the writer's last holes
    // and flush and those of an ASIF conversion's copy are a full volume too.
    @Test(arguments: [ENOSPC, EDQUOT])
    func theWriterTellsAVolumeThatFillsAtAHoleOrAFlush(code: Int32) throws {
        var holes = SparseFileWriter.Calls.system
        holes.punchHole = { _, _, _ in code }
        var flushes = SparseFileWriter.Calls.system
        flushes.fullSynchronize = { _ in code }
        for calls in [holes, flushes] {
            let url = root.appending(path: "disk-\(UUID().uuidString).img")
            let writer = try SparseFileWriter(creating: url, calls: calls)
            try writer.write(Data(repeating: 1, count: SparseFileWriter.blockSize), at: 0)
            #expect(throws: OutOfSpace.filled(writing: url)) { try writer.finish(size: 1 << 20) }
            let converted = try file(Data(count: SparseFileWriter.blockSize) + Data(repeating: 1, count: 4096))
            #expect(throws: OutOfSpace.filled(writing: converted)) {
                try SparseFileWriter.sparsify(converted, calls: calls)
            }
        }
    }

    @Test func theWriterTellsOtherFailuresAtAHoleOrAFlush() throws {
        var holes = SparseFileWriter.Calls.system
        holes.punchHole = { _, _, _ in EIO }
        var flushes = SparseFileWriter.Calls.system
        flushes.fullSynchronize = { _ in EIO }
        for (calls, reason) in [(holes, "cannot punch a hole: Input/output error"), (flushes, "Input/output error")] {
            let url = root.appending(path: "disk-\(UUID().uuidString).img")
            let writer = try SparseFileWriter(creating: url, calls: calls)
            try writer.write(Data(repeating: 1, count: SparseFileWriter.blockSize), at: 0)
            #expect(throws: ImageError.writeFailed(url.path, reason)) { try writer.finish(size: 1 << 20) }
        }
    }

    // A file a client handed over, on a volume that refuses F_FULLFSYNC, is flushed with fsync, whose failure is told
    // as F_FULLFSYNC's would be; F_FULLFSYNC's other failures, and any on the library's own files, are not retried.
    @Test(arguments: [ENOTSUP, EINVAL, ENOTTY])
    func aHandedFileFallsBackToFsync(refusal: Int32) throws {
        let url = try file(Data([1]))
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let descriptor = handle.fileDescriptor
        func flush(owned: Bool = false, fullSynchronize: Int32? = nil, fsync: Int32) throws {
            var calls = SparseFileWriter.Calls.system
            calls.fullSynchronize = { _ in fullSynchronize ?? refusal }
            calls.synchronize = { _ in fsync }
            try SparseFileWriter.synchronize(descriptor, path: url.path, owned: owned, calls: calls)
        }
        try flush(fsync: 0)
        #expect(throws: OutOfSpace.filled(writing: url)) { try flush(fsync: ENOSPC) }
        #expect(throws: OutOfSpace.filled(writing: url)) { try flush(fsync: EDQUOT) }
        #expect(throws: ImageError.writeFailed(url.path, "Input/output error")) { try flush(fsync: EIO) }
        #expect(throws: ImageError.writeFailed(url.path, String(cString: strerror(refusal)))) {
            try flush(owned: true, fsync: 0)
        }
        #expect(throws: ImageError.writeFailed(url.path, "Input/output error")) {
            try flush(fullSynchronize: EIO, fsync: 0)
        }
    }

    // MARK: - The parent and the child as osmatesd runs them (ADR-0090)

    // The child's pipes are read while it runs, so that a long answer does not block it.
    @Test func readsALongAnswerWhileTheChildRuns() async throws {
        let refused = String(
            decoding: try JSONEncoder().encode(ImageUnpacker.Outcome.refused(.x86Only)), as: UTF8.self)
        let script = root.appending(path: "long-\(UUID().uuidString).sh")
        try Data(
            "#!/bin/sh\nyes x | head -c 300000 >&2\nyes | head -c 300000\nprintf '%s\\n' '\(refused)'\nexit 1\n".utf8
        ).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        await #expect(throws: ImageError.unsupportedImage(.x86Only)) {
            _ = try await runParent(script, folder: try folder())
        }
    }

    // A cancel that comes before the child runs ends it as soon as it runs, long before its 30 s sleep.
    @Test func aCancelBeforeTheChildRunsEndsIt() async throws {
        let script = try stub(sleeps: true)
        let folder = try folder()
        let input = try file(Data(count: 512))
        let started = ContinuousClock.now
        let run = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Self.runParent(script, folder: folder, input: input)
        }
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    // The unpacker child itself, as osmatesd runs it.
    var probe: URL {
        Bundle(for: ImageUnpackerTests.self).bundleURL.deletingLastPathComponent()
            .appending(path: "OSMatesUnpackerProbe")
    }

    // A script that runs the probe with `diskutil` as its diskutil.
    func child(diskutil: URL? = nil) throws -> URL {
        let script = root.appending(path: "child-\(UUID().uuidString).sh")
        let tool = diskutil.map { "--diskutil '\($0.path)' " } ?? ""
        try Data("#!/bin/sh\nexec '\(probe.path)' \(tool)\"$@\"\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    // A stub that writes its process identifier to `pids` and sleeps.
    func sleeper() throws -> (URL, URL) {
        let pids = root.appending(path: "pids-\(UUID().uuidString)")
        let script = root.appending(path: "sleeper-\(UUID().uuidString).sh")
        try Data("#!/bin/sh\necho $$ >> '\(pids.path)'\nexec /bin/sleep 30\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (script, pids)
    }

    // Every process `pids` names is gone.
    func expectEnded(_ pids: URL) async throws {
        try await eventually(every: .milliseconds(50)) {
            FileManager.default.fileExists(atPath: pids.path)
        }
        let listed = try String(contentsOf: pids, encoding: .utf8).split(separator: "\n").compactMap { Int32($0) }
        #expect(!listed.isEmpty)
        for pid in listed {
            try await eventually(every: .milliseconds(50)) { kill(pid, 0) != 0 }
            #expect(kill(pid, 0) != 0, "process \(pid) still runs")
        }
    }

    @Test func theChildAnswersWithItsLineAndStatus() async throws {
        #expect(FileManager.default.isExecutableFile(atPath: probe.path), "\(probe.path)")
        let disk = SyntheticImages.bootableDisk(size: 34 << 20, extra: [(20 << 20, Data(repeating: 0xCD, count: 8192))])
        for (name, bytes, format) in [
            ("disk.raw", disk, DiskImageFormat.raw), ("disk.qcow2", SyntheticImages.qcow2(disk), .qcow2),
        ] {
            let folder = try folder()
            let info = try await Self.runParent(try child(), folder: folder, input: try file(bytes, named: name))
            #expect(info.format == format && info.virtualSize == UInt64(disk.count) && info.bootLoader != nil)
            #expect(try Data(contentsOf: folder.appending(path: ImageUnpacker.diskName)) == disk, "\(name)")
        }
        var blank = disk
        blank.replaceSubrange(0..<(1 << 20), with: Data(count: 1 << 20))
        let folder = try folder()
        await #expect(throws: ImageError.unsupportedImage(.noPartitionTable)) {
            _ = try await Self.runParent(try child(), folder: folder, input: try file(blank))
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    // An ASIF's table can name one block many times, so its RAW may take far more than its file (ADR-0090 point 6).
    @Test func aConversionPastTheRoomLeftEndsWhileItWrites() async throws {
        let pids = root.appending(path: "pids")
        let diskutil = root.appending(path: "diskutil.sh")
        try Data(
            """
            #!/bin/sh
            echo $$ >> '\(pids.path)'
            for disk; do :; done
            /bin/dd if=/dev/urandom of="$disk" bs=1048576 count=8 2>/dev/null
            exec /bin/sleep 5

            """.utf8
        ).write(to: diskutil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: diskutil.path)
        let folder = try folder()
        let source = try FileHandle(forReadingFrom: file(Data("shdw".utf8) + Data(repeating: 1, count: (1 << 20) - 4)))
        defer { try? source.close() }
        let limit: UInt64 = 4 << 20

        #expect {
            try ASIFImage.convert(
                from: ImageInput(source), copy: folder.appending(path: "source.asif"),
                to: folder.appending(path: "disk.img"), diskutil: diskutil, limit: limit, stop: nil)
        } throws: { error in
            if case ImageError.roomExceeded(let needed, limit) = error { needed > limit } else { false }
        }

        try await expectEnded(pids)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "source.asif").path))
    }

    // osmatesd's cancel sends the child SIGTERM, which ends the diskutil it runs and the child.
    @Test func aCancelEndsTheChildAndItsDiskutil() async throws {
        let (diskutil, pids) = try sleeper()
        let folder = try folder()
        let asif = try file(Data("shdw".utf8) + Data(count: (1 << 20) - 4), named: "image.asif")
        let script = try child(diskutil: diskutil)
        let run = Task { try await Self.runParent(script, folder: folder, input: asif) }
        try await eventually(timeout: .seconds(10), every: .milliseconds(50)) {
            FileManager.default.fileExists(atPath: pids.path)
        }
        #expect(FileManager.default.fileExists(atPath: pids.path), "the child ran diskutil")
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        try await expectEnded(pids)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}
