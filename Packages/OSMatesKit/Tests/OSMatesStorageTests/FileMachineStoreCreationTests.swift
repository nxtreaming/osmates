import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Synchronization
import Testing

// Creations, handed files and thumbnails (ADR-0047).
extension FileMachineStoreTests {
    func creation(_ name: String = "win") -> MachineCreation {
        MachineCreation(
            request: MachineRequest(
                name: name, image: "windows", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30,
                installationFileName: "Win11_Arm64.iso"))
    }

    func handed(_ url: URL) throws -> HandedFile {
        HandedFile(handle: try FileHandle(forReadingFrom: url), name: url.lastPathComponent)
    }

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    @Test func writesAndListsCreationRecords() async throws {
        var first = creation("first")
        let second = creation("second")
        try await store.beginCreation(first)
        try await store.beginCreation(second)

        first.phase = .copy
        first.installationFile = InstallationFileRecord(name: "Win11_Arm64.iso", size: 9)
        try await store.updateCreation(first)

        #expect(try await store.creations().sorted { $0.name < $1.name } == [first, second])
        #expect(try await store.machines().isEmpty, "a creation is not a machine")
        let record = try String(contentsOf: store.stagingBundle(for: first.id).creationRecord, encoding: .utf8)
        #expect(record.contains("\"phase\" : \"copy\""))
    }

    // On the library's volume too: a clone would have macOS check the person's folder against osmatesd.
    @Test func copiesHandedMediaOnTheSameVolume() async throws {
        let creation = creation()
        try await store.beginCreation(creation)
        let file = try handed(baseImage)
        #expect(try await store.size(of: file) == 1 << 20)
        let reported = Mutex<[UInt64]>([])

        try await store.receive(file, at: store.stagingBundle(for: creation.id).installationMedia) { copied, _ in
            reported.withLock { $0.append(copied) }
        }

        let copy = store.stagingBundle(for: creation.id).installationMedia
        #expect(try Data(contentsOf: copy) == Data(contentsOf: baseImage))
        #expect(reported.withLock { $0.last } == 1 << 20)
    }

    // The source goes away under its name once it is open: only the descriptor reaches it.
    @Test func readsHandedMediaThroughItsDescriptor() async throws {
        let creation = creation()
        try await store.beginCreation(creation)
        let file = try handed(baseImage)
        try FileManager.default.moveItem(at: baseImage, to: root.appending(path: "renamed.img"))

        try await store.receive(file, at: store.stagingBundle(for: creation.id).installationMedia) { _, _ in }

        let copy = try Data(contentsOf: store.stagingBundle(for: creation.id).installationMedia)
        #expect(copy.prefix(4) == Data("BOOT".utf8) && copy.suffix(4) == Data("TAIL".utf8))
    }

    @Test func copiesFromTheStartWhateverTheOffset() async throws {
        let volume = try AttachedVolume(in: root)
        defer { volume.detach() }
        let source = volume.mountPoint.appending(path: "Win11_Arm64.iso")
        try Data(contentsOf: baseImage).write(to: source)
        let file = try handed(source)
        _ = try file.handle.read(upToCount: 1 << 19)
        let creation = creation()
        try await store.beginCreation(creation)

        try await store.receive(file, at: store.stagingBundle(for: creation.id).installationMedia) { _, _ in }

        #expect(
            try Data(contentsOf: store.stagingBundle(for: creation.id).installationMedia) == Data(contentsOf: baseImage)
        )
    }

    @Test func copiesHandedMediaFromAnotherVolumeWithProgress() async throws {
        let volume = try AttachedVolume(in: root)
        defer { volume.detach() }
        let source = volume.mountPoint.appending(path: "big.iso")
        var bytes = Data(repeating: 0x5A, count: 8 << 20)
        bytes.replaceSubrange(0..<4, with: Data("ISO!".utf8))
        try bytes.write(to: source)
        let file = try handed(source)
        #expect(try await store.size(of: file) == 8 << 20)
        let creation = creation()
        try await store.beginCreation(creation)
        let reported = Mutex<[(UInt64, UInt64)]>([])

        try await store.receive(file, at: store.stagingBundle(for: creation.id).installationMedia) { copied, total in
            reported.withLock { $0.append((copied, total)) }
        }

        #expect(try Data(contentsOf: store.stagingBundle(for: creation.id).installationMedia) == bytes)
        let progress = reported.withLock { $0 }
        #expect(progress.last.map { $0 == (8 << 20, 8 << 20) } == true)
        #expect(progress.allSatisfy { $0.1 == 8 << 20 })
        #expect(zip(progress, progress.dropFirst()).allSatisfy { $0.0 <= $1.0 })
    }

    @Test func restagesAnInstallationsDiskAndFirmwareState() async throws {
        let creation = creation()
        try await store.beginCreation(creation)
        let staging = store.stagingBundle(for: creation.id)
        for file in [
            staging.rootDisk, staging.variableStore, staging.firmwareCode, staging.answerFile,
            staging.installationMedia,
            staging.auxiliaryStorage, staging.hardwareModel,
        ] {
            try Data("x".utf8).write(to: file)
        }
        try FileManager.default.createDirectory(at: staging.tpmState, withIntermediateDirectories: true)
        // What an interrupted installation run kept of its clock (ADR-0065).
        try Data("0\n".utf8).write(to: staging.realTimeClock)

        try await store.restageInstall(creation.id)

        #expect(exists(staging.creationRecord) && exists(staging.installationMedia))
        for file in [
            staging.rootDisk, staging.variableStore, staging.firmwareCode, staging.answerFile, staging.tpmState,
            staging.auxiliaryStorage, staging.hardwareModel, staging.realTimeClock,
        ] {
            #expect(!exists(file), "\(file.lastPathComponent)")
        }
    }

    @Test func commitRemovesTheStagedIPSWAndTheRecord() async throws {
        var machine = configuration(name: "mac")
        machine.operatingSystem = .macOS
        let creation = MachineCreation(
            id: machine.id,
            request: MachineRequest(name: "mac", image: "macos", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30))
        try await store.beginCreation(creation)
        try Data("IPSW".utf8).write(to: store.stagingBundle(for: machine.id).restoreImage)
        _ = try await store.stage(machine)
        try Data("{\"pid\":9}".utf8).write(to: store.stagingBundle(for: machine.id).workerLock)

        try await store.commitStaged(machine.id)

        let bundle = store.bundle(for: machine.id)
        #expect(try await store.machines() == [machine])
        #expect(!exists(bundle.restoreImage) && !exists(bundle.creationRecord))
        #expect(!exists(bundle.workerLock), "the installation's worker held it (ADR-0063)")
        #expect(try await store.creations().isEmpty)
    }

    // The record goes only once the machine is in the library.
    @Test func keepsTheRecordWhenTheCommitFails() async throws {
        let creation = creation()
        let machine = MachineConfiguration(
            id: creation.id, name: "win", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        try await store.beginCreation(creation)
        _ = try await store.stage(machine)
        try FileManager.default.createDirectory(
            at: store.bundle(for: machine.id).url.appending(path: "in-the-way"), withIntermediateDirectories: true)

        await #expect(throws: StorageError.self) { try await store.commitStaged(machine.id) }

        #expect(try await store.creations() == [creation])
    }

    // Resume reads it back to run a macOS set-up again (ADR-0080).
    @Test func readsAStagedMachineBack() async throws {
        let creation = creation()
        let machine = MachineConfiguration(
            id: creation.id, name: "win", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        try await store.beginCreation(creation)
        _ = try await store.stage(machine)
        let missing = VirtualMachineID()

        #expect(try await store.stagedConfiguration(of: machine.id) == machine)
        let error = await #expect(throws: StorageError.self) { try await store.stagedConfiguration(of: missing) }
        guard case .readFailed(let path, _)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(path == store.stagingBundle(for: missing).configuration.path)
    }

    // What a macOS set-up's guest did not set goes into the staged machine before it is committed (ADR-0125).
    @Test func updatesAStagedMachineInPlace() async throws {
        let creation = creation("mac")
        var machine = MachineConfiguration(
            id: creation.id, name: "mac", operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30,
            diskSize: 8 << 30, network: nil, account: GuestAccount(user: "dat"))
        try await store.beginCreation(creation)
        _ = try await store.stage(machine)

        machine.source = ImageSource(
            image: "macos",
            macOSLocale: MacOSLocale(
                languages: ["fr-FR"], region: "FR", timeZone: "Europe/Paris",
                keyboardLayouts: ["com.apple.keylayout.French"], systemLanguage: "fr",
                notSet: MacOSLocale.NotSet(keyboardLayouts: ["com.apple.keylayout.French"])))
        try await store.updateStaged(machine)

        #expect(try await store.stagedConfiguration(of: machine.id) == machine)
        #expect(try await store.machines().isEmpty, "it stays staged")
        var other = machine
        other.id = VirtualMachineID()
        let error = await #expect(throws: StorageError.self) { try await store.updateStaged(other) }
        guard case .noBundle(let id)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(id == other.id)
        #expect(!exists(store.stagingBundle(for: other.id).url), "nothing is made for it")
    }

    @Test func discardingACreationRemovesItsStagingBundle() async throws {
        let creation = creation()
        try await store.beginCreation(creation)

        #expect(await store.discardStaged(creation.id))

        #expect(try await store.creations().isEmpty)
        #expect(!exists(store.stagingBundle(for: creation.id).url))
        #expect(await !store.discardStaged(creation.id), "nothing with a record is left")
    }

    @Test func keepsTheThumbnailInTheBundle() async throws {
        let machine = configuration()
        _ = try await store.create(machine, rootDiskFrom: baseImage, seed: seed)
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        try await store.saveThumbnail(png, for: machine.id)

        let thumbnail = try #require(await store.thumbnail(of: machine.id))
        #expect(thumbnail.png == png)
        #expect(exists(store.bundle(for: machine.id).thumbnail))
        await #expect(throws: StorageError.self) { try await store.saveThumbnail(png, for: VirtualMachineID()) }
    }

    // The amounts are checked on a volume of the test's own: the Mac's moves by gigabytes between two reads.
    @Test func reportsTheLibraryVolumesCapacity() async throws {
        let volume = try await store.libraryVolume()

        #expect(!volume.name.isEmpty)
        #expect(volume.available > 0)
        #expect(volume.free > 0)
    }
}
