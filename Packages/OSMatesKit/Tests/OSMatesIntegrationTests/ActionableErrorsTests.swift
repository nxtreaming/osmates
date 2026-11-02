import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import OSMatesTesting
import Testing

// ADR-0104 on the signed build: a wrong installation file is refused with what to get, before its copy when the read of
// ADR-0115 shows it and after it otherwise, a copy that fills its volume says so, and a third macOS machine waits for
// one of the two that run. Synthetic files only, made with hdiutil in the test's own folder; nothing is downloaded.
extension IntegrationTests.Library {
    static let downloadPage = "https://www.microsoft.com/software-download/windows11arm64"

    func mediaFolder(in environment: IntegrationEnvironment) throws -> URL {
        let folder = environment.workDirectory.appending(
            path: "wrong-media-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // A UDF and ISO 9660 disc of `layout`'s files, as Microsoft's media is made.
    func disc(_ layout: [String: Data], named name: String, in folder: URL, environment: IntegrationEnvironment)
        throws -> URL
    {
        let root = folder.appending(path: "\(name)-root", directoryHint: .isDirectory)
        for (path, data) in layout {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let iso = folder.appending(path: name)
        try environment.run(
            URL(filePath: "/usr/bin/hdiutil"), "makehybrid", "-quiet", "-udf", "-iso", "-o", iso.path, root.path)
        return iso
    }

    // Setup's boot files and an Arm64 install.wim, which the read before the copy takes, but not the boot image an Arm64
    // PC's firmware boots from.
    static let setupWithoutItsBootImage: [String: Data] = [
        "bootmgr.efi": Data(repeating: 1, count: 4096), "efi/boot/bootaa64.efi": Data(repeating: 2, count: 4096),
        "boot/bcd": Data(repeating: 3, count: 4096), "sources/boot.wim": Data(repeating: 4, count: 4096),
        "sources/install.wim": Data(WindowsMediaSamples.wim()),
    ]

    func create(_ name: String, from iso: URL, in environment: IntegrationEnvironment, resuming: Bool = false)
        throws -> IntegrationEnvironment.Finished
    {
        let arguments =
            resuming
            ? ["vm", "create", name, "--resume", "--iso", iso.path]
            : ["vm", "create", name, "--image", "windows", "--iso", iso.path, "--user", "osmates", "--password-stdin"]
        return try IntegrationEnvironment.finished(
            environment.cli, arguments, input: resuming ? nil : "Wrong-media-1\n", timeout: .seconds(300))
    }

    func expectRefused(
        _ ended: IntegrationEnvironment.Finished, _ name: String, file: URL, in environment: IntegrationEnvironment,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        #expect(ended.status == 65, "\(ended.status): \(ended.errors)", sourceLocation: sourceLocation)
        #expect(ended.errors.contains(file.lastPathComponent), "\(ended.errors)", sourceLocation: sourceLocation)
        #expect(
            ended.errors.contains("To download Windows 11 for Arm from Microsoft: \(Self.downloadPage)"),
            "\(ended.errors)", sourceLocation: sourceLocation)
        #expect(
            ended.errors.contains(
                "To resume creating \(name) with an ISO image: osmates vm create \(name) --resume --iso <file>"),
            "\(ended.errors)", sourceLocation: sourceLocation)
        let status = try #require(try creation(name, in: environment), sourceLocation: sourceLocation)
        #expect(
            status.creation.needsInstallationFile && !status.creation.mediaStaged, sourceLocation: sourceLocation)
        #expect(status.creation.failure?.code == "installationMediaRefused", sourceLocation: sourceLocation)
        #expect(environment.workers(of: status.id).isEmpty, "no worker ran", sourceLocation: sourceLocation)
    }

    // A UDF without Setup's boot image exits 65 after its copy, and the creation waits for another file. A resume with
    // a file that has no UDF volume is refused before its copy, and the creation goes on waiting. A resume with another
    // disc the read takes copies that disc, whose staged copy lacks the boot image in turn.
    @Test(.timeLimit(.minutes(10)))
    func refusesWrongWindowsMedia() async throws {
        let environment = try #require(environment)
        let folder = try mediaFolder(in: environment)
        defer { try? FileManager.default.removeItem(at: folder) }
        let zeros = folder.appending(path: "win.iso")
        try Data(count: 4 << 20).write(to: zeros)
        let noBootImage = try disc(
            Self.setupWithoutItsBootImage, named: "Win11_noboot.iso", in: folder,
            environment: environment)
        let another = folder.appending(path: "Win11_again.iso")
        try FileManager.default.copyItem(at: noBootImage, to: another)
        let name = "it-wrong-\(UUID().uuidString.prefix(5).lowercased())"
        defer { environment.remove(name) }

        let created = try create(name, from: noBootImage, in: environment)
        try expectRefused(created, name, file: noBootImage, in: environment)
        #expect(created.errors.contains("efi/microsoft/boot/efisys_noprompt.bin"), "\(created.errors)")

        let resumed = try create(name, from: zeros, in: environment, resuming: true)
        try expectRefused(resumed, name, file: zeros, in: environment)
        #expect(resumed.errors.contains("no UDF volume"), "\(resumed.errors)")
        // The record names a file only once its read passed, so the refused one left it as it was.
        let waiting = try #require(try creation(name, in: environment))
        #expect(waiting.creation.installationFile?.name == noBootImage.lastPathComponent, "win.iso was copied")
        #expect(waiting.creation.failure?.problem.description.contains("no UDF volume") == true)

        // Only the staged copy is read for the boot image: without the copy, staging fails for missing media instead.
        let again = try create(name, from: another, in: environment, resuming: true)
        try expectRefused(again, name, file: another, in: environment)
        #expect(again.errors.contains("efi/microsoft/boot/efisys_noprompt.bin"), "\(again.errors)")
        #expect(try creation(name, in: environment)?.creation.installationFile?.name == another.lastPathComponent)

        try environment.run(environment.cli, "vm", "delete", name)
        #expect(try creation(name, in: environment) == nil)
    }

    // An ISO laid out as Microsoft's x64 media: its boot image is a FAT12 floppy with only \EFI\BOOT\BOOTX64.EFI,
    // which Arm64 firmware does not boot, so Setup does not start; the firmware alone runs, in one engine worker. Its
    // install.wim stays Arm64's, since the read before the copy refuses an x64 one.
    @Test(.timeLimit(.minutes(10)))
    func refusesX64WindowsMedia() async throws {
        let environment = try #require(environment)
        let folder = try mediaFolder(in: environment)
        defer { try? FileManager.default.removeItem(at: folder) }
        var layout = Self.setupWithoutItsBootImage
        layout["efi/boot/bootaa64.efi"] = nil
        layout["efi/boot/bootx64.efi"] = Data(repeating: 5, count: 4096)
        layout["efi/microsoft/boot/efisys_noprompt.bin"] = try x64BootImage(in: folder, environment: environment)
        let iso = try disc(layout, named: "Win11_x64.iso", in: folder, environment: environment)
        let name = "it-x64-\(UUID().uuidString.prefix(5).lowercased())"
        defer { environment.remove(name) }

        let ended = try create(name, from: iso, in: environment)

        try expectRefused(ended, name, file: iso, in: environment)
        #expect(ended.errors.contains("The firmware could not start Windows Setup"), "\(ended.errors)")
        #expect(ended.took < .seconds(90 + 60), "\(ended.took)")
        try environment.run(environment.cli, "vm", "delete", name)
    }

    // A 1.44 MB FAT12 image holding EFI/BOOT/BOOTX64.EFI, as raw sectors. `create` without a source makes a UDRW
    // image, and takes -format only with -srcfolder or -srcdevice.
    func x64BootImage(in folder: URL, environment: IntegrationEnvironment) throws -> Data {
        let hdiutil = URL(filePath: "/usr/bin/hdiutil")
        let image = folder.appending(path: "efisys.dmg")
        try environment.run(
            hdiutil, "create", "-quiet", "-size", "1440k", "-fs", "MS-DOS FAT12", "-layout", "NONE", "-volname",
            "EFISECTOR", image.path)
        let mount = folder.appending(path: "efisys", directoryHint: .isDirectory)
        try environment.run(hdiutil, "attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path)
        let boot = mount.appending(path: "EFI/BOOT", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: boot, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 2048).write(to: boot.appending(path: "BOOTX64.EFI"))
        try environment.run(hdiutil, "detach", "-quiet", mount.path)
        let raw = folder.appending(path: "efisys.cdr")
        try environment.run(hdiutil, "convert", "-quiet", image.path, "-format", "UDTO", "-o", raw.path)
        return try Data(contentsOf: raw)
    }
}

extension IntegrationTests.HostStorage {
    // A handed file's copy onto a 64 MB volume that cannot hold its 100 MB says the volume filled, which a creation
    // words with its name and resumes from (ADR-0104).
    @Test(.timeLimit(.minutes(5)))
    func aCopyThatRunsOutOfRoomSaysSo() async throws {
        let environment = try #require(environment)
        let folder = try folder("full")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let hdiutil = URL(filePath: "/usr/bin/hdiutil")
        let image = folder.appending(path: "small.dmg")
        try environment.run(
            hdiutil, "create", "-quiet", "-size", "64m", "-fs", "APFS", "-volname", "OSMatesFull", image.path)
        let volume = folder.appending(path: "small", directoryHint: .isDirectory)
        try environment.run(hdiutil, "attach", "-quiet", "-nobrowse", "-mountpoint", volume.path, image.path)
        defer { _ = try? environment.run(hdiutil, "detach", "-quiet", "-force", volume.path) }
        let source = folder.appending(path: "large.iso")
        try Data(repeating: 0x42, count: 100 << 20).write(to: source)
        let store = FileMachineStore(
            library: volume.appending(path: "Machines", directoryHint: .isDirectory),
            sshConfiguration: folder.appending(path: "ssh_config"))

        do {
            try await store.receive(
                HandedFile(handle: try FileHandle(forReadingFrom: source), name: "large.iso"),
                at: volume.appending(path: "large.iso"), progress: { _, _ in })
            Issue.record("the copy fit")
        } catch let filled as VolumeFilled {
            #expect(filled.volume == "OSMatesFull")
        }
    }
}

// MG-05 in ADR-0104: two macOS clones run; the third's start is refused at once, an agent's waits, and it runs once a
// guest's own shutdown stops one whose window stays and whose worker lets go of its machine. OSMATES_MACOS_QUEUE_MACHINE
// names a stopped macOS machine to clone.
extension IntegrationTests {
    @Suite(
        .enabled(
            if: IntegrationEnvironment.setting("OSMATES_MACOS_QUEUE_MACHINE") != nil,
            "Set OSMATES_MACOS_QUEUE_MACHINE to a stopped macOS machine to clone."))
    struct MacOSQueue {
        let environment = IntegrationEnvironment.current

        @Test(
            .timeLimit(.minutes(30)),
            .requiresTwoGuests("Its check is that a third macOS machine waits while two run"))
        func queuesAThirdMacOSMachine() async throws {
            let environment = try #require(environment)
            let source = try #require(IntegrationEnvironment.setting("OSMATES_MACOS_QUEUE_MACHINE"))
            let names = (1...3).map { "it-q\($0)-\(UUID().uuidString.prefix(4).lowercased())" }
            defer { names.forEach(environment.remove) }
            for name in names {
                try environment.run(environment.cli, "vm", "clone", source, name)
                try environment.run(environment.cli, "vm", "set", name, "--memory", "4G")
            }
            for name in names.prefix(2) {
                try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(600))
            }

            let refused = try IntegrationEnvironment.finished(environment.cli, ["vm", "start", names[2]])
            #expect(refused.status == 75 && refused.took < .seconds(2), "\(refused.status) \(refused.took)")
            #expect(
                refused.errors.contains(
                    "To start \(names[2]) once one of the two stops: osmates vm start \(names[2]) --queue"),
                "\(refused.errors)")
            try environment.run(environment.cli, "vm", "start", names[2], "--queue", "--wait", "none")
            #expect(try environment.info(of: names[2]).status.macOSWait != nil)

            let first = try environment.info(of: names[0]).status
            let worker = try #require(first.workerProcessIdentifier)
            _ = try? environment.exec(names[0], ["/usr/bin/sudo", "/sbin/shutdown", "-h", "now"])
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    try environment.info(of: names[0]).status.state == .stopped
                })
            let stoppedAt = ContinuousClock.now
            #expect(kill(worker, 0) == 0, "the window's worker stays after its machine stopped")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.info(of: names[2]).status.state == .running
                }, "the third ran \(ContinuousClock.now - stoppedAt) after the stop")
            let running = try environment.virtualMachines().filter { names.contains($0.name) && $0.state == .running }
            #expect(running.count <= 2)
        }
    }
}
