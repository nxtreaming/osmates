import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Security
import Testing

extension FileMachineStore {
    // A Linux machine in the library, as a finished creation leaves it.
    func create(_ configuration: MachineConfiguration, rootDiskFrom baseImage: URL, seed: CloudInitSeed)
        async throws -> MachineBundle
    {
        try await stage(configuration, rootDiskFrom: baseImage, seed: seed)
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
        instanceID: "instance-1", hostname: "dev", user: "dat", macAddress: MACAddress("02:05:a7:de:00:01")!)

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
        store = FileMachineStore(library: library)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    func configuration(name: String = "dev") -> MachineConfiguration {
        MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: seed.macAddress), account: GuestAccount(user: "dat"))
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
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: library.path)) ?? []
        #expect(leftovers.isEmpty)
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
        let store = FileMachineStore(library: library, guestAgent: agent)

        let bundle = try await store.create(configuration(), rootDiskFrom: baseImage, seed: seed)

        try expectSeed(at: bundle.seed)
        let iso = try Data(contentsOf: bundle.seed)
        #expect(iso.range(of: executable) != nil)
        #expect(iso.range(of: Data(CloudInitSeed.agentFileName.uppercased().utf8)) != nil)
    }

    @Test func writesTheSeedAgainWithTheCurrentAgent() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let agent = baseImage.deletingLastPathComponent().appending(path: "osmates-agent-new")
        let executable = Data("\u{7F}ELF a newer build".utf8)
        try executable.write(to: agent)

        try await FileMachineStore(library: library, guestAgent: agent).writeSeed(seed, for: configuration.id)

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
        let answers = WindowsAnswerFile(computerName: "WIN", user: "dat", password: "secret", scale: 2)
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
        let store = FileMachineStore(library: library, windowsGuestAgent: agent, windowsDrivers: drivers)
        try await store.beginCreation(
            MachineCreation(
                id: machine.id,
                request: MachineRequest(
                    name: "win", image: "windows", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30)))
        try await store.receive(
            HandedFile(handle: FileHandle(forReadingFrom: baseImage), name: "Win11_Arm64.iso"),
            at: store.stagingBundle(for: machine.id).installationMedia
        ) { _, _ in }

        let staging = try await store.stageWindows(machine, firmware: firmware, answerFile: answers)

        #expect(try await store.machines().isEmpty, "not in the library yet")
        #expect(try Data(contentsOf: staging.firmwareCode) == Data("CODE".utf8))
        #expect(FileManager.default.isWritableFile(atPath: staging.variableStore.path))
        // The template's variables, and Secure Boot's with a platform key of the machine's own.
        let variables = try FirmwareVariableStore(image: Data(contentsOf: staging.variableStore))
        #expect(variables.variables.map(\.name) == ["Timeout", "db", "KEK", "PK"])
        let keys = SecureBoot.certificates(in: variables["PK", SecureBoot.globalVariable]?.data ?? Data())
        let platformKey = try #require(keys.first.flatMap { SecCertificateCreateWithData(nil, $0 as CFData) })
        #expect(SecCertificateCopySubjectSummary(platformKey) as String? == "OSMates Platform Key \(machine.id)")
        #expect(try Data(contentsOf: staging.installationMedia).prefix(4) == Data("BOOT".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.tpmState.path).isEmpty)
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

        try Data("BdsDxe: starting Boot0001".utf8).write(to: staging.serialLog)
        #expect(store.console(of: machine.spec(in: staging)) == "BdsDxe: starting Boot0001")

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
                answerFile: WindowsAnswerFile(computerName: "WIN", user: "dat", password: "secret", scale: 2))
        }
        #expect((try? FileManager.default.contentsOfDirectory(atPath: library.path))?.isEmpty ?? true)
    }

    @Test func snapshotsAStoppedMachineAndRevertsToIt() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try Data("nvram before".utf8).write(to: bundle.variableStore)
        let record = SnapshotRecord(name: "clean", includesMemory: false)

        try await store.stageSnapshot(record.id, of: configuration.id)
        try await store.commitSnapshot(record, of: configuration.id)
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

    // The TPM's state goes back with the disk it sealed secrets for.
    @Test func keepsTheTPMStateWithASnapshot() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let permanent = bundle.tpmState.appending(path: "permanent")
        try FileManager.default.createDirectory(at: bundle.tpmState, withIntermediateDirectories: true)
        try Data("sealed before".utf8).write(to: permanent)
        let record = SnapshotRecord(name: "sealed", includesMemory: false)

        try await store.stageSnapshot(record.id, of: configuration.id)
        try await store.commitSnapshot(record, of: configuration.id)
        try Data("sealed after".utf8).write(to: permanent)
        try Data("new".utf8).write(to: bundle.tpmState.appending(path: "volatile"))
        try await store.revert(configuration.id, to: record.id)

        #expect(try Data(contentsOf: permanent) == Data("sealed before".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.tpmState.path) == ["permanent"])
    }

    @Test func deletesSnapshotsAndDiscardsStagedOnes() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let kept = SnapshotRecord(name: "kept", includesMemory: false)
        try await store.stageSnapshot(kept.id, of: configuration.id)
        try await store.commitSnapshot(kept, of: configuration.id)
        let abandoned = SnapshotRecord(name: "abandoned", includesMemory: false)
        try await store.stageSnapshot(abandoned.id, of: configuration.id)
        await store.discardStagedSnapshot(abandoned.id, of: configuration.id)

        try await store.deleteSnapshot(kept.id, of: configuration.id)
        #expect(try await store.snapshots(of: configuration.id).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bundle.snapshots.path).isEmpty)
        await #expect(throws: StorageError.noSnapshot(kept.id)) {
            try await store.deleteSnapshot(kept.id, of: configuration.id)
        }
    }
}
