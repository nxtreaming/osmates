import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing
import Virtualization

@testable import OSMatesImages

// osmatesd's children start through posix_spawn with only their pipes and the handed descriptors, from 3 on, moved
// clear of those numbers first (ADR-0117).
@Suite(.timeLimit(.minutes(1))) struct ImageChildTests {
    var probe: URL {
        Bundle(for: ProbeLocator.self).bundleURL.deletingLastPathComponent().appending(path: "OSMatesUnpackerProbe")
    }

    func files(_ count: Int) throws -> [FileHandle] {
        try (0..<count).map { index in
            let url = FileManager.default.temporaryDirectory.appending(path: "osmates-child-\(UUID().uuidString)")
            try Data("file\(index)".utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            return try FileHandle(forReadingFrom: url)
        }
    }

    @Test func theChildHoldsOnlyItsStreamsAndTheHandedFiles() async throws {
        let handed = try files(3)
        let ran = try await ImageChild.run(
            probe, arguments: ["--list-descriptors"], descriptors: handed.map(\.fileDescriptor), name: "the probe")
        let line = String(decoding: try #require(ran.line), as: UTF8.self)
        let parts = line.split(separator: ";", omittingEmptySubsequences: false)
        #expect(parts[0] == "0,1,2,3,4,5")
        #expect(parts[1] == "3=file0,4=file1,5=file2")
    }

    // Forty files take the test process's low descriptors, many of them among 3 to 42, and are handed in reverse:
    // each reaches the child in its own place, not in another's.
    @Test func descriptorsWhoseNumbersOverlapTheTargetsArriveIntact() async throws {
        let handed = try files(40)
        #expect(handed.contains { (3..<43).contains($0.fileDescriptor) })
        let ran = try await ImageChild.run(
            probe, arguments: ["--list-descriptors"], descriptors: handed.reversed().map(\.fileDescriptor),
            name: "the probe")
        let line = String(decoding: try #require(ran.line), as: UTF8.self)
        let expected = (0..<40).map { "\(3 + $0)=file\(39 - $0)" }.joined(separator: ",")
        #expect(line.split(separator: ";").last.map(String.init) == expected)
    }

    @Test func aCancelEndsTheChild() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "osmates-child-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let started = ContinuousClock.now
        let run = Task {
            try await ImageChild.run(
                URL(filePath: "/bin/sh"), arguments: ["-c", "touch \"$0\"; exec /bin/sleep 30", marker.path],
                descriptors: [], name: "sleep")
        }
        try await eventually { FileManager.default.fileExists(atPath: marker.path) }
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    // The child ends without reading its input: the write fails with EPIPE, and no SIGPIPE ends this process.
    @Test func aChildThatReadsNoInputLeavesItsParentRunning() async throws {
        let ran = try await ImageChild.run(
            URL(filePath: "/usr/bin/true"), arguments: [], stdin: Data(count: 4 << 20), name: "true")
        #expect(ran.ending == "ended with status 0")
    }

    @Test func aChildThatCannotStartIsNamed() async throws {
        await #expect(throws: ImageError.childFailed("the probe", String(cString: strerror(ENOENT)))) {
            try await ImageChild.run(URL(filePath: "/nonexistent/osmatesd"), arguments: [], name: "the probe")
        }
    }
}

// A parent that ignores SIGTERM and blocks it on the spawning thread hands neither to its child (ADR-0117). The
// disposition is the whole process's, so the parent is an exit test's process of its own, not the one the other tests
// spawn children from.
@Suite(.timeLimit(.minutes(1))) struct ImageChildSignalTests {
    @Test func aChildOfAParentThatIgnoresAndBlocksSIGTERMEndsAtTheFirstSignal() async {
        await #expect(processExitsWith: .success) {
            signal(SIGTERM, SIG_IGN)
            let spawned = try await withCheckedThrowingContinuation { continuation in
                Thread {
                    var blocked = sigset_t()
                    sigemptyset(&blocked)
                    sigaddset(&blocked, SIGTERM)
                    pthread_sigmask(SIG_BLOCK, &blocked, nil)
                    continuation.resume(
                        with: Result {
                            try ImageChild.spawn(
                                URL(filePath: "/bin/sleep"), arguments: ["30"], input: nil, writesInput: false,
                                descriptors: [], name: "sleep")
                        })
                }.start()
            }
            let waiter = ExitWaiter(pid: spawned.pid)
            waiter.terminate(after: ImageChild.termination)
            let status = await waiter.wait()
            #expect(status.signal == SIGTERM)
            exit(status.signal == SIGTERM ? EXIT_SUCCESS : EXIT_FAILURE)
        }
    }
}

// The import child as osmatesd runs it: the manifest, the descriptors and its one line (ADR-0117).
@Suite(.timeLimit(.minutes(1))) struct ImportChildTests {
    var reader: MachineImportReader {
        MachineImportReader(
            executable: Bundle(for: ProbeLocator.self).bundleURL.deletingLastPathComponent()
                .appending(path: "OSMatesUnpackerProbe"))
    }

    func machine() throws -> ImportTestFolder {
        let folder = try ImportTestFolder()
        try folder.write("Windows 11.vmx", ImportFixtures.vmx())
        try folder.write(
            "Windows 11.vmdk", ImportFixtures.sparseVMDK(SyntheticDisk.windowsDisk(), name: "Windows 11.vmdk"))
        return folder
    }

    @Test func surveysThroughTheChild() async throws {
        let folder = try machine()
        let survey = try await reader.survey(folder.source())
        #expect(survey.disk.file == "Windows 11.vmdk" && survey.systemUUID != nil && survey.layout == .vmx)
    }

    @Test func convertsThroughTheChild() async throws {
        let folder = try machine()
        let output = folder.root.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let source = try folder.source()
        let survey = try await reader.convert(source, into: output, limit: 1 << 30, options: ImportConversion()) { _ in
        }
        // The disk is the machine's smallest, 4 GiB, and holds only the source's data.
        let file = try FileHandle(forReadingFrom: output.appending(path: "disk.img"))
        defer { try? file.close() }
        let windows = SyntheticDisk.windowsDisk()
        #expect(try file.read(upToCount: windows.count) == windows)
        #expect(try file.seekToEnd() == max(survey.disk.virtualSize ?? 0, MachineConfiguration.minimumDiskSize))
    }

    @Test func aRefusalComesBackWithNamesOnlyFromTheEntries() async throws {
        let folder = try ImportTestFolder()
        try folder.write("a.vmdk", ImportFixtures.sparseVMDK(SyntheticDisk.windowsDisk(), name: "a.vmdk"))
        try folder.write("b.vmdk", ImportFixtures.sparseVMDK(SyntheticDisk.windowsDisk(), name: "b.vmdk"))
        await #expect(throws: ImportProblem.severalSystemDisks) { try await reader.survey(folder.source()) }
        let manifest = MachineImportReader.Manifest(folder: nil, chosen: nil, entries: ["a.vmdk"], files: ["a.vmdk"])
        let checked = try MachineImportReader.checked(.refused(.stillOpen(file: "/etc/passwd")), sent: manifest)
        #expect(checked == .refused(.stillOpen(file: "a file")))
    }

    // A survey may name only entries sent, and the child cannot claim what only osmatesd decides.
    @Test func theParentRefusesNamesAndProblemsTheChildCannotGive() throws {
        let folder = try machine()
        let found = try folder.survey().survey
        let manifest = MachineImportReader.Manifest(
            folder: folder.root.path, chosen: nil, entries: folder.entries, files: folder.entries)
        #expect(try MachineImportReader.checked(.surveyed(found), sent: manifest) == .surveyed(found))
        var unknownDisk = found
        unknownDisk.disk.file = "../elsewhere.vmdk"
        var unknownOther = found
        unknownOther.leftBehind.append(.otherDisks(["/etc/hosts"]))
        var otherSource = found
        otherSource.sourceName = "Another Machine"
        var foreignOtherDisk = found
        foreignOtherDisk.otherDisks = [found.disk]
        foreignOtherDisk.otherDisks[0].file = "/etc/hosts"
        for survey in [unknownDisk, unknownOther, otherSource, foreignOtherDisk] {
            #expect(throws: ImportProblem.malformed(.survey)) {
                try MachineImportReader.checked(.surveyed(survey), sent: manifest)
            }
            #expect(throws: ImportProblem.malformed(.survey)) {
                try MachineImportReader.checked(.converted(survey, written: 1), sent: manifest)
            }
        }
        for problem in [ImportProblem.identityInUse(machine: "mine"), .librarySource] {
            #expect(try MachineImportReader.checked(.refused(problem), sent: manifest) == .refused(.malformed(.survey)))
        }
    }

    @Test func aFileThatGrewOrWasTouchedSinceItsStampIsNamed() throws {
        let folder = try machine()
        let source = try folder.source()
        let disk = folder.root.appending(path: "Windows 11.vmdk")
        let before = try MachineImportReader.stamps(source)
        try MachineImportReader.unchanged(source, since: before)

        let handle = try FileHandle(forWritingTo: disk)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        #expect(throws: ImportProblem.changedWhileRead(file: "Windows 11.vmdk")) {
            try MachineImportReader.unchanged(source, since: before)
        }

        let grown = try MachineImportReader.stamps(source)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: disk.path)
        #expect(throws: ImportProblem.changedWhileRead(file: "Windows 11.vmdk")) {
            try MachineImportReader.unchanged(source, since: grown)
        }
    }
}

// Linux and macOS machines, their other disks and ASIF through the child (ADR-0147).
extension ImportChildTests {
    func output(_ folder: ImportTestFolder) throws -> URL {
        let output = folder.root.appending(path: "out", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        return output
    }

    @Test func convertsALinuxQCOW2Bundle() async throws {
        let folder = try ImportTestFolder()
        let linux = SyntheticDisk.linuxDisk()
        try folder.write(
            "config.plist",
            ImportFixtures.machinePlist(
                name: "Debian", drives: [.init("disk.qcow2", interface: "VirtIO")], macAddress: "52:54:00:12:34:56"))
        try folder.write("Data/disk.qcow2", SyntheticImages.qcow2(linux))
        let output = try output(folder)

        let survey = try await reader.convert(
            try folder.source(), into: output, limit: 1 << 30, options: ImportConversion()
        ) { _ in }

        #expect(survey.system == .linux && survey.macAddress == MACAddress("52:54:00:12:34:56"))
        let file = try FileHandle(forReadingFrom: output.appending(path: "disk.img"))
        defer { try? file.close() }
        #expect(try file.read(upToCount: linux.count) == linux)
    }

    @Test func writesOtherDisksInOrder() async throws {
        let folder = try ImportTestFolder()
        try folder.write(
            "Debian.vmx",
            ImportFixtures.vmx(disks: [.init("nvme0:0", "Debian.vmdk"), .init("nvme0:1", "data.vmdk")], tpm: false))
        try folder.write("Debian.vmdk", ImportFixtures.sparseVMDK(SyntheticDisk.linuxDisk(), name: "Debian.vmdk"))
        let data = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 * 7 + 1) })
        try folder.write("data.vmdk", ImportFixtures.sparseVMDK(data, name: "data.vmdk"))
        let output = try output(folder)

        let survey = try await reader.convert(
            try folder.source(), into: output, limit: 1 << 30, options: ImportConversion()
        ) { _ in }

        #expect(survey.otherDisks.map(\.file) == ["data.vmdk"])
        #expect(try Data(contentsOf: output.appending(path: "disk-2.img")) == data)
        let left = try ImportTestFolder()
        try left.write(
            "Debian.vmx",
            ImportFixtures.vmx(disks: [.init("nvme0:0", "Debian.vmdk"), .init("nvme0:1", "data.vmdk")], tpm: false))
        try left.write("Debian.vmdk", ImportFixtures.sparseVMDK(SyntheticDisk.linuxDisk(), name: "Debian.vmdk"))
        try left.write("data.vmdk", ImportFixtures.sparseVMDK(data, name: "data.vmdk"))
        let without = try self.output(left)
        _ = try await reader.convert(
            try left.source(), into: without, limit: 1 << 30, options: ImportConversion(otherDisks: false)
        ) { _ in }
        #expect(!FileManager.default.fileExists(atPath: without.appending(path: "disk-2.img").path))
    }

    // A model this Mac runs, from a macOS machine of the library, and an identifier the framework makes.
    static let hardwareModel: Data? = {
        let machines = URL.applicationSupportDirectory.appending(path: "OSMates/Machines", directoryHint: .isDirectory)
        let bundles =
            (try? FileManager.default.contentsOfDirectory(at: machines, includingPropertiesForKeys: nil)) ?? []
        return bundles.lazy.compactMap { try? Data(contentsOf: $0.appending(path: "hardware-model.bin")) }.first {
            VZMacHardwareModel(dataRepresentation: $0)?.isSupported == true
        }
    }()

    @Test(.enabled(if: hardwareModel != nil, "a macOS machine in this Mac's library gives a hardware model"))
    func writesTheMacFilesBesideTheDisk() async throws {
        let folder = try ImportTestFolder()
        let identifier = VZMacMachineIdentifier().dataRepresentation
        try folder.write("HardwareModel", try #require(Self.hardwareModel))
        try folder.write("MachineIdentifier", identifier)
        try folder.write("AuxiliaryStorage", Data(repeating: 0xA1, count: 1 << 20))
        try folder.write("Disk.img", SyntheticDisk.macOSDisk())
        let output = try output(folder)

        let survey = try await reader.convert(
            try folder.source(), into: output, limit: 1 << 30, options: ImportConversion()
        ) { _ in }

        let bundle = MachineBundle(url: output)
        #expect(survey.system == .macOS && survey.platformDigest?.count == 64)
        #expect(try Data(contentsOf: bundle.machineIdentifier) == identifier)
        #expect(try Data(contentsOf: bundle.hardwareModel) == Self.hardwareModel)
        #expect(try Data(contentsOf: bundle.auxiliaryStorage) == Data(repeating: 0xA1, count: 1 << 20))
        let fresh = try ImportTestFolder()
        try fresh.write("HardwareModel", try #require(Self.hardwareModel))
        try fresh.write("MachineIdentifier", identifier)
        try fresh.write("AuxiliaryStorage", Data(repeating: 0xA1, count: 1 << 20))
        try fresh.write("Disk.img", SyntheticDisk.macOSDisk())
        let renewed = try self.output(fresh)
        _ = try await reader.convert(
            try fresh.source(), into: renewed, limit: 1 << 30, options: ImportConversion(macIdentifier: false)
        ) { _ in }
        #expect(!FileManager.default.fileExists(atPath: MachineBundle(url: renewed).machineIdentifier.path))
    }

    // An ESP diskutil keeps, as ASIFImageTests builds it, with or without the arm64 loader.
    func asif(in folder: ImportTestFolder, loader: Bool) async throws -> URL {
        let esp = SyntheticDisk.fat(
            sectors: 8 << 11, kind: .fat12,
            files: (loader ? [SyntheticDisk.arm64Loader] : [])
                + [SyntheticDisk.File("EFI/BOOT/extra.bin", Data(repeating: 0x77, count: 1 << 20))]
        ).bytes
        let disk = SyntheticDisk.gpt(
            size: 64 << 20,
            partitions: [SyntheticDisk.Partition(type: PartitionType.efiSystem, start: 2048, volume: esp)])
        let raw = folder.root.appending(path: "source.raw")
        try SyntheticImages.writeSparse(disk, to: raw)
        try FileManager.default.createDirectory(
            at: folder.root.appending(path: "Data", directoryHint: .isDirectory), withIntermediateDirectories: true)
        let asif = folder.root.appending(path: "Data/disk.asif")
        let tool = try await HostTool.run(
            ASIFImage.diskutil.path, ["image", "create", "from", "--format", "ASIF", raw.path, asif.path])
        try #require(tool.status == 0)
        try FileManager.default.removeItem(at: raw)
        return asif
    }

    @Test func convertsAnASIFThroughDiskutilAndChecksItsSystem() async throws {
        await DiskUtility.turns.take()
        defer { DiskUtility.turns.pass() }
        let folder = try ImportTestFolder()
        try folder.write("config.plist", ImportFixtures.applePlist(system: "Linux", drives: [.init("disk.asif")]))
        _ = try await asif(in: folder, loader: true)
        let output = try output(folder)
        let surveyed = try await reader.survey(try folder.source())
        #expect(surveyed.disk.format == .asif && surveyed.disk.virtualSize == nil && surveyed.boot == nil)

        let survey = try await reader.convert(
            try folder.source(), into: output, limit: 1 << 30, options: ImportConversion()
        ) { _ in }

        #expect(survey.disk.virtualSize == 64 << 20)
        guard case .linux(let boot)? = survey.boot else {
            Issue.record("no Linux boot")
            return
        }
        #expect(boot.firstLBA == 2048)
        #expect(!FileManager.default.fileExists(atPath: output.appending(path: ".source.asif").path))
        var status = stat()
        #expect(stat(output.appending(path: "disk.img").path, &status) == 0)
        #expect(UInt64(status.st_size) == MachineConfiguration.minimumDiskSize, "the machine's smallest disk")
    }

    // A RAW disk's writer stops at the limit as it goes; the ASIF disk beside it, its copy and its RAW, is checked
    // before anything is written.
    @Test func theASIFDiskOfAMixedSetIsCheckedUpFront() async throws {
        await DiskUtility.turns.take()
        defer { DiskUtility.turns.pass() }
        let folder = try ImportTestFolder()
        try folder.write(
            "config.plist",
            ImportFixtures.applePlist(system: "Linux", drives: [.init("disk.img"), .init("disk.asif")]))
        try folder.write("Data/disk.img", SyntheticDisk.linuxDisk())
        let asif = try await asif(in: folder, loader: true)
        let size = UInt64(try #require(try asif.resourceValues(forKeys: [.fileSizeKey]).fileSize))
        let output = try output(folder)

        await #expect(throws: ImportRoomExceeded(needed: size * 2, available: 1 << 20)) {
            _ = try await reader.convert(
                try folder.source(), into: output, limit: 1 << 20, options: ImportConversion()
            ) { _ in }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
    }

    @Test func aConvertedASIFThatStartsNothingIsRefusedAndLeavesNoFile() async throws {
        await DiskUtility.turns.take()
        defer { DiskUtility.turns.pass() }
        let folder = try ImportTestFolder()
        try folder.write("config.plist", ImportFixtures.applePlist(system: "Linux", drives: [.init("disk.asif")]))
        _ = try await asif(in: folder, loader: false)
        let output = try output(folder)

        await #expect(throws: ImportProblem.nothingStarts(file: "Data/disk.asif")) {
            _ = try await reader.convert(
                try folder.source(), into: output, limit: 1 << 30, options: ImportConversion()
            ) { _ in }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
    }
}

final class ProbeLocator {}
