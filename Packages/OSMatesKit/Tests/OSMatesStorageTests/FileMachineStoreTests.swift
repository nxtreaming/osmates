import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

extension MachineHardware {
    static let test = MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil)
}

extension FileMachineStore {
    // A Linux machine in the library, as a finished creation leaves it.
    func create(_ configuration: MachineConfiguration, rootDiskFrom baseImage: URL, seed: CloudInitSeed)
        async throws -> MachineBundle
    {
        try await stage(configuration, rootDiskFrom: baseImage, seed: seed, firmware: nil)
        try await commitStaged(configuration.id)
        return bundle(for: configuration.id)
    }
}

@Suite(.timeLimit(.minutes(1))) final class FileMachineStoreTests {
    let root: URL
    let library: URL
    let baseImage: URL
    let store: FileMachineStore
    let seed = CloudInitSeed(
        instanceID: "instance-1", hostname: "dev", user: "me", macAddress: MACAddress("02:05:a7:de:00:01")!)

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-storage-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        library = root.appending(path: "Machines", directoryHint: .isDirectory)
        baseImage = root.appending(path: "base.img")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var bytes = Data(repeating: 0, count: 1 << 20)
        bytes.replaceSubrange(0..<4, with: Data("BOOT".utf8))
        bytes.replaceSubrange(bytes.count - 4..<bytes.count, with: Data("TAIL".utf8))
        try bytes.write(to: baseImage)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: baseImage.path)
        store = FileMachineStore(library: library, sshConfiguration: root.appending(path: "SSH/config"))
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // What the library holds once its trash has removed what went there (ADR-0053).
    func leftovers() async -> [String] {
        await store.trash.settle()
        let trashed = (try? FileManager.default.contentsOfDirectory(atPath: store.trash.folder.path)) ?? []
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: library.path)) ?? []
        return trashed + entries.filter { $0 != LibraryTrash.folderName }
    }

    func configuration(name: String = "dev") -> MachineConfiguration {
        MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: seed.macAddress), account: GuestAccount(user: "me"))
    }

    // A console's end comes from the file's end, from its first whole UTF-8 sequence (ADR-0100 point 6).
    @Test func readsTheEndOfTheConsole() throws {
        let log = root.appending(path: "serial.log")
        let line = "Đà Lạt booted \u{1B}[0m\n"
        var text = ""
        while text.utf8.count < 3 << 20 {
            text += line
        }
        try Data(text.utf8).write(to: log)
        var spec = VirtualMachineSpec(
            name: "dev", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/k"), commandLine: "")))
        spec.serialConsoleLog = log
        let limit = 128 << 10
        let end = store.console(of: spec, last: limit)
        #expect(end.utf8.count <= limit && end.utf8.count > limit - 4)
        #expect(String(decoding: Data(text.utf8).suffix(limit), as: UTF8.self).hasSuffix(end))
        #expect(!end.contains("\u{FFFD}"), "a cut sequence is skipped")
        #expect(text.hasSuffix(end))
        #expect(store.console(of: spec, last: 4 << 20) == text)
        spec.serialConsoleLog = root.appending(path: "none.log")
        #expect(store.console(of: spec, last: limit).isEmpty)
    }

    // 4 GiB of a sparse file before the end: reading from the start would not end in time.
    @Test func readsOnlyTheEndOfALongConsole() throws {
        let log = root.appending(path: "serial.log")
        #expect(FileManager.default.createFile(atPath: log.path, contents: nil))
        let handle = try FileHandle(forWritingTo: log)
        try handle.truncate(atOffset: 4 << 30)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("login: \n".utf8))
        try handle.close()
        var spec = VirtualMachineSpec(
            name: "dev", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/k"), commandLine: "")))
        spec.serialConsoleLog = log
        let started = ContinuousClock.now
        let end = store.console(of: spec, last: 16)
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(end.hasSuffix("login: \n") && end.utf8.count == 16)
    }

    // A creation reads its console on from where its last read ended; a log a new run emptied is read from its start.
    @Test func readsTheConsoleOnFromAnOffset() throws {
        let log = root.appending(path: "serial.log")
        try Data("OSMATES-DESKTOP progress 10\r\nOSMATES-DESKTOP installed\r\n".utf8).write(to: log)
        var spec = VirtualMachineSpec(
            name: "dev", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/k"), commandLine: "")))
        spec.serialConsoleLog = log

        #expect(
            store.console(of: spec, from: 0, limit: 15) == ConsolePiece(offset: 0, bytes: Data("OSMATES-DESKTOP".utf8)))
        let rest = store.console(of: spec, from: 29, limit: 1 << 16)
        #expect(rest == ConsolePiece(offset: 29, bytes: Data("OSMATES-DESKTOP installed\r\n".utf8)))
        #expect(store.console(of: spec, from: 56, limit: 1 << 16) == ConsolePiece(offset: 56, bytes: Data()))

        try Data().write(to: log)
        #expect(store.console(of: spec, from: 56, limit: 1 << 16) == ConsolePiece(offset: 0, bytes: Data()))
        try Data("login: ".utf8).write(to: log)
        #expect(
            store.console(of: spec, from: 56, limit: 1 << 16) == ConsolePiece(offset: 0, bytes: Data("login: ".utf8)))
        spec.serialConsoleLog = root.appending(path: "none.log")
        #expect(store.console(of: spec, from: 7, limit: 1 << 16) == ConsolePiece(offset: 7, bytes: Data()))
    }

    @Test func createsACompleteBundle() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)

        #expect(bundle == store.bundle(for: configuration.id))
        #expect(try MachineConfiguration.decode(Data(contentsOf: bundle.configuration)) == configuration)
        let disk = try FileHandle(forReadingFrom: bundle.rootDisk)
        defer { try? disk.close() }
        #expect(try disk.read(upToCount: 4) == Data("BOOT".utf8))
        try disk.seek(toOffset: (1 << 20) - 4)
        #expect(try disk.read(upToCount: 4) == Data("TAIL".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: bundle.rootDisk.path)
        #expect(attributes[.size] as? UInt64 == 8 << 30)
        #expect(attributes[.posixPermissions] as? Int == 0o644)
        try expectSeed(at: bundle.seed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: library.path) == [bundle.url.lastPathComponent])
    }

    // The VM generation is given again when this changes (ADR-0064).
    @Test func reportsTheBundlesVolume() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let volume = try root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        #expect(volume != nil)
        #expect(try await store.volumeIdentifier(of: configuration.id) == volume)
    }

    // The room warning reads what the pause reads, and no capacity for important use (ADR-0110 point 7).
    // On the temporary folder's volume: an attached image would wait behind the suite's other volume tests.
    @Test func freeSpaceIsStatfs() async throws {
        func statfsFree() throws -> UInt64 {
            var status = statfs()
            try #require(statfs(root.path, &status) == 0)
            return status.f_bavail * UInt64(status.f_bsize)
        }
        let name = try root.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName

        let before = try statfsFree()
        let space = try await store.libraryFreeSpace()
        let after = try statfsFree()

        #expect(space.name == name)
        // Other writes on the Mac's volume move it between the reads.
        let slack: UInt64 = 64 << 20
        #expect(
            space.free + slack >= min(before, after) && space.free <= max(before, after) + slack,
            "\(space.free), statfs \(before) then \(after)")
    }

    @Test func listsMachinesByNameAndSkipsUnreadableBundles() async throws {
        let web = try await store.create(configuration(name: "web"), rootDiskFrom: baseImage, seed: seed)
        let api = try await store.create(configuration(name: "api"), rootDiskFrom: baseImage, seed: seed)
        let broken = library.appending(path: "\(VirtualMachineID()).osmate", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: broken.appending(path: "config.json"))

        let machines = try await store.machines()
        #expect(machines.map(\.name) == ["api", "web"])
        #expect(Set(machines.map { store.bundle(for: $0.id) }) == [web, api])
    }

    // ADR-0074 point 14: an agent's request reads the one bundle it names, and skips what the listing skips.
    @Test func readsOneMachineByItsIdentifier() async throws {
        let web = configuration(name: "web")
        _ = try await store.create(web, rootDiskFrom: baseImage, seed: seed)
        let broken = VirtualMachineID()
        let brokenBundle = library.appending(path: "\(broken).osmate", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: brokenBundle, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: brokenBundle.appending(path: "config.json"))
        let copied = VirtualMachineID()
        try FileManager.default.copyItem(at: store.bundle(for: web.id).url, to: store.bundle(for: copied).url)

        let listed = try await store.machines().first { $0.id == web.id }
        #expect(try await store.machine(web.id) == listed)
        #expect(listed != nil)
        #expect(try await store.machine(VirtualMachineID()) == nil)
        #expect(try await store.machine(broken) == nil)
        #expect(try await store.machine(copied) == nil, "a bundle copied under another machine's identifier")
    }

    @Test func refusesToCreateAMachineTwice() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        await #expect(throws: StorageError.self) {
            try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        }
    }

    @Test func leavesNothingBehindWhenCreationFails() async throws {
        await #expect(throws: StorageError.self) {
            try await store.create(
                configuration(), rootDiskFrom: baseImage.deletingLastPathComponent().appending(path: "missing.img"),
                seed: seed)
        }
        #expect(await leftovers().isEmpty)
    }

    // The cache's firmware is read-only; the bundle's variable store is the machine's own, which its firmware writes.
    func firmware(variables: Bool = true) throws -> UEFIFirmware {
        let code = root.appending(path: "firmware.fd")
        let nvram = root.appending(path: "nvram.bin")
        try Data("CODE".utf8).write(to: code)
        var files = [code]
        if variables {
            try Data("VARS".utf8).write(to: nvram)
            files.append(nvram)
        }
        for file in files {
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: file.path)
        }
        return UEFIFirmware(code: code, variables: nvram, version: "test")
    }

    @Test func stagesAMachinesOwnFirmware() async throws {
        let configuration = configuration()
        let firmware = try firmware()
        try await store.stage(configuration, rootDiskFrom: baseImage, seed: seed, firmware: firmware)
        try await store.commitStaged(configuration.id)
        let bundle = store.bundle(for: configuration.id)

        #expect(try Data(contentsOf: bundle.firmwareCode) == Data("CODE".utf8))
        #expect(try Data(contentsOf: bundle.variableStore) == Data("VARS".utf8))
        let variables = try FileManager.default.attributesOfItem(atPath: bundle.variableStore.path)
        #expect(variables[.posixPermissions] as? Int == 0o644)
        let source = try FileManager.default.attributesOfItem(atPath: firmware.variables.path)
        #expect(source[.posixPermissions] as? Int == 0o444, "the cache's copy stays read-only")
        try expectSeed(at: bundle.seed)
    }

    // The code is copied before the missing variable store fails the staging.
    @Test func leavesNoFirmwareBehindWhenStagingFails() async throws {
        let firmware = try firmware(variables: false)
        await #expect(throws: StorageError.self) {
            try await store.stage(configuration(), rootDiskFrom: baseImage, seed: seed, firmware: firmware)
        }
        #expect(await leftovers().isEmpty)
    }

    @Test func refusesADiskSmallerThanItsImage() async throws {
        var tiny = configuration()
        tiny.diskSize = 512 * 1024
        await #expect(throws: StorageError.diskTooSmall(requested: 512 * 1024, image: 1 << 20)) {
            try await store.create(tiny, rootDiskFrom: baseImage, seed: seed)
        }
    }

    @Test func deletesABundle() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try await store.delete(configuration.id)
        #expect(!FileManager.default.fileExists(atPath: bundle.url.path))
        await #expect(throws: StorageError.noBundle(configuration.id)) { try await store.delete(configuration.id) }
    }

    @Test func putsTheGuestAgentOnTheSeedVolume() async throws {
        let agent = baseImage.deletingLastPathComponent().appending(path: "osmates-agent-linux-arm64")
        let executable = Data("\u{7F}ELF a recognisable executable".utf8)
        try executable.write(to: agent)
        let store = FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"), guestAgent: agent)

        let bundle = try await store.create(configuration(), rootDiskFrom: baseImage, seed: seed)

        try expectSeed(at: bundle.seed)
        let iso = try Data(contentsOf: bundle.seed)
        #expect(iso.range(of: executable) != nil)
        #expect(iso.range(of: Data(CloudInitSeed.agentFileName.uppercased().utf8)) != nil)
    }

    // FreeBSD's nuageinit files alone, with no agent beside them (ADR-0207).
    @Test func putsNoGuestAgentOnANuageinitSeed() async throws {
        let agent = baseImage.deletingLastPathComponent().appending(path: "osmates-agent-linux-arm64")
        let executable = Data("\u{7F}ELF a recognisable executable".utf8)
        try executable.write(to: agent)
        let store = FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"), guestAgent: agent)
        var configuration = configuration()
        configuration.operatingSystem = .freeBSD
        let seed = NuageinitSeed(
            instanceID: "i", hostname: "bsd", user: "me", authorizedKeys: ["ssh-ed25519 AAAAC3Nza me@mac"])

        try await store.stage(configuration, rootDiskFrom: baseImage, seed: .nuageinit(seed), firmware: try firmware())
        try await store.commitStaged(configuration.id)

        let iso = try Data(contentsOf: store.bundle(for: configuration.id).seed)
        #expect(iso.range(of: executable) == nil)
        #expect(iso.range(of: Data(CloudInitSeed.agentFileName.uppercased().utf8)) == nil)
        #expect(iso.range(of: Data("ssh-ed25519 AAAAC3Nza me@mac".utf8)) != nil)
        #expect(iso.range(of: Data(CloudInitSeed.installScriptName.uppercased().utf8)) == nil)
    }

    @Test func writesTheSeedAgainWithTheCurrentAgent() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let agent = baseImage.deletingLastPathComponent().appending(path: "osmates-agent-new")
        let executable = Data("\u{7F}ELF a newer build".utf8)
        try executable.write(to: agent)

        try await FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"), guestAgent: agent
        )
        .writeSeed(seed, for: configuration.id)

        try expectSeed(at: bundle.seed)
        #expect(try Data(contentsOf: bundle.seed).range(of: executable) != nil)
        let missing = VirtualMachineID()
        await #expect(throws: StorageError.noBundle(missing)) { try await store.writeSeed(seed, for: missing) }
    }

    func expectSeed(at url: URL) throws {
        let iso = try Data(contentsOf: url)
        // ISO 9660: the primary volume descriptor is at sector 16, its volume identifier at byte 40.
        let descriptor = iso[(16 * 2048)..<(17 * 2048)]
        #expect(descriptor.prefix(6).dropFirst() == Data("CD001".utf8))
        let label = String(decoding: descriptor.dropFirst(40).prefix(32), as: UTF8.self)
        #expect(label.trimmingCharacters(in: .whitespaces.union(["\0"])).lowercased() == "cidata")
        for (_, text) in seed.files {
            #expect(iso.range(of: Data(text.utf8)) != nil)
        }
    }
}

extension FileMachineStoreTests {
    // The cached ISO becomes the installation media, kept for Resume; the answer disc and seed are written each time,
    // and none of the installation's files joins the library (ADR-0156).
    @Test func stagesAnInstallersMachineBesideItsISOAndAnswerDisc() async throws {
        let agent = root.appending(path: "osmates-agent-linux-arm64")
        let executable = Data("\u{7F}ELF a recognisable executable".utf8)
        try executable.write(to: agent)
        let store = FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"), guestAgent: agent)
        let machine = configuration(name: "arch")
        try await store.beginCreation(
            MachineCreation(
                id: machine.id,
                request: MachineRequest(
                    name: "arch", image: "omarchy", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30)))
        let answers = InstallerAnswers.omarchy(
            OmarchyAnswers(
                hostname: "arch", user: "me", diskSize: machine.diskSize, rootPasswordHash: "$6$s$root",
                userPasswordHash: "$6$s$user"))

        let staging = try await store.stageLinuxInstall(
            machine, media: baseImage, answers: answers, seed: seed, firmware: nil)

        #expect(try Data(contentsOf: staging.installationMedia) == Data(contentsOf: baseImage))
        let disc = try Data(contentsOf: staging.answerFile)
        #expect(disc.range(of: executable) != nil)
        let credentials = try #require(answers.files[OmarchyAnswers.credentialsName])
        #expect(disc.range(of: Data(credentials.utf8)) != nil)
        let descriptor = disc[(16 * 2048)..<(17 * 2048)]
        let label = String(decoding: descriptor.dropFirst(40).prefix(32), as: UTF8.self)
        #expect(label.trimmingCharacters(in: .whitespaces.union(["\0"])).lowercased() == "cidata", "the loader's label")
        try expectSeed(at: staging.seed)
        let size = try FileManager.default.attributesOfItem(atPath: staging.rootDisk.path)[.size] as? UInt64
        #expect(size == machine.diskSize)
        #expect(try await store.machines().isEmpty, "not in the library yet")

        try await store.restageInstall(machine.id)
        #expect(FileManager.default.fileExists(atPath: staging.installationMedia.path), "kept for Resume")
        #expect(!FileManager.default.fileExists(atPath: staging.answerFile.path))
        _ = try await store.stageLinuxInstall(machine, media: baseImage, answers: answers, seed: seed, firmware: nil)
        try await store.commitStaged(machine.id)
        let bundle = store.bundle(for: machine.id)
        #expect(!FileManager.default.fileExists(atPath: bundle.installationMedia.path))
        #expect(!FileManager.default.fileExists(atPath: bundle.answerFile.path))
        #expect(FileManager.default.fileExists(atPath: bundle.seed.path))
    }

    // Anaconda's initramfs reads ks.cfg from a volume labeled OEMDRV, beside the agent and OSMates' set-up (ADR-0173).
    @Test func labelsAFedoraAnswerDiscOEMDRV() async throws {
        let agent = root.appending(path: "osmates-agent-linux-arm64")
        let executable = Data("\u{7F}ELF a recognisable executable".utf8)
        try executable.write(to: agent)
        let store = FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"), guestAgent: agent)
        let machine = configuration(name: "srv")
        try await store.beginCreation(
            MachineCreation(
                id: machine.id,
                request: MachineRequest(
                    name: "srv", image: MachineTemplate.fedoraServerISOID, cpuCount: 2, memorySize: 4 << 30,
                    diskSize: 8 << 30)))
        let answers = InstallerAnswers.anaconda(KickstartAnswers(seed: seed))

        let staging = try await store.stageLinuxInstall(
            machine, media: baseImage, answers: answers, seed: seed, firmware: nil)

        let disc = try Data(contentsOf: staging.answerFile)
        #expect(disc.range(of: executable) != nil)
        let kickstart = try #require(answers.files[KickstartAnswers.kickstartName])
        #expect(disc.range(of: Data(kickstart.utf8)) != nil)
        let descriptor = disc[(16 * 2048)..<(17 * 2048)]
        let label = String(decoding: descriptor.dropFirst(40).prefix(32), as: UTF8.self)
        #expect(label.trimmingCharacters(in: .whitespaces.union(["\0"])) == "OEMDRV", "the label Anaconda reads")
        try expectSeed(at: staging.seed)
    }

    @Test func stagesAWindowsMachineAndKeepsSetupsDiscsOutOfTheLibrary() async throws {
        let root = library.deletingLastPathComponent()
        let firmware = UEFIFirmware(
            code: root.appending(path: "code.fd"), variables: root.appending(path: "variables.fd"), version: "1")
        try Data("CODE".utf8).write(to: firmware.code)
        var template = try FirmwareVariableStore(image: Self.blankVariables())
        template.set(
            FirmwareVariableStore.Variable(
                name: "Timeout", vendor: SecureBoot.globalVariable, attributes: 0x7, data: Data([3, 0])))
        try template.image().write(to: firmware.variables)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: firmware.variables.path)
        var machine = configuration(name: "win")
        machine.operatingSystem = .windows
        let answers = WindowsAnswerFile(
            computerName: "WIN", user: "me", password: "secret", scale: 2, setup: Self.windowsSetup)
        let exists = { (file: URL) in FileManager.default.fileExists(atPath: file.path) }
        let agent = root.appending(path: "osmates-agent-windows-arm64.exe")
        let executable = Data("MZ a recognisable executable".utf8)
        try executable.write(to: agent)
        let drivers = root.appending(path: "WindowsDrivers", directoryHint: .isDirectory)
        var setupFiles: [Data] = []
        for driver in WindowsDriver.all {
            let folder = drivers.appending(path: driver.folder, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let setupFile = Data("[Version] the recognisable setup file of \(driver.folder)".utf8)
            try setupFile.write(to: folder.appending(path: driver.setupFile))
            setupFiles.append(setupFile)
        }
        // virtiofs.exe, WinFsp's installer and both licenses (ADR-0043).
        let virtiofs = Data("MZ the shares' service".utf8)
        try virtiofs.write(to: drivers.appending(path: "viofs/virtiofs.exe"))
        let winFsp = drivers.appending(path: WindowsInstaller.winFsp.folder, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: winFsp, withIntermediateDirectories: true)
        let installer = Data("the recognisable WinFsp installer".utf8)
        try installer.write(to: winFsp.appending(path: WindowsInstaller.winFsp.installer))
        let winFspLicense = Data("WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos".utf8)
        try winFspLicense.write(to: winFsp.appending(path: "License.txt"))
        let virtioLicense = Data("virtio-win's recognisable license".utf8)
        try virtioLicense.write(to: drivers.appending(path: FileMachineStore.windowsDriversLicense))
        let store = FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"), windowsGuestAgent: agent,
            windowsDrivers: drivers)
        try await store.beginCreation(
            MachineCreation(
                id: machine.id,
                request: MachineRequest(
                    name: "win", image: "windows", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30)))
        let media = try Self.windowsMedia(in: root)
        try await store.receive(
            HandedFile(handle: FileHandle(forReadingFrom: media), name: "Win11_Arm64.iso"),
            at: store.stagingBundle(for: machine.id).installationMedia
        ) { _, _ in }

        // Asia/Ho_Chi_Minh's offset: the zone the answer file installs (ADR-0065, ADR-0115).
        let staging = try await store.stageWindows(
            machine, firmware: firmware, answerFile: answers, clock: RealTimeClockOffset(seconds: 25200))

        #expect(try await store.machines().isEmpty, "not in the library yet")
        #expect(try Data(contentsOf: staging.firmwareCode) == Data("CODE".utf8))
        #expect(FileManager.default.isWritableFile(atPath: staging.variableStore.path))
        // The template's variables, and Secure Boot's with Microsoft's platform key and revocations (ADR-0051).
        let variables = try FirmwareVariableStore(image: Data(contentsOf: staging.variableStore))
        #expect(variables.variables.map(\.name) == ["Timeout", "db", "dbx", "KEK", "PK", "Boot0080", "BootNext"])
        #expect(variables["Timeout", SecureBoot.globalVariable]?.data == Data([3, 0]))
        let global = SecureBoot.globalVariable
        #expect(SecureBoot.certificates(in: variables["PK", global]?.data ?? Data()) == [SecureBoot.platformKey.der])
        let database = SecureBoot.imageSecurityDatabase
        #expect(SecureBoot.certificates(in: variables["db", database]?.data ?? Data()).count == 5)
        #expect(SecureBoot.digests(in: variables["dbx", database]?.data ?? Data()).count == 26)
        #expect(variables["Boot0080", global]?.data == WindowsInstallation.setup.loadOption)
        #expect(variables["BootNext", global]?.data == Data([0x80, 0]))
        #expect(try Data(contentsOf: staging.installationMedia) == Data(contentsOf: media))
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.tpmState.path).isEmpty)
        #expect(try RealTimeClockOffset(Data(contentsOf: staging.realTimeClock))?.seconds == 25200)
        let size = try FileManager.default.attributesOfItem(atPath: staging.rootDisk.path)[.size] as? UInt64
        #expect(size == 8 << 30)
        let disc = try Data(contentsOf: staging.answerFile)
        #expect(disc.range(of: Data("<ComputerName>WIN</ComputerName>".utf8)) != nil)
        #expect(disc.range(of: executable) != nil, "the guest agent, which the answer file installs")
        for setupFile in setupFiles {
            #expect(disc.range(of: setupFile) != nil, "the display, network and file system drivers")
        }
        for file in [virtiofs, installer, winFspLicense, virtioLicense] {
            #expect(disc.range(of: file) != nil)
        }
        // The media's boot files, without what Setup installs from the media itself (ADR-0051).
        for (path, contents) in Self.mediaFiles {
            #expect(
                (disc.range(of: contents) != nil) == WindowsInstallation.setupFiles.contains { path.hasPrefix($0) },
                "\(path)")
        }
        // El Torito: the boot record names the catalog, whose validation entry is for UEFI, and whose default entry
        // boots efisys_noprompt.bin's 8 sectors without emulation.
        let sector = { (index: Int) in disc.subdata(in: index * 2048..<(index + 1) * 2048) }
        #expect(sector(17).subdata(in: 7..<30) == Data("EL TORITO SPECIFICATION".utf8))
        let number = { (data: Data, offset: Int) in data[offset..<offset + 4].reversed().reduce(0) { $0 << 8 | Int($1) }
        }
        let catalog = sector(number(sector(17), 0x47))
        #expect(Array(catalog.prefix(2)) == [1, 0xEF])
        #expect(Array(catalog[32..<34]) == [0x88, 0] && Array(catalog[38..<40]) == [8, 0])
        let image = number(catalog, 40) * 2048
        #expect(disc.subdata(in: image..<image + 4096) == Self.mediaFiles["efi/microsoft/boot/efisys_noprompt.bin"])

        try Data("BdsDxe: starting Boot0001".utf8).write(to: staging.serialLog)
        #expect(store.console(of: machine.spec(in: staging), last: 1 << 20) == "BdsDxe: starting Boot0001")

        try await store.commitStaged(machine.id)
        let bundle = store.bundle(for: machine.id)
        #expect(try await store.machines() == [machine])
        #expect(!exists(bundle.installationMedia) && !exists(bundle.answerFile) && !exists(bundle.creationRecord))
        #expect(exists(bundle.firmwareCode) && exists(bundle.variableStore) && exists(bundle.rootDisk))
        #expect(!exists(staging.url))
    }

    // A firmware volume whose one 64 KiB block holds an empty authenticated variable store.
    static func blankVariables() -> Data {
        var volume = Data(count: 16)
        volume.append(contentsOf: [0x8D, 0x2B, 0xF1, 0xFF, 0x96, 0x76, 0x8B, 0x4C])
        volume.append(contentsOf: [0xA9, 0x85, 0x27, 0x47, 0x07, 0x5B, 0x4F, 0x50])
        volume.append(contentsOf: [0, 0, 1, 0, 0, 0, 0, 0] + Array("_FVH".utf8) + [0xFF, 0xFE, 0x04, 0, 72, 0])
        volume.append(contentsOf: [0, 0, 0, 0, 0, 2, 1, 0, 0, 0, 0, 0, 1, 0] + [UInt8](repeating: 0, count: 8))
        volume.append(contentsOf: [0x78, 0x2C, 0xF3, 0xAA, 0x7B, 0x94, 0x9A, 0x43])
        volume.append(contentsOf: [0xA1, 0x80, 0x2E, 0x14, 0x4E, 0xC3, 0x77, 0x92])
        volume.append(contentsOf: [0xB8, 0xFF, 0, 0, 0x5A, 0xFE] + [UInt8](repeating: 0, count: 6))
        return volume + Data(repeating: 0xFF, count: 0x1_0000 - volume.count)
    }

    // Microsoft's media in miniature: a UDF volume with its layout and recognisable contents.
    static let mediaFiles: [String: Data] = [
        "bootmgr.efi": Data("the boot manager".utf8),
        "efi/boot/bootaa64.efi": Data("the removable media's boot manager".utf8),
        "efi/microsoft/boot/bcd": Data("the BCD store".utf8),
        "efi/microsoft/boot/efisys.bin": Data(repeating: 0xE1, count: 4096),
        "efi/microsoft/boot/efisys_noprompt.bin": Data(repeating: 0xE2, count: 4096),
        "boot/boot.sdi": Data("the RAM disk's SDI".utf8),
        "sources/boot.wim": Data("Windows PE".utf8),
        "sources/install.wim": Data("Windows, which Setup installs from the media".utf8),
        "sources/setup.exe": Data("MZ Setup".utf8),
        "setup.exe": Data("MZ the media's setup".utf8),
    ]

    static let windowsSetup = WindowsSetup(
        imageIndex: 3, imageEditionID: "Professional", edition: "Professional", language: "en-US", region: "en-US",
        keyboards: ["0409:00000409"], timeZone: "UTC")

    static func windowsMedia(in folder: URL, leavingOut missing: String? = nil) throws -> URL {
        let contents = folder.appending(path: "media-\(UUID().uuidString)", directoryHint: .isDirectory)
        for (path, data) in mediaFiles where path != missing {
            let file = contents.appending(path: path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let iso = folder.appending(path: "\(contents.lastPathComponent).iso")
        let hdiutil = try Process.run(
            URL(filePath: "/usr/bin/hdiutil"),
            arguments: ["makehybrid", "-quiet", "-udf", "-o", iso.path, contents.path])
        hdiutil.waitUntilExit()
        #expect(hdiutil.terminationStatus == 0)
        return iso
    }

    @Test func refusesMediaWithoutTheLoaderThatAsksForNoKey() async throws {
        let root = library.deletingLastPathComponent()
        let variables = root.appending(path: "variables.fd")
        try Self.blankVariables().write(to: variables)
        let firmware = UEFIFirmware(code: baseImage, variables: variables, version: "1")
        var machine = configuration(name: "win")
        machine.operatingSystem = .windows
        try await store.beginCreation(
            MachineCreation(
                id: machine.id,
                request: MachineRequest(
                    name: "win", image: "windows", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30)))
        let media = try Self.windowsMedia(in: root, leavingOut: WindowsInstallation.setupBootImage)
        try await store.receive(
            HandedFile(handle: FileHandle(forReadingFrom: media), name: "Win11_Arm64.iso"),
            at: store.stagingBundle(for: machine.id).installationMedia
        ) { _, _ in }

        let staging = store.stagingBundle(for: machine.id)
        // A file Setup cannot boot from is the wrong one, which the library words with its creation (ADR-0104).
        await #expect(throws: WindowsMediaProblem.missingSetupFile(WindowsInstallation.setupBootImage)) {
            try await store.stageWindows(
                machine, firmware: firmware,
                answerFile: WindowsAnswerFile(
                    computerName: "WIN", user: "me", password: "secret", scale: 2, setup: Self.windowsSetup),
                clock: RealTimeClockOffset(seconds: 0))
        }
        #expect(!FileManager.default.fileExists(atPath: staging.answerFile.path))
        #expect(!FileManager.default.fileExists(atPath: staging.variableStore.path))
    }

    @Test func leavesNoStagingBundleWhenWindowsMediaIsMissing() async throws {
        let root = library.deletingLastPathComponent()
        let variables = root.appending(path: "variables.fd")
        try Self.blankVariables().write(to: variables)
        let firmware = UEFIFirmware(code: baseImage, variables: variables, version: "1")
        var machine = configuration(name: "win")
        machine.operatingSystem = .windows

        await #expect(throws: StorageError.self) {
            try await store.stageWindows(
                machine, firmware: firmware,
                answerFile: WindowsAnswerFile(
                    computerName: "WIN", user: "me", password: "secret", scale: 2, setup: Self.windowsSetup),
                clock: RealTimeClockOffset(seconds: 0))
        }
        #expect(await leftovers().isEmpty)
    }

    @Test func snapshotsAStoppedMachineAndRevertsToIt() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try Data("nvram before".utf8).write(to: bundle.variableStore)
        let record = SnapshotRecord(name: "clean", includesMemory: false, hardware: .test)

        try await store.stageSnapshot(record.id, of: configuration.id, withSuspendedMemory: false)
        try await store.commitSnapshot(record, screen: nil, of: configuration.id)
        #expect(try await store.snapshots(of: configuration.id) == [record])
        let files = bundle.snapshot(record.id)
        #expect(FileManager.default.fileExists(atPath: files.rootDisk.path))
        #expect(try Data(contentsOf: files.variableStore) == Data("nvram before".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.snapshots.path) == [record.id.uuidString])

        let disk = try FileHandle(forWritingTo: bundle.rootDisk)
        try disk.write(contentsOf: Data("CHANGED".utf8))
        try disk.close()
        try Data("nvram after".utf8).write(to: bundle.variableStore)
        try await store.revert(configuration.id, to: record.id)

        let reverted = try FileHandle(forReadingFrom: bundle.rootDisk)
        defer { try? reverted.close() }
        #expect(try reverted.read(upToCount: 4) == Data("BOOT".utf8))
        #expect(try Data(contentsOf: bundle.variableStore) == Data("nvram before".utf8))
        #expect(try FileManager.default.attributesOfItem(atPath: bundle.rootDisk.path)[.size] as? UInt64 == 8 << 30)
    }

    @Test func listsSnapshotsOfOneSecondInTheOrderTheyWereTaken() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let second = Date(timeIntervalSince1970: 1_791_955_993)
        let records = (1...8).map {
            SnapshotRecord(name: "taken-\($0)", createdAt: second, includesMemory: false, hardware: .test)
        }
        for record in records {
            try await store.stageSnapshot(record.id, of: configuration.id, withSuspendedMemory: false)
            try await store.commitSnapshot(record, screen: nil, of: configuration.id)
        }
        #expect(try await store.snapshots(of: configuration.id).map(\.name) == records.map(\.name))
    }

    @Test func recordsTheEndOfTheSessionASnapshotWasTakenFor() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let started = Date(timeIntervalSince1970: 1_791_955_993)
        var record = SnapshotRecord(
            name: "Before claude", includesMemory: false,
            origin: .agentSession(
                AgentSessionMark(
                    clientKey: "c", clientName: "claude",
                    session: .process(MachineOwner(processIdentifier: 500, startedAt: started)), startedAt: started)),
            hardware: .test)
        try await store.stageSnapshot(record.id, of: configuration.id, withSuspendedMemory: false)
        try await store.commitSnapshot(record, screen: nil, of: configuration.id)

        record.session?.endedAt = started.addingTimeInterval(600)
        try await store.updateSnapshot(record, of: configuration.id)

        let read = try await store.snapshots(of: configuration.id)
        #expect(read == [record])
        #expect(read.first?.session?.isLive == false)
    }

    @Test func refusesToUpdateASnapshotItDoesNotHave() async throws {
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        await #expect(throws: StorageError.self) {
            try await store.updateSnapshot(
                SnapshotRecord(name: "gone", includesMemory: false, hardware: .test), of: configuration.id)
        }
    }

    // The TPM's state goes back with the disk it sealed secrets for.
    @Test func keepsTheTPMStateWithASnapshot() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let permanent = bundle.tpmState.appending(path: "permanent")
        try FileManager.default.createDirectory(at: bundle.tpmState, withIntermediateDirectories: true)
        try Data("sealed before".utf8).write(to: permanent)
        let record = SnapshotRecord(name: "sealed", includesMemory: false, hardware: .test)

        try await store.stageSnapshot(record.id, of: configuration.id, withSuspendedMemory: false)
        try await store.commitSnapshot(record, screen: nil, of: configuration.id)
        try Data("sealed after".utf8).write(to: permanent)
        try Data("new".utf8).write(to: bundle.tpmState.appending(path: "volatile"))
        try await store.revert(configuration.id, to: record.id)

        #expect(try Data(contentsOf: permanent) == Data("sealed before".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.tpmState.path) == ["permanent"])
    }

    // The bundle's tpm folder is swapped for a clone of the snapshot's in one step, also when it has none (ADR-0051).
    @Test func revertsTheTPMStateWhole() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try FileManager.default.createDirectory(at: bundle.tpmState, withIntermediateDirectories: true)
        try Data("B".utf8).write(to: bundle.tpmState.appending(path: "b"))
        let record = SnapshotRecord(name: "b", includesMemory: false, hardware: .test)
        try await store.stageSnapshot(record.id, of: configuration.id, withSuspendedMemory: false)
        try await store.commitSnapshot(record, screen: nil, of: configuration.id)
        try FileManager.default.removeItem(at: bundle.tpmState.appending(path: "b"))
        try Data("A".utf8).write(to: bundle.tpmState.appending(path: "a"))

        try await store.revert(configuration.id, to: record.id)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.tpmState.path) == ["b"])
        #expect(try Data(contentsOf: bundle.tpmState.appending(path: "b")) == Data("B".utf8))
        let left = try FileManager.default.contentsOfDirectory(atPath: bundle.url.path)
        #expect(!left.contains { $0.hasSuffix(".incoming") }, "\(left)")

        try FileManager.default.removeItem(at: bundle.tpmState)
        try await store.revert(configuration.id, to: record.id)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.tpmState.path) == ["b"])
    }

    @Test func keepsTheOldTPMStateWhenItsRevertFails() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try FileManager.default.createDirectory(at: bundle.tpmState, withIntermediateDirectories: true)
        let record = SnapshotRecord(name: "b", includesMemory: false, hardware: .test)
        try await store.stageSnapshot(record.id, of: configuration.id, withSuspendedMemory: false)
        try await store.commitSnapshot(record, screen: nil, of: configuration.id)
        try Data("A".utf8).write(to: bundle.tpmState.appending(path: "a"))
        // A file the clone cannot read makes it fail partway.
        let unreadable = bundle.snapshot(record.id).tpmState.appending(path: "b")
        try Data("B".utf8).write(to: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadable.path) }

        await #expect(throws: StorageError.self) { try await store.revert(configuration.id, to: record.id) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.tpmState.path) == ["a"])
        #expect(try Data(contentsOf: bundle.tpmState.appending(path: "a")) == Data("A".utf8))
        let left = try FileManager.default.contentsOfDirectory(atPath: bundle.url.path)
        #expect(!left.contains { $0.hasSuffix(".incoming") }, "\(left)")
    }

    // The clock goes with the zone Windows keeps on the disk (ADR-0065).
    @Test func keepsTheClockWithASnapshotAndRevertsIt() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        #expect(!FileManager.default.fileExists(atPath: bundle.realTimeClock.path), "a Linux machine keeps none")
        let withoutClock = SnapshotRecord(name: "before", includesMemory: false, hardware: .test)
        try await store.stageSnapshot(withoutClock.id, of: configuration.id, withSuspendedMemory: false)
        try await store.commitSnapshot(withoutClock, screen: nil, of: configuration.id)
        #expect(!FileManager.default.fileExists(atPath: bundle.snapshot(withoutClock.id).realTimeClock.path))
        try Data("25200\n".utf8).write(to: bundle.realTimeClock)
        let withClock = SnapshotRecord(name: "after", includesMemory: false, hardware: .test)
        try await store.stageSnapshot(withClock.id, of: configuration.id, withSuspendedMemory: false)
        try await store.commitSnapshot(withClock, screen: nil, of: configuration.id)
        #expect(try Data(contentsOf: bundle.snapshot(withClock.id).realTimeClock) == Data("25200\n".utf8))

        try Data("-28800\n".utf8).write(to: bundle.realTimeClock)
        try await store.revert(configuration.id, to: withClock.id)
        #expect(try Data(contentsOf: bundle.realTimeClock) == Data("25200\n".utf8))

        try await store.revert(configuration.id, to: withoutClock.id)
        #expect(!FileManager.default.fileExists(atPath: bundle.realTimeClock.path))
        let left = try FileManager.default.contentsOfDirectory(atPath: bundle.url.path)
        #expect(!left.contains { $0.hasPrefix(".") }, "\(left)")
    }

    // The person's user-data is theirs alone to read, moves with the bundle, and stays out of a clone (ADR-0090).
    @Test func keepsTheUserDataOfTheMachineAlone() async throws {
        let machine = configuration()
        let userData = try GuestUserData(Data("#cloud-config\nhostname: web\n".utf8))
        try await store.beginCreation(
            MachineCreation(id: machine.id, request: MachineRequest(template: .linuxImage, name: "dev")))
        try await store.writeUserData(userData, for: machine.id)
        let staged = store.stagingBundle(for: machine.id).userData
        #expect(try FileManager.default.attributesOfItem(atPath: staged.path)[.posixPermissions] as? Int == 0o600)
        #expect(try await store.userData(of: machine.id) == userData)
        let bundle = try await store.create(machine, rootDiskFrom: baseImage, seed: seed)
        #expect(FileManager.default.fileExists(atPath: bundle.userData.path))
        #expect(try await store.userData(of: machine.id) == userData)
        let copy = configuration(name: "copy")
        let clone = try await store.clone(copy, from: machine.id, files: nil, seed: seed)
        #expect(!FileManager.default.fileExists(atPath: clone.userData.path))
        #expect(try await store.userData(of: copy.id) == nil)
        try Data("hello".utf8).write(to: bundle.userData)
        await #expect(throws: StorageError.self) { _ = try await store.userData(of: machine.id) }
    }

    // A Linux password's hash is the person's alone to read while the machine is made, and stays out of the library
    // (ADR-0215).
    @Test func keepsAPasswordHashOnlyWhileTheMachineIsMade() async throws {
        let machine = configuration()
        try await store.beginCreation(
            MachineCreation(id: machine.id, request: MachineRequest(template: .linuxImage, name: "dev")))
        #expect(try await store.passwordHash(of: machine.id) == nil)
        let hash = "$6$rounds=500000$0123456789abcdef$hash"
        try await store.writePasswordHash(hash, for: machine.id)
        let staged = store.stagingBundle(for: machine.id).passwordHash
        #expect(try FileManager.default.attributesOfItem(atPath: staged.path)[.posixPermissions] as? Int == 0o600)
        #expect(try await store.passwordHash(of: machine.id) == hash)
        let bundle = try await store.create(machine, rootDiskFrom: baseImage, seed: seed)
        #expect(!FileManager.default.fileExists(atPath: bundle.passwordHash.path))
        #expect(try await store.passwordHash(of: machine.id) == nil)
    }

    // ADR-0093 point 14: what says a worker runs the machine, and what the next osmatesd does with it, stay its own.
    @Test func cloneAndSnapshotLeaveTheLockAndAfterUpdateOut() async throws {
        let source = configuration()
        let bundle = try await store.create(source, rootDiskFrom: baseImage, seed: seed)
        try Data(#"{"pid":77}"#.utf8).write(to: bundle.workerLock)
        try await store.setAfterUpdate(
            AfterUpdate(action: .resume, version: "0.2.0", signature: "aaaa1111"), of: source.id)

        let clone = try await store.clone(configuration(name: "web"), from: source.id, files: nil, seed: nil)
        let record = SnapshotRecord(name: "kept", includesMemory: false, hardware: .test)
        try await store.stageSnapshot(record.id, of: source.id, withSuspendedMemory: false)
        try await store.commitSnapshot(record, screen: nil, of: source.id)

        for folder in [clone.url, bundle.snapshot(record.id).url] {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(!names.contains("worker.lock") && !names.contains("after-update.json"), "\(names)")
        }
    }

    @Test func writesAndRemovesAfterUpdate() async throws {
        let machine = configuration()
        let bundle = try await store.create(machine, rootDiskFrom: baseImage, seed: seed)
        #expect(try await store.afterUpdate(of: machine.id) == nil)
        let mark = AfterUpdate(action: .start, version: "0.2.0", signature: "aaaa1111", opensWindow: false)

        try await store.setAfterUpdate(mark, of: machine.id)
        #expect(try await store.afterUpdate(of: machine.id) == mark)
        let attributes = try FileManager.default.attributesOfItem(atPath: bundle.afterUpdate.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: bundle.url.path).filter { $0.hasPrefix(".") }.isEmpty)

        try await store.removeAfterUpdate(of: machine.id)
        #expect(try await store.afterUpdate(of: machine.id) == nil)
        try await store.removeAfterUpdate(of: machine.id)
        try Data("{".utf8).write(to: bundle.afterUpdate)
        await #expect(throws: StorageError.self) { _ = try await store.afterUpdate(of: machine.id) }
    }

    // A snapshot without a clock gives its clones none, also once its machine keeps one.
    @Test func clonesCopyTheClock() async throws {
        let source = configuration()
        let bundle = try await store.create(source, rootDiskFrom: baseImage, seed: seed)
        let withoutClock = try await store.clone(configuration(name: "plain"), from: source.id, files: nil, seed: nil)
        #expect(!FileManager.default.fileExists(atPath: withoutClock.realTimeClock.path))
        let before = SnapshotRecord(name: "before", includesMemory: false, hardware: .test)
        try await store.stageSnapshot(before.id, of: source.id, withSuspendedMemory: false)
        try await store.commitSnapshot(before, screen: nil, of: source.id)

        try Data("25200\n".utf8).write(to: bundle.realTimeClock)
        let fromBefore = try await store.clone(
            configuration(name: "early"), from: source.id, files: bundle.snapshot(before.id), seed: nil)
        #expect(!FileManager.default.fileExists(atPath: fromBefore.realTimeClock.path))
        let record = SnapshotRecord(name: "kept", includesMemory: false, hardware: .test)
        try await store.stageSnapshot(record.id, of: source.id, withSuspendedMemory: false)
        try await store.commitSnapshot(record, screen: nil, of: source.id)
        try Data("-28800\n".utf8).write(to: bundle.realTimeClock)

        let clone = try await store.clone(configuration(name: "web"), from: source.id, files: nil, seed: nil)
        #expect(try Data(contentsOf: clone.realTimeClock) == Data("-28800\n".utf8))
        let fromSnapshot = try await store.clone(
            configuration(name: "old"), from: source.id, files: bundle.snapshot(record.id), seed: nil)
        #expect(try Data(contentsOf: fromSnapshot.realTimeClock) == Data("25200\n".utf8))
    }

    @Test func deletesSnapshotsAndDiscardsStagedOnes() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let kept = SnapshotRecord(name: "kept", includesMemory: false, hardware: .test)
        try await store.stageSnapshot(kept.id, of: configuration.id, withSuspendedMemory: false)
        try await store.commitSnapshot(kept, screen: nil, of: configuration.id)
        let abandoned = SnapshotRecord(name: "abandoned", includesMemory: false, hardware: .test)
        try await store.stageSnapshot(abandoned.id, of: configuration.id, withSuspendedMemory: false)
        await store.discardStagedSnapshot(abandoned.id, of: configuration.id)

        try await store.deleteSnapshot(kept.id, of: configuration.id)
        #expect(try await store.snapshots(of: configuration.id).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.snapshots.path).isEmpty)
        await #expect(throws: StorageError.noSnapshot(kept.id)) {
            try await store.deleteSnapshot(kept.id, of: configuration.id)
        }
    }
}

// ADR-0104: a refused installation file goes with what was staged from it; the creation's record stays. A write that
// fills its volume is told apart from other failures.
extension FileMachineStoreTests {
    @Test func discardsARefusedInstallationFileAndKeepsTheCreation() async throws {
        var machine = configuration(name: "win")
        machine.operatingSystem = .windows
        try await store.beginCreation(
            MachineCreation(
                id: machine.id,
                request: MachineRequest(
                    name: "win", image: "windows", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30)))
        let staging = store.stagingBundle(for: machine.id)
        let file = library.deletingLastPathComponent().appending(path: "win.iso")
        try Data(count: 4096).write(to: file)
        try await store.receive(
            HandedFile(handle: FileHandle(forReadingFrom: file), name: "win.iso"),
            at: staging.installationMedia
        ) { _, _ in }
        _ = try await store.stage(machine)
        #expect(FileManager.default.fileExists(atPath: staging.installationMedia.path))

        try await store.discardInstallationFile(machine.id)

        #expect(!FileManager.default.fileExists(atPath: staging.installationMedia.path))
        #expect(!FileManager.default.fileExists(atPath: staging.rootDisk.path))
        #expect(FileManager.default.fileExists(atPath: staging.creationRecord.path))
    }
}

// ADR-0117: an imported machine's staging, its OSMATES disc and the files of the library an import refuses.
extension FileMachineStoreTests {
    static let importBoot = WindowsBoot(
        machine: 0xAA64, partition: 1, firstLBA: 2048, sectors: 204_800,
        partitionGUID: UUID(uuidString: "6F2B2E2A-11D8-4C2E-9A1B-3D6C0F5B7E41")!, hasRemovableLoader: true,
        bitLockerPartitions: [])

    func importingStore() throws -> (FileMachineStore, Data) {
        let agent = root.appending(path: "osmates-agent-windows-arm64.exe")
        let executable = Data("MZ a recognisable executable".utf8)
        try executable.write(to: agent)
        let store = FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"), windowsGuestAgent: agent)
        return (store, executable)
    }

    @Test func stagesAnImportWithWindowsBootManagerFirstAndItsDisc() async throws {
        let firmware = UEFIFirmware(
            code: root.appending(path: "code.fd"), variables: root.appending(path: "variables.fd"), version: "1")
        try Data("CODE".utf8).write(to: firmware.code)
        var template = try FirmwareVariableStore(image: Self.blankVariables())
        let global = SecureBoot.globalVariable
        template.set(
            FirmwareVariableStore.Variable(name: "BootOrder", vendor: global, attributes: 0x7, data: Data([1, 0])))
        try template.image().write(to: firmware.variables)
        let (store, executable) = try importingStore()
        var machine = configuration(name: "imported")
        machine.operatingSystem = .windows
        try await store.beginCreation(
            MachineCreation(
                id: machine.id,
                request: MachineRequest(
                    name: "imported", image: MachineTemplate.windowsImport.id, cpuCount: 2, memorySize: 4 << 30,
                    diskSize: 8 << 30)))

        let staging = try await store.stageImport(
            machine,
            windows: WindowsImportFirmware(
                firmware: firmware, boot: Self.importBoot, clock: RealTimeClockOffset(seconds: 25200)))

        #expect(try await store.machines().isEmpty, "not in the library yet")
        let variables = try FirmwareVariableStore(image: Data(contentsOf: staging.variableStore))
        #expect(variables["Boot0000", global]?.data == UEFIBootOption.windowsBootManager(Self.importBoot).loadOption)
        #expect(variables["BootOrder", global]?.data == Data([0, 0, 1, 0]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.tpmState.path).isEmpty)
        #expect(try RealTimeClockOffset(Data(contentsOf: staging.realTimeClock))?.seconds == 25200)
        let disc = try Data(contentsOf: staging.agentDisc)
        #expect(disc.range(of: Data(AgentDisc.volumeName.utf8)) != nil)
        #expect(disc.range(of: executable) != nil)
        for (_, contents) in AgentDisc.scripts {
            #expect(disc.range(of: contents) != nil)
        }
    }

    @Test func writesThePreparationDiscOverALongerFile() async throws {
        let (store, executable) = try importingStore()
        let saved = root.appending(path: "OSMates Preparation.iso")
        try Data(repeating: 0xA5, count: 8 << 20).write(to: saved)
        let file = try FileHandle(forUpdating: saved)

        try await store.writeAgentDisc(into: file)
        try file.close()

        let disc = try Data(contentsOf: saved)
        #expect(disc.count < 8 << 20)
        #expect(disc.range(of: executable) != nil)
        #expect(disc.last != 0xA5)
    }

    @Test func tellsAFileOfTheLibraryByItsRealPath() async throws {
        let id = VirtualMachineID()
        let staging = store.stagingBundle(for: id)
        let bundle = library.appending(path: "dev.osmatesvm", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let beside = root.appending(path: "Machines.vmdk")
        let inside = [staging.url.appending(path: "disk.img"), bundle.appending(path: "disk.img")]
        for file in inside + [beside] {
            try Data("disk".utf8).write(to: file)
        }
        func handed(_ file: URL) throws -> HandedFile {
            HandedFile(handle: try FileHandle(forReadingFrom: file), name: file.lastPathComponent)
        }
        let linked = root.appending(path: "Linked", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: library)
        let throughLink = FileMachineStore(library: linked, sshConfiguration: root.appending(path: "SSH/config"))

        for file in inside {
            #expect(store.isInLibrary(try handed(file)))
            #expect(throughLink.isInLibrary(try handed(file)))
        }
        #expect(!store.isInLibrary(try handed(beside)))
        #expect(!throughLink.isInLibrary(try handed(beside)))
    }

    // F_GETPATH names a hard link by the path it was opened by, outside the library.
    @Test func tellsAHardLinkToALibraryFile() async throws {
        let bundle = library.appending(path: "dev.osmatesvm", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let disk = bundle.appending(path: "disk.img")
        try Data("disk".utf8).write(to: disk)
        let linked = root.appending(path: "Exported.img")
        try FileManager.default.linkItem(at: disk, to: linked)
        let other = root.appending(path: "Other.img")
        try Data("other".utf8).write(to: other)
        try FileManager.default.linkItem(at: other, to: root.appending(path: "Other copy.img"))

        #expect(store.isInLibrary(HandedFile(handle: try FileHandle(forUpdating: linked), name: "Exported.img")))
        #expect(!store.isInLibrary(HandedFile(handle: try FileHandle(forUpdating: other), name: "Other.img")))
        #expect(try Data(contentsOf: disk) == Data("disk".utf8))
    }
}
