import Foundation
import OSMatesApplication
import OSMatesDomain
import os

/// The machine library on disk: one `<identifier>.osmate` folder per machine (ADR-0014).
public struct FileMachineStore: MachineStore {
    public static var defaultLibrary: URL {
        URL.applicationSupportDirectory.appending(path: "OSMates/Machines", directoryHint: .isDirectory)
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "storage")

    public let library: URL

    public init(library: URL = Self.defaultLibrary) {
        self.library = library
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
            try SeedImage.write(seed, to: staging.seed)
            try configuration.encoded().write(to: staging.configuration, options: .atomic)
            try FileManager.default.moveItem(at: staging.url, to: bundle.url)
        } catch {
            try? FileManager.default.removeItem(at: staging.url)
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(bundle.url.path, error.localizedDescription)
        }
        return bundle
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
}
