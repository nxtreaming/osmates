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

    public func create(_ configuration: MachineConfiguration, rootDiskFrom baseImage: URL, seed: CloudInitSeed)
        async throws -> MachineBundle
    {
        let bundle = bundle(for: configuration.id)
        guard !FileManager.default.fileExists(atPath: bundle.url.path) else {
            throw StorageError.bundleExists(bundle.url.path)
        }
        // The bundle is assembled under a hidden name and renamed into place, so it appears whole or not at all.
        let staging = stagingBundle(configuration.id)
        do {
            try? FileManager.default.removeItem(at: staging.url)
            try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: true)
            try DiskImageFile.clone(baseImage, to: staging.rootDisk, size: configuration.diskSize)
            try SeedImage.write(seed, guestAgent: guestAgent, to: staging.seed)
            try configuration.encoded().write(to: staging.configuration, options: .atomic)
            try FileManager.default.moveItem(at: staging.url, to: bundle.url)
        } catch {
            try? FileManager.default.removeItem(at: staging.url)
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(bundle.url.path, error.localizedDescription)
        }
        return bundle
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
        let staging = stagingBundle(configuration.id)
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

    public func stage(_ configuration: MachineConfiguration) async throws -> MachineBundle {
        guard !FileManager.default.fileExists(atPath: bundle(for: configuration.id).url.path) else {
            throw StorageError.bundleExists(bundle(for: configuration.id).url.path)
        }
        let staging = stagingBundle(configuration.id)
        do {
            try? FileManager.default.removeItem(at: staging.url)
            try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: true)
            try DiskImageFile.create(staging.rootDisk, size: configuration.diskSize)
            try configuration.encoded().write(to: staging.configuration, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: staging.url)
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(staging.url.path, error.localizedDescription)
        }
        return staging
    }

    public func stageWindows(
        _ configuration: MachineConfiguration, firmware: UEFIFirmware, installationMedia: URL,
        answerFile: WindowsAnswerFile
    ) async throws -> MachineBundle {
        let staging = try await stage(configuration)
        do {
            try DiskImageFile.copy(firmware.code, to: staging.firmwareCode)
            // Secure Boot trusts the machine's own platform key and Microsoft's certificates (ADR-0025).
            var variables = try FirmwareVariableStore(image: Data(contentsOf: firmware.variables))
            variables.enrollSecureBoot(
                platformKey: try PlatformKey.certificate(commonName: "OSMates Platform Key \(configuration.id)"))
            try variables.image().write(to: staging.variableStore)
            try FileManager.default.createDirectory(at: staging.tpmState, withIntermediateDirectories: true)
            try DiskImageFile.copy(installationMedia, to: staging.installationMedia)
            let (agent, drivers) = (windowsGuestAgent, windowsDrivers)
            try DiscImage.write(to: staging.answerFile, volumeName: WindowsAnswerFile.volumeName) { folder in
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
            try? FileManager.default.removeItem(at: staging.url)
            if let error = error as? StorageError { throw error }
            let reason: String
            switch error {
            case let error as DiscImageError: reason = error.reason
            case let error as PlatformKey.Failure: reason = error.reason
            case let error as FirmwareVariableStoreError: reason = error.description
            default: reason = error.localizedDescription
            }
            throw StorageError.writeFailed(staging.url.path, reason)
        }
        return staging
    }

    public func commitStaged(_ id: VirtualMachineID) async throws {
        let staging = stagingBundle(id)
        // What only the installation read stays out of the library, the answer file's password with it.
        for file in [staging.installationMedia, staging.answerFile] {
            try? FileManager.default.removeItem(at: file)
        }
        do {
            try FileManager.default.moveItem(at: staging.url, to: bundle(for: id).url)
        } catch {
            throw StorageError.writeFailed(bundle(for: id).url.path, error.localizedDescription)
        }
    }

    public func discardStaged(_ id: VirtualMachineID) async {
        try? FileManager.default.removeItem(at: stagingBundle(id).url)
    }

    public func console(of spec: VirtualMachineSpec) -> String {
        guard let log = spec.serialConsoleLog, let contents = try? Data(contentsOf: log) else { return "" }
        return String(decoding: contents, as: UTF8.self)
    }

    private func stagingBundle(_ id: VirtualMachineID) -> MachineBundle {
        MachineBundle(url: library.appending(path: ".\(id).creating", directoryHint: .isDirectory))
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
            do {
                try? FileManager.default.removeItem(at: bundle.tpmState)
                try FileManager.default.copyItem(at: files.tpmState, to: bundle.tpmState)
            } catch {
                throw StorageError.writeFailed(bundle.tpmState.path, error.localizedDescription)
            }
        }
    }
}
