import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

// Libraries on any volume, machines offline while their volume is not attached, and moves between volumes (ADR-0159).
extension FileMachineStore {
    private static let volumesLogger = Logger(subsystem: "com.osmates.OSMates", category: "storage")

    public func libraryFolders() -> [URL] {
        [library] + folders.knownOthers()
    }

    // Counted from the last listing, which the library's listing makes first.
    public func volumes() async -> [MachineVolume] {
        folders.volumes(counting: folders.listedPlaces())
    }

    public func offlineMachines() async -> [OfflineMachine] {
        _ = folders.libraries()
        return folders.offline()
    }

    public func volume(of id: VirtualMachineID) async -> MachineVolume? {
        folders.volume(ofLibrary: folders.library(of: id))
    }

    public func libraryVolume(on volume: String?) async throws -> LibraryVolume {
        let folder = try folders.library(on: volume, making: false)
        guard folder != library else { return try await libraryVolume() }
        // The library is made at the first creation or move; until then its volume's root answers.
        let existing =
            FileManager.default.fileExists(atPath: folder.path) ? folder : folder.deletingLastPathComponent()
        do {
            return try self.volume(existing)
        } catch {
            throw StorageError.readFailed(existing.path, error.localizedDescription)
        }
    }

    public func moveSize(of id: VirtualMachineID) async throws -> UInt64 {
        let bundle = bundle(for: id)
        guard FileManager.default.fileExists(atPath: bundle.url.path) else { throw StorageError.noBundle(id) }
        return try BundleCopy(bundle.url, into: bundle.url).total
    }

    // The copy goes to `.<identifier>.moving` in the volume's library, then joins it by a rename. The volume's record
    // lists the machine before the rename, so a move cut after it finds the machine there; the old bundle goes to its
    // own volume's trash last. A copy that exists already is never overwritten.
    public func move(
        _ id: VirtualMachineID, to volume: String, progress: @escaping @Sendable (MoveProgress) -> Void
    ) async throws {
        let source = bundle(for: id)
        guard FileManager.default.fileExists(atPath: source.url.path) else { throw StorageError.noBundle(id) }
        var configuration: MachineConfiguration
        do {
            configuration = try MachineConfiguration.decode(Data(contentsOf: source.configuration))
        } catch {
            throw StorageError.readFailed(source.configuration.path, error.localizedDescription)
        }
        let target = try folders.library(on: volume, making: true)
        if target == library {
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        }
        let sourceLibrary = source.url.deletingLastPathComponent()
        guard target.standardizedFileURL != sourceLibrary.standardizedFileURL else {
            throw VolumeProblem.sameVolume(machine: configuration.name, volume: volumeName(of: target))
        }
        let destination = MachineBundle(library: target, id: id)
        guard !FileManager.default.fileExists(atPath: destination.url.path) else {
            throw StorageError.bundleExists(destination.url.path)
        }
        let moving = target.appending(path: Self.movingName(of: id), directoryHint: .isDirectory)
        try? trash.discard(moving)
        let copy = try BundleCopy(source.url, into: moving)
        let name = volumeName(of: target)
        let cancellation = Atomic(false)
        do {
            try await withTaskCancellationHandler {
                try await DiskImageFile.offThread {
                    try copy.run(volume: name, progress: progress) { cancellation.load(ordering: .relaxed) }
                }
            } onCancel: {
                cancellation.store(true, ordering: .relaxed)
            }
            try Task.checkCancellation()
            // Drive 1's copy of an ISO moves with the bundle (ADR-0204).
            if let disc = configuration.disc, source.holdsCopiedDisc(disc) {
                configuration.disc = destination.copiedDisc(named: disc.lastPathComponent)
                try configuration.encoded().write(to: MachineBundle(url: moving).configuration, options: .atomic)
            }
            try Self.setExcludedFromBackup(!backsUpMachines(), moving)
        } catch {
            discardCopy(moving)
            throw error
        }
        let targetVolume = target == library ? nil : volume
        folders.record(configuration, onVolume: targetVolume)
        guard rename(moving.path, destination.url.path) == 0 else {
            let reason = String(cString: strerror(errno))
            restoreRecord(of: configuration, in: sourceLibrary)
            discardCopy(moving)
            throw StorageError.writeFailed(destination.url.path, reason)
        }
        folders.place(id, in: target)
        do {
            try trash.discard(source.url)
        } catch {
            Self.volumesLogger.error(
                "\(source.url.path, privacy: .public) stays beside its copy in \(target.path, privacy: .public): \(String(describing: error), privacy: .public)"
            )
        }
    }

    // The record goes back to the library the bundle stays in.
    private func restoreRecord(of configuration: MachineConfiguration, in sourceLibrary: URL) {
        let volume =
            sourceLibrary == library ? nil : folders.libraries().first { $0.url == sourceLibrary }?.volume?.id
        folders.record(configuration, onVolume: volume)
    }

    private func discardCopy(_ moving: URL) {
        do {
            try trash.discard(moving)
        } catch {
            Self.volumesLogger.error(
                "A move's copy stays at \(moving.path, privacy: .public): \(String(describing: error), privacy: .public)"
            )
        }
    }

    private func volumeName(of library: URL) -> String {
        (try? URL(filePath: library.path).resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName)
            ?? library.path
    }
}
