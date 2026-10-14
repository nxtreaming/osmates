import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import os

public struct FileMachineStore: MachineStore {
    public static var defaultLibrary: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates/Machines", directoryHint: .isDirectory)
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "storage")
    // virtio-win's license, beside its drivers.
    public static let windowsDriversLicense = "virtio-win-LICENSE.txt"

    public let library: URL
    public let guestAgent: URL?
    public let windowsGuestAgent: URL?
    // The folder with a folder for each of `WindowsDriver.all` and WinFsp's, and virtio-win's license.
    public let windowsDrivers: URL?

    public init(
        library: URL = Self.defaultLibrary, guestAgent: URL? = nil, windowsGuestAgent: URL? = nil,
        windowsDrivers: URL? = nil
    ) {
        self.library = library
        self.guestAgent = guestAgent
        self.windowsGuestAgent = windowsGuestAgent
        self.windowsDrivers = windowsDrivers
    }

    public func machines() async throws -> [MachineConfiguration] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { $0.pathExtension == MachineBundle.pathExtension }
            .compactMap { url -> MachineConfiguration? in
                do {
                    return try MachineConfiguration.decode(Data(contentsOf: MachineBundle(url: url).configuration))
                } catch {
                    // One unreadable bundle must not hide the others.
                    Self.logger.error(
                        "Skipping \(url.path, privacy: .public): \(String(describing: error), privacy: .public)")
                    return nil
                }
            }
            .sorted { $0.name < $1.name }
    }

    public func writeSeed(_ seed: CloudInitSeed, for id: VirtualMachineID) async throws {
        let bundle = bundle(for: id)
        guard FileManager.default.fileExists(atPath: bundle.url.path) else { throw StorageError.noBundle(id) }
        // hdiutil adds .iso to an output name that lacks it.
        let staged = bundle.url.appending(path: ".new-\(bundle.seed.lastPathComponent)")
        do {
            try? FileManager.default.removeItem(at: staged)
            try SeedImage.write(seed, guestAgent: guestAgent, to: staged)
            _ = try FileManager.default.replaceItemAt(bundle.seed, withItemAt: staged)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(bundle.seed.path, error.localizedDescription)
        }
    }

    public func delete(_ id: VirtualMachineID) async throws {
        let bundle = bundle(for: id)
        guard FileManager.default.fileExists(atPath: bundle.url.path) else { throw StorageError.noBundle(id) }
        do {
            try FileManager.default.removeItem(at: bundle.url)
        } catch {
            throw StorageError.writeFailed(bundle.url.path, error.localizedDescription)
        }
    }

    public func bundle(for id: VirtualMachineID) -> MachineBundle {
        MachineBundle(library: library, id: id)
    }

    public func update(_ configuration: MachineConfiguration) async throws {
        let bundle = bundle(for: configuration.id)
        guard FileManager.default.fileExists(atPath: bundle.url.path) else {
            throw StorageError.noBundle(configuration.id)
        }
        do {
            try configuration.encoded().write(to: bundle.configuration, options: .atomic)
        } catch {
            throw StorageError.writeFailed(bundle.configuration.path, error.localizedDescription)
        }
    }

    // Every file but the machine identifier, which the engine makes anew, and the snapshots, logs and seed.
    public func clone(
        _ configuration: MachineConfiguration, from source: VirtualMachineID, files: SnapshotFiles?,
        seed: CloudInitSeed?
    ) async throws -> MachineBundle {
        let original = bundle(for: source)
        let bundle = bundle(for: configuration.id)
        let staging = stagingBundle(for: configuration.id)
        do {
            try? FileManager.default.removeItem(at: staging.url)
            try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: true)
            let copies: [(URL, URL)] = [
                (files?.rootDisk ?? original.rootDisk, staging.rootDisk),
                (files?.variableStore ?? original.variableStore, staging.variableStore),
                (files?.auxiliaryStorage ?? original.auxiliaryStorage, staging.auxiliaryStorage),
                (original.hardwareModel, staging.hardwareModel),
                (original.firmwareCode, staging.firmwareCode),
            ]
            for (file, copy) in copies where FileManager.default.fileExists(atPath: file.path) {
                try DiskImageFile.copy(file, to: copy)
            }
            let tpm = files?.tpmState ?? original.tpmState
            if FileManager.default.fileExists(atPath: tpm.path) {
                try FileManager.default.copyItem(at: tpm, to: staging.tpmState)
            }
            if let seed {
                try SeedImage.write(seed, guestAgent: guestAgent, to: staging.seed)
            }
            try configuration.encoded().write(to: staging.configuration, options: .atomic)
            try FileManager.default.moveItem(at: staging.url, to: bundle.url)
        } catch {
            try? FileManager.default.removeItem(at: staging.url)
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(bundle.url.path, error.localizedDescription)
        }
        return bundle
    }

    // MARK: - Creations (ADR-0047)

    public func stagingBundle(for id: VirtualMachineID) -> MachineBundle {
        MachineBundle(url: library.appending(path: ".\(id).creating", directoryHint: .isDirectory))
    }

    public func beginCreation(_ creation: MachineCreation) async throws {
        let staging = stagingBundle(for: creation.id)
        guard !exists(bundle(for: creation.id).url) else {
            throw StorageError.bundleExists(bundle(for: creation.id).url.path)
        }
        do {
            try? FileManager.default.removeItem(at: staging.url)
            try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: true)
            try creation.encoded().write(to: staging.creationRecord, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: staging.url)
            throw StorageError.writeFailed(staging.url.path, error.localizedDescription)
        }
    }

    public func updateCreation(_ creation: MachineCreation) async throws {
        let staging = stagingBundle(for: creation.id)
        guard exists(staging.creationRecord) else { throw StorageError.noBundle(creation.id) }
        do {
            try creation.encoded().write(to: staging.creationRecord, options: .atomic)
        } catch {
            throw StorageError.writeFailed(staging.creationRecord.path, error.localizedDescription)
        }
    }

    public func creations() async throws -> [MachineCreation] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { $0.lastPathComponent.hasPrefix(".") && $0.pathExtension == "creating" }
            .compactMap { url -> MachineCreation? in
                let record = MachineBundle(url: url).creationRecord
                guard exists(record) else { return nil }
                do {
                    return try MachineCreation.decode(Data(contentsOf: record))
                } catch {
                    Self.logger.error(
                        "Skipping \(record.path, privacy: .public): \(String(describing: error), privacy: .public)")
                    return nil
                }
            }
            .sorted { $0.startedAt < $1.startedAt }
    }

    public func stage(_ configuration: MachineConfiguration, rootDiskFrom baseImage: URL, seed: CloudInitSeed)
        async throws
    {
        let staging = try prepareStaging(for: configuration)
        let written = [staging.rootDisk, staging.seed, staging.configuration]
        do {
            for file in written {
                try? FileManager.default.removeItem(at: file)
            }
            try DiskImageFile.clone(baseImage, to: staging.rootDisk, size: configuration.diskSize)
            try SeedImage.write(seed, guestAgent: guestAgent, to: staging.seed)
            try configuration.encoded().write(to: staging.configuration, options: .atomic)
        } catch {
            abandon(staging, written: written)
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(staging.url.path, error.localizedDescription)
        }
    }

    public func stage(_ configuration: MachineConfiguration) async throws -> MachineBundle {
        let staging = try prepareStaging(for: configuration)
        do {
            try? FileManager.default.removeItem(at: staging.rootDisk)
            try DiskImageFile.create(staging.rootDisk, size: configuration.diskSize)
            try configuration.encoded().write(to: staging.configuration, options: .atomic)
        } catch {
            abandon(staging, written: [staging.rootDisk, staging.configuration])
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(staging.url.path, error.localizedDescription)
        }
        return staging
    }

    private func prepareStaging(for configuration: MachineConfiguration) throws -> MachineBundle {
        guard !exists(bundle(for: configuration.id).url) else {
            throw StorageError.bundleExists(bundle(for: configuration.id).url.path)
        }
        let staging = stagingBundle(for: configuration.id)
        do {
            try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: true)
        } catch {
            throw StorageError.writeFailed(staging.url.path, error.localizedDescription)
        }
        return staging
    }

    // A creation keeps its record and what it was handed, for Resume; a staging bundle without a record goes.
    private func abandon(_ staging: MachineBundle, written: [URL]) {
        guard exists(staging.creationRecord) else {
            try? FileManager.default.removeItem(at: staging.url)
            return
        }
        for file in written {
            try? FileManager.default.removeItem(at: file)
        }
    }

    public func stageWindows(
        _ configuration: MachineConfiguration, firmware: UEFIFirmware, answerFile: WindowsAnswerFile
    )
        async throws -> MachineBundle
    {
        let staging = try await stage(configuration)
        let written = [
            staging.rootDisk, staging.configuration, staging.firmwareCode, staging.variableStore, staging.tpmState,
            staging.answerFile,
        ]
        guard exists(staging.installationMedia) else {
            abandon(staging, written: written)
            throw StorageError.writeFailed(staging.installationMedia.path, "the installation media was not received")
        }
        do {
            for file in written.dropFirst(2) {
                try? FileManager.default.removeItem(at: file)
            }
            try DiskImageFile.copy(firmware.code, to: staging.firmwareCode)
            var variables = try FirmwareVariableStore(image: Data(contentsOf: firmware.variables))
            variables.enrollSecureBoot()
            variables.bootNext(WindowsInstallation.setup, number: WindowsInstallation.setupOption)
            try variables.image().write(to: staging.variableStore)
            try FileManager.default.createDirectory(at: staging.tpmState, withIntermediateDirectories: true)
            let (agent, drivers) = (windowsGuestAgent, windowsDrivers)
            // The answer disc boots Setup as the media would without its key (ADR-0051).
            try DiscImage.write(
                to: staging.answerFile, volumeName: WindowsAnswerFile.volumeName,
                bootImage: WindowsInstallation.setupBootImage
            ) { folder in
                try MountedImage.copy(WindowsInstallation.setupFiles, from: staging.installationMedia, to: folder)
                let bootImage = WindowsInstallation.setupBootImage
                guard FileManager.default.fileExists(atPath: folder.appending(path: bootImage).path) else {
                    throw DiscImageError(reason: "the installation media has no \(bootImage)")
                }
                try Data(answerFile.text.utf8).write(to: folder.appending(path: WindowsAnswerFile.fileName))
                if let agent {
                    try FileManager.default.copyItem(
                        at: agent, to: folder.appending(path: WindowsAnswerFile.agentFileName))
                }
                let items =
                    WindowsDriver.all.map(\.folder) + [WindowsInstaller.winFsp.folder, Self.windowsDriversLicense]
                for item in items {
                    guard let source = drivers?.appending(path: item),
                        FileManager.default.fileExists(atPath: source.path)
                    else { continue }
                    try FileManager.default.copyItem(at: source, to: folder.appending(path: item))
                }
            }
        } catch {
            abandon(staging, written: written)
            if let error = error as? StorageError { throw error }
            let reason: String
            switch error {
            case let error as DiscImageError: reason = error.reason
            case let error as FirmwareVariableStoreError: reason = error.description
            default: reason = error.localizedDescription
            }
            throw StorageError.writeFailed(staging.url.path, reason)
        }
        return staging
    }

    // The record, the configuration and the files the creation was handed stay.
    public func restageInstall(_ id: VirtualMachineID) async throws {
        let staging = stagingBundle(for: id)
        guard exists(staging.creationRecord) else { throw StorageError.noBundle(id) }
        for file in [
            staging.rootDisk, staging.auxiliaryStorage, staging.hardwareModel, staging.machineIdentifier,
            staging.variableStore, staging.firmwareCode, staging.tpmState, staging.answerFile, staging.serialLog,
            staging.thumbnail,
        ] {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // The record goes only once the machine is in the library, so that a creation cut before that stays listed.
    public func commitStaged(_ id: VirtualMachineID) async throws {
        let bundle = bundle(for: id)
        do {
            try FileManager.default.moveItem(at: stagingBundle(for: id).url, to: bundle.url)
        } catch {
            throw StorageError.writeFailed(bundle.url.path, error.localizedDescription)
        }
        // What only the installation read stays out of the library, the answer file's password with it.
        for file in [bundle.installationMedia, bundle.answerFile, bundle.restoreImage, bundle.creationRecord] {
            try? FileManager.default.removeItem(at: file)
        }
    }

    @discardableResult
    public func discardStaged(_ id: VirtualMachineID) async -> Bool {
        let staging = stagingBundle(for: id)
        let hadRecord = exists(staging.creationRecord)
        try? FileManager.default.removeItem(at: staging.url)
        return hadRecord
    }

    public func console(of spec: VirtualMachineSpec) -> String {
        guard let log = spec.serialConsoleLog, let contents = try? Data(contentsOf: log) else { return "" }
        return String(decoding: contents, as: UTF8.self)
    }

    // MARK: - Handed files (ADR-0047)

    public func size(of file: HandedFile) async throws -> UInt64 {
        UInt64(max(try DiskImageFile.status(of: file.handle.fileDescriptor, name: file.name).st_size, 0))
    }

    // osmatesd has no path to the person's file. A clone of the descriptor makes macOS 27 check the file's folder
    // against osmatesd's app and ask; reading through it does not.
    public func receive(
        _ file: HandedFile, at destination: URL, progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws {
        try? FileManager.default.removeItem(at: destination)
        try await DiskImageFile.copy(file.handle.fileDescriptor, name: file.name, to: destination, progress: progress)
    }

    public func libraryVolume() async throws -> LibraryVolume {
        do {
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            let values = try library.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey, .volumeLocalizedNameKey,
            ])
            return LibraryVolume(
                name: values.volumeLocalizedName ?? library.path,
                available: UInt64(max(values.volumeAvailableCapacityForImportantUsage ?? 0, 0)))
        } catch {
            throw StorageError.writeFailed(library.path, error.localizedDescription)
        }
    }

    // MARK: - Thumbnails (ADR-0047)

    public func saveThumbnail(_ png: Data, for id: VirtualMachineID) async throws {
        guard let folder = [bundle(for: id), stagingBundle(for: id)].first(where: { exists($0.url) }) else {
            throw StorageError.noBundle(id)
        }
        do {
            try png.write(to: folder.thumbnail, options: .atomic)
        } catch {
            throw StorageError.writeFailed(folder.thumbnail.path, error.localizedDescription)
        }
    }

    public func thumbnail(of id: VirtualMachineID) async -> MachineThumbnail? {
        for folder in [bundle(for: id), stagingBundle(for: id)] {
            guard let png = try? Data(contentsOf: folder.thumbnail) else { continue }
            let date =
                (try? FileManager.default.attributesOfItem(atPath: folder.thumbnail.path)[.modificationDate] as? Date)
                ?? .distantPast
            return MachineThumbnail(png: png, takenAt: date)
        }
        return nil
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    // MARK: - Snapshots

    public func snapshots(of id: VirtualMachineID) async throws -> [SnapshotRecord] {
        let folder = bundle(for: id).snapshots
        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { !$0.lastPathComponent.hasPrefix(".") }
            .compactMap { try? SnapshotRecord.decode(Data(contentsOf: SnapshotFiles(url: $0).manifest)) }
            .sorted { $0.createdAt < $1.createdAt }
    }

    public func stageSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws {
        let bundle = bundle(for: id)
        let staged = bundle.stagedSnapshot(snapshot)
        do {
            try FileManager.default.createDirectory(at: staged.url, withIntermediateDirectories: true)
            try DiskImageFile.copy(bundle.rootDisk, to: staged.rootDisk)
            // A Linux machine that never booted has no variable store yet, and only macOS has auxiliary storage.
            for (file, copy) in [
                (bundle.variableStore, staged.variableStore), (bundle.auxiliaryStorage, staged.auxiliaryStorage),
            ] where FileManager.default.fileExists(atPath: file.path) {
                try DiskImageFile.copy(file, to: copy)
            }
            // The TPM's state goes with the disk it measured and sealed secrets for.
            if FileManager.default.fileExists(atPath: bundle.tpmState.path) {
                try FileManager.default.copyItem(at: bundle.tpmState, to: staged.tpmState)
            }
        } catch {
            await discardStagedSnapshot(snapshot, of: id)
            throw (error as? StorageError) ?? StorageError.writeFailed(staged.url.path, error.localizedDescription)
        }
    }

    public func commitSnapshot(_ record: SnapshotRecord, of id: VirtualMachineID) async throws {
        let bundle = bundle(for: id)
        let staged = bundle.stagedSnapshot(record.id)
        do {
            try record.encoded().write(to: staged.manifest, options: .atomic)
            try FileManager.default.moveItem(at: staged.url, to: bundle.snapshot(record.id).url)
        } catch {
            await discardStagedSnapshot(record.id, of: id)
            throw StorageError.writeFailed(staged.url.path, error.localizedDescription)
        }
    }

    public func discardStagedSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async {
        try? FileManager.default.removeItem(at: bundle(for: id).stagedSnapshot(snapshot).url)
    }

    public func deleteSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws {
        let files = bundle(for: id).snapshot(snapshot)
        guard FileManager.default.fileExists(atPath: files.url.path) else { throw StorageError.noSnapshot(snapshot) }
        do {
            try FileManager.default.removeItem(at: files.url)
        } catch {
            throw StorageError.writeFailed(files.url.path, error.localizedDescription)
        }
    }

    public func revert(_ id: VirtualMachineID, to snapshot: UUID) async throws {
        let bundle = bundle(for: id)
        let files = bundle.snapshot(snapshot)
        guard FileManager.default.fileExists(atPath: files.manifest.path) else {
            throw StorageError.noSnapshot(snapshot)
        }
        try DiskImageFile.replace(bundle.rootDisk, withCopyOf: files.rootDisk)
        if FileManager.default.fileExists(atPath: files.variableStore.path) {
            try DiskImageFile.replace(bundle.variableStore, withCopyOf: files.variableStore)
        } else {
            // The snapshot predates the first boot; the firmware creates a new store.
            try? FileManager.default.removeItem(at: bundle.variableStore)
        }
        if FileManager.default.fileExists(atPath: files.auxiliaryStorage.path) {
            try DiskImageFile.replace(bundle.auxiliaryStorage, withCopyOf: files.auxiliaryStorage)
        }
        if FileManager.default.fileExists(atPath: files.tpmState.path) {
            try Self.replaceFolder(bundle.tpmState, withCopyOf: files.tpmState)
        }
    }

    // The two folders are swapped in one step, so that `folder` is the old one or the copy whole, never neither.
    private static func replaceFolder(_ folder: URL, withCopyOf source: URL) throws {
        let incoming = folder.deletingLastPathComponent().appending(path: ".\(folder.lastPathComponent).incoming")
        try? FileManager.default.removeItem(at: incoming)
        guard copyfile(source.path, incoming.path, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_RECURSIVE)) == 0
        else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: incoming)
            throw StorageError.writeFailed(folder.path, reason)
        }
        let swapped =
            FileManager.default.fileExists(atPath: folder.path)
            ? renamex_np(incoming.path, folder.path, UInt32(RENAME_SWAP)) : rename(incoming.path, folder.path)
        guard swapped == 0 else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: incoming)
            throw StorageError.writeFailed(folder.path, reason)
        }
        try? FileManager.default.removeItem(at: incoming)
    }
}
