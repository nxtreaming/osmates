import Foundation
import OSMatesApplication
import OSMatesDomain
import os

public struct FileMachineStore: MachineStore {
    public static var defaultLibrary: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates/Machines", directoryHint: .isDirectory)
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "storage")

    public let library: URL
    public let guestAgent: URL?

    public init(library: URL = Self.defaultLibrary, guestAgent: URL? = nil) {
        self.library = library
        self.guestAgent = guestAgent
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
        let staging = MachineBundle(
            url: library.appending(path: ".\(configuration.id).creating", directoryHint: .isDirectory))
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
            // A machine that never booted has no variable store yet.
            if FileManager.default.fileExists(atPath: bundle.variableStore.path) {
                try DiskImageFile.copy(bundle.variableStore, to: staged.variableStore)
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
    }
}
