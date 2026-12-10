import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

// The library's reads on the input path (ADR-0074 point 16).
let inputPathSignposter = OSSignposter(subsystem: "com.osmates.OSMates", category: "input-path")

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
    // Where deleted machines, snapshots and disks go, in each library (ADR-0053, ADR-0159).
    public let trash: LibraryTrash
    let volume: @Sendable (URL) throws -> LibraryVolume
    public let sshConfiguration: URL
    // The startup volume's library and every other volume's (ADR-0159).
    let folders: LibraryFolders
    // Whether bundles go into Time Machine, which a library that comes back gets (ADR-0124, ADR-0159).
    let backsUpMachines: @Sendable () -> Bool
    // A test puts a script in a tool's place (ADR-0244).
    var tools = StorageTools()

    // `volume` reads the space of the volume that holds a folder.
    public init(
        library: URL = Self.defaultLibrary, sshConfiguration: URL, guestAgent: URL? = nil,
        windowsGuestAgent: URL? = nil, windowsDrivers: URL? = nil,
        volume: @escaping @Sendable (URL) throws -> LibraryVolume = Self.volume(holding:),
        volumes: any HostVolumes = SystemVolumes(),
        backsUpMachines: @escaping @Sendable () -> Bool = { false },
        removeTrashed: @escaping @Sendable (URL) throws -> Void = LibraryTrash.removeItem
    ) {
        self.library = library
        self.guestAgent = guestAgent
        self.windowsGuestAgent = windowsGuestAgent
        self.windowsDrivers = windowsDrivers
        self.sshConfiguration = sshConfiguration
        self.volume = volume
        self.backsUpMachines = backsUpMachines
        let folders = LibraryFolders(startup: library, host: volumes)
        self.folders = folders
        trash = LibraryTrash(library: library, remove: removeTrashed, others: { folders.attachedOthers })
    }

    // The volume of the folder's nearest existing parent: a snapshot's folder does not exist before its save. Its
    // space for important use counts what macOS expects to purge; its free space, statfs's f_bavail as the worker
    // reads it, does not (ADR-0073).
    public static func volume(holding folder: URL) throws -> LibraryVolume {
        let existing = nearestExisting(folder)
        let values = try existing.resourceValues(forKeys: [
            .volumeLocalizedNameKey, .volumeAvailableCapacityForImportantUsageKey,
        ])
        return LibraryVolume(
            name: values.volumeLocalizedName ?? existing.path,
            available: UInt64(max(values.volumeAvailableCapacityForImportantUsage ?? 0, 0)),
            free: try free(at: existing))
    }

    // Without the capacity for important use, which macOS works out slowly: osmatesd reads it every 15 seconds
    // (ADR-0110).
    public static func freeSpace(holding folder: URL) throws -> VolumeSpace {
        let existing = nearestExisting(folder)
        let values = try existing.resourceValues(forKeys: [.volumeLocalizedNameKey])
        return VolumeSpace(name: values.volumeLocalizedName ?? existing.path, free: try free(at: existing))
    }

    // A new URL: one keeps the values it read until its run loop turns, and osmatesd's never does.
    private static func nearestExisting(_ folder: URL) -> URL {
        var existing = folder
        while !FileManager.default.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
            existing = existing.deletingLastPathComponent()
        }
        return URL(filePath: existing.path)
    }

    private static func free(at folder: URL) throws -> UInt64 {
        var status = statfs()
        guard statfs(folder.path, &status) == 0 else {
            throw StorageError.readFailed(folder.path, String(cString: strerror(errno)))
        }
        return status.f_bavail * UInt64(status.f_bsize)
    }

    // Each attached library's bundles. A bundle counts only under its identifier's name, in the library that holds that
    // identifier: the one it was last found or put in, else the one whose record lists it, else the first. A copy
    // elsewhere, as Finder's Duplicate or a copy onto another volume makes, is left alone, and a machine whose library
    // is not attached is offline whatever copy another has (ADR-0159).
    public func machines() async throws -> [MachineConfiguration] {
        let interval = inputPathSignposter.beginInterval("library", id: inputPathSignposter.makeSignpostID(), "list")
        defer { inputPathSignposter.endInterval("library", interval) }
        let libraries = folders.libraries()
        let attached = Set(libraries.map(\.url))
        cleanUpReturning()
        var found: [VirtualMachineID: [(library: URL, configuration: MachineConfiguration)]] = [:]
        var order: [VirtualMachineID] = []
        for library in libraries {
            let entries =
                (try? FileManager.default.contentsOfDirectory(at: library.url, includingPropertiesForKeys: nil)) ?? []
            for url in entries where url.pathExtension == MachineBundle.pathExtension {
                let configuration: MachineConfiguration
                do {
                    configuration = try MachineConfiguration.decode(
                        Data(contentsOf: MachineBundle(url: url).configuration))
                } catch {
                    Self.skipping(url, error)
                    continue
                }
                guard
                    url.lastPathComponent
                        == MachineBundle(library: library.url, id: configuration.id).url.lastPathComponent
                else {
                    Self.leaving(url, "its name is not its machine's identifier, as a copy's")
                    continue
                }
                if found[configuration.id] == nil {
                    order.append(configuration.id)
                }
                found[configuration.id, default: []].append((library.url, configuration))
            }
        }
        var machines: [MachineConfiguration] = []
        var places: [VirtualMachineID: URL] = [:]
        for id in order {
            guard let candidates = found[id] else { continue }
            let owner = folders.library(of: id)
            let chosen: (library: URL, configuration: MachineConfiguration)
            if let held = candidates.first(where: { $0.library == owner }) {
                chosen = held
            } else if folders.recordedVolume(of: id) != nil, !attached.contains(owner) {
                for candidate in candidates {
                    Self.leaving(
                        MachineBundle(library: candidate.library, id: id).url,
                        "a copy of a machine whose own library is not attached")
                }
                continue
            } else {
                chosen = candidates[0]
            }
            for candidate in candidates where candidate.library != chosen.library {
                Self.leaving(
                    MachineBundle(library: candidate.library, id: id).url,
                    "a copy of the machine OSMates lists in \(chosen.library.path)")
            }
            machines.append(chosen.configuration)
            places[id] = chosen.library
        }
        folders.setListed(places)
        folders.remember(
            Dictionary(grouping: machines, by: { places[$0.id] ?? library }).filter { $0.key != library })
        return machines.sorted { $0.name < $1.name }
    }

    private static func leaving(_ url: URL, _ reason: String) {
        logger.notice("Leaving \(url.path, privacy: .public): \(reason, privacy: .public)")
    }

    // A machine started from a spec file has no bundle; one copied under another machine's identifier is not this one.
    public func machine(_ id: VirtualMachineID) async throws -> MachineConfiguration? {
        let interval = inputPathSignposter.beginInterval("library", id: inputPathSignposter.makeSignpostID(), "machine")
        defer { inputPathSignposter.endInterval("library", interval) }
        let bundle = bundle(for: id)
        let configuration: MachineConfiguration
        do {
            configuration = try MachineConfiguration.decode(Data(contentsOf: bundle.configuration))
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        } catch {
            Self.skipping(bundle.url, error)
            return nil
        }
        return configuration.id == id ? configuration : nil
    }

    // One unreadable bundle must not hide the others.
    private static func skipping(_ bundle: URL, _ error: any Error) {
        logger.error("Skipping \(bundle.path, privacy: .public): \(String(describing: error), privacy: .public)")
    }

    public func writeSeed(_ seed: CloudInitSeed, for id: VirtualMachineID) async throws {
        let bundle = bundle(for: id)
        guard FileManager.default.fileExists(atPath: bundle.url.path) else { throw StorageError.noBundle(id) }
        // hdiutil adds .iso to an output name that lacks it.
        let staged = bundle.url.appending(path: ".new-\(bundle.seed.lastPathComponent)")
        do {
            try? FileManager.default.removeItem(at: staged)
            try await SeedImage.write(seed, guestAgent: guestAgent, to: staged, hdiutil: tools.hdiutil)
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
        defer { folders.forget(id) }
        // The machine's key and pin go when the delete returns, not when the trash empties (ADR-0056), and so do its
        // security key's passkeys (ADR-0199).
        for secret in [bundle.sshFolder, bundle.securityKey] where exists(secret) {
            do {
                try FileManager.default.removeItem(at: secret)
            } catch {
                throw StorageError.writeFailed(secret.path, error.localizedDescription)
            }
        }
        try trash.discard(bundle.url)
    }

    public func removeSecurityKey(of id: VirtualMachineID) async throws {
        let file = bundle(for: id).securityKey
        guard exists(file) else { return }
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            throw StorageError.writeFailed(file.path, error.localizedDescription)
        }
    }

    public func bundle(for id: VirtualMachineID) -> MachineBundle {
        MachineBundle(library: folders.library(of: id), id: id)
    }

    public func volumeIdentifier(of id: VirtualMachineID) async throws -> String? {
        let url = bundle(for: id).url
        do {
            return try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        } catch {
            throw StorageError.readFailed(url.path, error.localizedDescription)
        }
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

    // Every file but the machine identifier, which the engine makes anew unless the clone keeps it (ADR-0176), and the
    // snapshots, logs, seed and user-data, which a new instance does not run again (ADR-0090).
    public func clone(
        _ configuration: MachineConfiguration, from source: VirtualMachineID, files: SnapshotFiles?,
        seed: MachineSeed?, outOfBackups: Bool
    ) async throws -> MachineBundle {
        let original = bundle(for: source)
        // Beside its source, where its files clone (ADR-0159).
        folders.place(configuration.id, in: original.url.deletingLastPathComponent())
        let bundle = bundle(for: configuration.id)
        let staging = stagingBundle(for: configuration.id)
        do {
            try? trash.discard(staging.url)
            try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: false)
            if outOfBackups {
                try Self.setExcludedFromBackup(true, staging.url)
            }
            let copies: [(URL, URL)] = [
                (files?.rootDisk ?? original.rootDisk, staging.rootDisk),
                (files?.variableStore ?? original.variableStore, staging.variableStore),
                (files?.auxiliaryStorage ?? original.auxiliaryStorage, staging.auxiliaryStorage),
                (original.hardwareModel, staging.hardwareModel),
                // A snapshot's firmware goes with the disk and the TPM state it measured (ADR-0172).
                (
                    files.map { exists($0.firmwareCode) ? $0.firmwareCode : original.firmwareCode }
                        ?? original.firmwareCode,
                    staging.firmwareCode
                ),
            ]
            let dataDisks = Self.dataDiskNumbers.map { number in
                (files?.dataDisk(number) ?? original.dataDisk(number), staging.dataDisk(number))
            }
            for (file, copy) in copies + dataDisks where FileManager.default.fileExists(atPath: file.path) {
                try DiskImageFile.copy(file, to: copy)
            }
            let tpm = files?.tpmState ?? original.tpmState
            if FileManager.default.fileExists(atPath: tpm.path) {
                try FileManager.default.copyItem(at: tpm, to: staging.tpmState)
            }
            let clock = files?.realTimeClock ?? original.realTimeClock
            if FileManager.default.fileExists(atPath: clock.path) {
                try FileManager.default.copyItem(at: clock, to: staging.realTimeClock)
            }
            if configuration.origin?.keptIdentifier == true {
                guard let identifier = machineIdentifier(of: source) else {
                    throw StorageError.readFailed(original.machineIdentifier.path, "there is no machine identifier")
                }
                try identifier.write(to: staging.machineIdentifier, options: .withoutOverwriting)
            }
            if let seed {
                try await SeedImage.write(seed, guestAgent: guestAgent, to: staging.seed, hdiutil: tools.hdiutil)
            }
            try configuration.encoded().write(to: staging.configuration, options: .atomic)
            try FileManager.default.moveItem(at: staging.url, to: bundle.url)
        } catch {
            try? trash.discard(staging.url)
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(bundle.url.path, error.localizedDescription)
        }
        return bundle
    }

    public static let largestIdentifier = 4 << 10

    public func machineIdentifier(of id: VirtualMachineID) -> Data? {
        let descriptor = open(
            bundle(for: id).machineIdentifier.path(percentEncoded: false),
            O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
            (1...Self.largestIdentifier).contains(Int(status.st_size)),
            let data = try? handle.read(upToCount: Self.largestIdentifier + 1),
            (1...Self.largestIdentifier).contains(data.count)
        else { return nil }
        return data
    }

    // MARK: - Creations (ADR-0047)

    public func stagingBundle(for id: VirtualMachineID) -> MachineBundle {
        MachineBundle(url: folders.library(of: id).appending(path: ".\(id).creating", directoryHint: .isDirectory))
    }

    // In the library on the volume its request names, which its first creation on that volume makes (ADR-0159).
    public func beginCreation(_ creation: MachineCreation, outOfBackups: Bool) async throws {
        let target = try folders.library(on: creation.request.volume, making: true)
        if target == library {
            try makeStartupLibrary()
        }
        folders.place(creation.id, in: target)
        let staging = stagingBundle(for: creation.id)
        guard !exists(bundle(for: creation.id).url) else {
            throw StorageError.bundleExists(bundle(for: creation.id).url.path)
        }
        // An imported machine's identifier is its system UUID, so a creation under it may be another's (ADR-0117).
        guard !exists(staging.creationRecord) else { throw StorageError.bundleExists(staging.url.path) }
        do {
            try? FileManager.default.removeItem(at: staging.url)
            try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: false)
            // The rename into the library keeps the folder, and the exclusion with it (ADR-0124 point 6).
            if outOfBackups {
                try Self.setExcludedFromBackup(true, staging.url)
            }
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

    // Each attached library's; a creation on a volume that is not attached is not listed until the volume is back.
    public func creations() async throws -> [MachineCreation] {
        var creations: [MachineCreation] = []
        var places: [VirtualMachineID: URL] = [:]
        for library in folders.libraries() {
            let entries =
                (try? FileManager.default.contentsOfDirectory(at: library.url, includingPropertiesForKeys: nil)) ?? []
            for url in entries where url.lastPathComponent.hasPrefix(".") && url.pathExtension == "creating" {
                let record = MachineBundle(url: url).creationRecord
                guard exists(record) else { continue }
                do {
                    let creation = try MachineCreation.decode(Data(contentsOf: record))
                    guard places[creation.id] == nil else {
                        Self.leaving(url, "a copy of the creation \(creation.id)")
                        continue
                    }
                    places[creation.id] = library.url
                    creations.append(creation)
                } catch {
                    Self.logger.error(
                        "Skipping \(record.path, privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }
        }
        folders.setPlaces(places)
        return creations.sorted { $0.startedAt < $1.startedAt }
    }

    public func stage(
        _ configuration: MachineConfiguration, rootDiskFrom baseImage: URL, seed: MachineSeed, firmware: UEFIFirmware?
    ) async throws {
        let staging = try prepareStaging(for: configuration)
        let written = [
            staging.rootDisk, staging.seed, staging.configuration, staging.firmwareCode, staging.variableStore,
        ]
        do {
            discard(written, of: staging)
            try DiskImageFile.clone(baseImage, to: staging.rootDisk, size: configuration.diskSize)
            try Self.write(firmware, into: staging)
            try await SeedImage.write(seed, guestAgent: guestAgent, to: staging.seed, hdiutil: tools.hdiutil)
            try configuration.encoded().write(to: staging.configuration, options: .atomic)
        } catch {
            abandon(staging, written: written)
            if let error = error as? StorageError { throw error }
            if let problem = error as? WindowsMediaProblem { throw problem }
            throw StorageError.writeFailed(staging.url.path, error.localizedDescription)
        }
    }

    // The machine keeps the firmware it was made with, whose digest its saved states record (ADR-0064).
    private static func write(_ firmware: UEFIFirmware?, into staging: MachineBundle) throws {
        guard let firmware else { return }
        try DiskImageFile.copy(firmware.code, to: staging.firmwareCode)
        try DiskImageFile.copy(firmware.variables, to: staging.variableStore)
        // The cache keeps its template read-only; the firmware writes the machine's own.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: staging.variableStore.path)
    }

    public func stageInstalledByHand(_ configuration: MachineConfiguration, firmware: UEFIFirmware?) async throws {
        let staging = try prepareStaging(for: configuration)
        let written = [
            staging.rootDisk, staging.agentDisc, staging.configuration, staging.firmwareCode, staging.variableStore,
        ]
        do {
            discard(written, of: staging)
            try DiskImageFile.create(staging.rootDisk, size: configuration.diskSize)
            try Self.write(firmware, into: staging)
            try await writeAgentDisc(to: staging.agentDisc)
            try configuration.encoded().write(to: staging.configuration, options: .atomic)
        } catch {
            abandon(staging, written: written)
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(
                staging.url.path, (error as? DiscImageError)?.reason ?? error.localizedDescription)
        }
    }

    public func stage(_ configuration: MachineConfiguration) async throws -> MachineBundle {
        let staging = try prepareStaging(for: configuration)
        do {
            try? trash.discard(staging.rootDisk)
            try DiskImageFile.create(staging.rootDisk, size: configuration.diskSize)
            try configuration.encoded().write(to: staging.configuration, options: .atomic)
        } catch {
            abandon(staging, written: [staging.rootDisk, staging.configuration])
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(staging.url.path, error.localizedDescription)
        }
        return staging
    }

    public func stagedConfiguration(of id: VirtualMachineID) async throws -> MachineConfiguration {
        let file = stagingBundle(for: id).configuration
        do {
            return try MachineConfiguration.decode(Data(contentsOf: file))
        } catch {
            throw StorageError.readFailed(file.path, error.localizedDescription)
        }
    }

    public func updateStaged(_ configuration: MachineConfiguration) async throws {
        let staging = stagingBundle(for: configuration.id)
        guard FileManager.default.fileExists(atPath: staging.configuration.path) else {
            throw StorageError.noBundle(configuration.id)
        }
        do {
            try configuration.encoded().write(to: staging.configuration, options: .atomic)
        } catch {
            throw StorageError.writeFailed(staging.configuration.path, error.localizedDescription)
        }
    }

    private func prepareStaging(for configuration: MachineConfiguration) throws -> MachineBundle {
        guard !exists(bundle(for: configuration.id).url) else {
            throw StorageError.bundleExists(bundle(for: configuration.id).url.path)
        }
        let staging = stagingBundle(for: configuration.id)
        do {
            if staging.url.deletingLastPathComponent() == library {
                try makeStartupLibrary()
            }
            try FileManager.default.createDirectory(at: staging.url, withIntermediateDirectories: false)
        } catch CocoaError.fileWriteFileExists {
        } catch {
            throw StorageError.writeFailed(staging.url.path, error.localizedDescription)
        }
        return staging
    }

    // A creation keeps its record and what it was handed, for Resume; a staging bundle without a record goes.
    private func abandon(_ staging: MachineBundle, written: [URL]) {
        guard exists(staging.creationRecord) else {
            try? trash.discard(staging.url)
            return
        }
        discard(written, of: staging)
    }

    // Disk images and installation files go through the trash (ADR-0053); small files, the answer file's password
    // among them, go at once.
    private func discard(_ files: [URL], of bundle: MachineBundle) {
        let large =
            [bundle.rootDisk, bundle.auxiliaryStorage, bundle.installationMedia, bundle.restoreImage]
            + Self.dataDiskNumbers.map(bundle.dataDisk)
        for file in files {
            if large.contains(file) {
                try? trash.discard(file)
            } else {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    public func stageWindows(
        _ configuration: MachineConfiguration, firmware: UEFIFirmware, answerFile: WindowsAnswerFile,
        clock: RealTimeClockOffset
    )
        async throws -> MachineBundle
    {
        let staging = try await stage(configuration)
        let written = [
            staging.rootDisk, staging.configuration, staging.firmwareCode, staging.variableStore, staging.tpmState,
            staging.realTimeClock, staging.answerFile,
        ]
        guard exists(staging.installationMedia) else {
            abandon(staging, written: written)
            throw StorageError.writeFailed(staging.installationMedia.path, "the installation media was not received")
        }
        let bootImage = WindowsInstallation.setupBootImage
        do {
            discard(Array(written.dropFirst(2)), of: staging)
            try DiskImageFile.copy(firmware.code, to: staging.firmwareCode)
            var variables = try FirmwareVariableStore(image: Data(contentsOf: firmware.variables))
            variables.enrollSecureBoot()
            variables.bootNext(WindowsInstallation.setup, number: WindowsInstallation.setupOption)
            try variables.image().write(to: staging.variableStore)
            try FileManager.default.createDirectory(at: staging.tpmState, withIntermediateDirectories: false)
            try clock.encoded.write(to: staging.realTimeClock, options: .atomic)
            let (agent, drivers, diskutil) = (windowsGuestAgent, windowsDrivers, tools.diskutil)
            // The answer disc boots Setup as the media would without its key (ADR-0051).
            try await DiscImage.write(
                to: staging.answerFile, volumeName: WindowsAnswerFile.volumeName,
                bootImage: WindowsInstallation.setupBootImage, hdiutil: tools.hdiutil
            ) { folder in
                try await MountedImage.copy(
                    WindowsInstallation.setupFiles, from: staging.installationMedia, to: folder, diskutil: diskutil)
                guard FileManager.default.fileExists(atPath: folder.appending(path: bootImage).path) else {
                    throw WindowsMediaProblem.missingSetupFile(bootImage)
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
            if let problem = error as? WindowsMediaProblem { throw problem }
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

    public func stageLinuxInstall(
        _ configuration: MachineConfiguration, media: URL, answers: InstallerAnswers, seed: CloudInitSeed,
        firmware: UEFIFirmware?
    ) async throws -> MachineBundle {
        let staging = try await stage(configuration)
        let written = [
            staging.rootDisk, staging.configuration, staging.answerFile, staging.seed, staging.firmwareCode,
            staging.variableStore,
        ]
        do {
            discard([staging.answerFile, staging.seed, staging.firmwareCode, staging.variableStore], of: staging)
            try Self.write(firmware, into: staging)
            // A copy cut by a full volume never stands as the media.
            if !exists(staging.installationMedia) {
                let incoming = staging.url.appending(path: ".\(staging.installationMedia.lastPathComponent).incoming")
                try? FileManager.default.removeItem(at: incoming)
                try DiskImageFile.copy(media, to: incoming)
                try FileManager.default.moveItem(at: incoming, to: staging.installationMedia)
            }
            let agent = guestAgent
            try await DiscImage.write(
                to: staging.answerFile, volumeName: answers.volumeName, hdiutil: tools.hdiutil
            ) { folder in
                for (name, text) in answers.files {
                    try Data(text.utf8).write(to: folder.appending(path: name))
                }
                if let agent {
                    try FileManager.default.copyItem(
                        at: agent, to: folder.appending(path: InstallerAnswers.agentFileName))
                }
            }
            try await SeedImage.write(seed, guestAgent: guestAgent, to: staging.seed, hdiutil: tools.hdiutil)
        } catch {
            abandon(staging, written: written)
            if let error = error as? StorageError { throw error }
            let reason = (error as? DiscImageError)?.reason ?? error.localizedDescription
            throw StorageError.writeFailed(staging.url.path, reason)
        }
        return staging
    }

    // MARK: - Imports (ADR-0117)

    // The disc stays in the bundle for the machine's life, so a saved state always finds the one it was saved with. A
    // macOS machine's platform files, like every disk, come from the import's child (ADR-0147).
    public func stageImport(_ configuration: MachineConfiguration, windows: WindowsImportFirmware?) async throws
        -> MachineBundle
    {
        let staging = try await stage(configuration)
        let written =
            [
                staging.rootDisk, staging.configuration, staging.firmwareCode, staging.variableStore, staging.tpmState,
                staging.realTimeClock, staging.agentDisc, staging.hardwareModel, staging.machineIdentifier,
                staging.auxiliaryStorage,
            ] + Self.dataDiskNumbers.map(staging.dataDisk)
        do {
            discard(Array(written.dropFirst(2)), of: staging)
            if let windows {
                try DiskImageFile.copy(windows.firmware.code, to: staging.firmwareCode)
                var variables = try FirmwareVariableStore(image: Data(contentsOf: windows.firmware.variables))
                variables.enrollSecureBoot()
                variables.bootFirst(.windowsBootManager(windows.boot), number: 0)
                try variables.image().write(to: staging.variableStore)
                // An empty folder: libtpms makes a new TPM at the first start.
                try FileManager.default.createDirectory(at: staging.tpmState, withIntermediateDirectories: false)
                try windows.clock.encoded.write(to: staging.realTimeClock, options: .atomic)
            }
            if configuration.operatingSystem != .macOS {
                try await writeAgentDisc(to: staging.agentDisc)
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

    // disk-2.img to disk-16.img (ADR-0147 point 7).
    static let dataDiskNumbers = 2...(1 + DataDisk.most)

    // This build's agents and the scripts, volume OSMATES.
    func writeAgentDisc(to iso: URL) async throws {
        let (agent, linuxAgent) = (windowsGuestAgent, guestAgent)
        try await DiscImage.write(to: iso, volumeName: AgentDisc.volumeName, hdiutil: tools.hdiutil) { folder in
            if let agent {
                try FileManager.default.copyItem(at: agent, to: folder.appending(path: AgentDisc.agentFileName))
            }
            if let linuxAgent {
                try FileManager.default.copyItem(
                    at: linuxAgent, to: folder.appending(path: AgentDisc.linuxAgentFileName))
            }
            for (name, contents) in AgentDisc.scripts {
                try contents.write(to: folder.appending(path: name))
            }
        }
    }

    // Built in osmatesd's temporary folder and copied into the descriptor: osmatesd never opens the person's path.
    public func writeAgentDisc(into file: FileHandle) async throws {
        let iso = FileManager.default.temporaryDirectory.appending(path: "osmates-preparation-\(UUID().uuidString).iso")
        defer { try? FileManager.default.removeItem(at: iso) }
        do {
            try await writeAgentDisc(to: iso)
            let contents = try Data(contentsOf: iso)
            try file.truncate(atOffset: 0)
            try file.write(contentsOf: contents)
            try file.synchronize()
        } catch let error as DiscImageError {
            throw StorageError.writeFailed(AgentDisc.defaultSaveName, error.reason)
        } catch {
            throw StorageError.writeFailed(AgentDisc.defaultSaveName, error.localizedDescription)
        }
    }

    // By the path the descriptor has, against the library's real path, both in the kernel's form. A file with another
    // name is also in it when one of the library's files is that file: F_GETPATH gives a hard link's last looked-up
    // name.
    // Every attached library's (ADR-0159).
    public func isInLibrary(_ file: HandedFile) -> Bool {
        folders.libraries().contains { isIn(file, library: $0.url) }
    }

    private func isIn(_ file: HandedFile, library: URL) -> Bool {
        let descriptor = file.handle.fileDescriptor
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0,
            let root = realpath(library.path(percentEncoded: false), nil)
        else { return false }
        defer { Darwin.free(root) }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        if path.hasPrefix(String(cString: root) + "/") { return true }
        var handed = stat()
        guard fstat(descriptor, &handed) == 0, handed.st_nlink > 1 else { return false }
        let files = FileManager.default.enumerator(
            at: URL(filePath: String(cString: root), directoryHint: .isDirectory), includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            var status = stat()
            if lstat(url.path, &status) == 0, status.st_dev == handed.st_dev, status.st_ino == handed.st_ino {
                return true
            }
        }
        return false
    }

    // The person's user-data is theirs alone to read (ADR-0090).
    public func writeUserData(_ userData: GuestUserData, for id: VirtualMachineID) async throws {
        let file = stagingBundle(for: id).userData
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard descriptor >= 0 else { throw StorageError.writeFailed(file.path, String(cString: strerror(errno))) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: userData.content)
            try handle.synchronize()
        } catch {
            throw StorageError.writeFailed(file.path, error.localizedDescription)
        }
    }

    // The machine's bundle's, or its staging bundle's while it is made; read again by the rules it was taken by.
    public func userData(of id: VirtualMachineID) async throws -> GuestUserData? {
        guard let file = [bundle(for: id).userData, stagingBundle(for: id).userData].first(where: exists) else {
            return nil
        }
        let content: Data
        do {
            content = try Data(contentsOf: file)
        } catch {
            throw StorageError.readFailed(file.path, error.localizedDescription)
        }
        do {
            return try GuestUserData(content: content)
        } catch {
            throw StorageError.readFailed(file.path, MachineRequestProblem(.userData, error).description)
        }
    }

    // Theirs alone to read too, and only while the machine is made (ADR-0215).
    public func writePasswordHash(_ hash: String, for id: VirtualMachineID) async throws {
        let file = stagingBundle(for: id).passwordHash
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard descriptor >= 0 else { throw StorageError.writeFailed(file.path, String(cString: strerror(errno))) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Data(hash.utf8))
            try handle.synchronize()
        } catch {
            throw StorageError.writeFailed(file.path, error.localizedDescription)
        }
    }

    public func passwordHash(of id: VirtualMachineID) async throws -> String? {
        let file = stagingBundle(for: id).passwordHash
        guard exists(file) else { return nil }
        do {
            return try String(contentsOf: file, encoding: .utf8)
        } catch {
            throw StorageError.readFailed(file.path, error.localizedDescription)
        }
    }

    // The record, the configuration and the files the creation was handed stay.
    public func restageInstall(_ id: VirtualMachineID) async throws {
        let staging = stagingBundle(for: id)
        guard exists(staging.creationRecord) else { throw StorageError.noBundle(id) }
        discard(
            [
                staging.rootDisk, staging.auxiliaryStorage, staging.hardwareModel, staging.machineIdentifier,
                staging.variableStore, staging.firmwareCode, staging.tpmState, staging.realTimeClock,
                staging.answerFile, staging.serialLog, staging.thumbnail,
            ], of: staging)
    }

    public func discardInstallationFile(_ id: VirtualMachineID) async throws {
        try await restageInstall(id)
        let staging = stagingBundle(for: id)
        discard([staging.installationMedia, staging.restoreImage].filter(exists), of: staging)
    }

    public func discardCopiedDisc(_ disc: URL) async {
        do {
            try trash.discard(disc)
        } catch {
            Self.logger.error(
                "\(disc.path, privacy: .public) stays: \(String(describing: error), privacy: .public)")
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
        // The answer file's password, a Linux password's hash and the install worker's lock stay out of the library
        // (ADR-0063, ADR-0215).
        discard(
            [
                bundle.installationMedia, bundle.answerFile, bundle.restoreImage, bundle.creationRecord,
                bundle.workerLock, bundle.passwordHash,
            ],
            of: bundle)
    }

    @discardableResult
    public func discardStaged(_ id: VirtualMachineID) async -> Bool {
        let staging = stagingBundle(for: id)
        let hadRecord = exists(staging.creationRecord)
        try? trash.discard(staging.url)
        return hadRecord
    }

    // Up to 64 MiB a run (ADR-0073): only the end is read, from its first whole UTF-8 sequence.
    public func console(of spec: VirtualMachineSpec, last limit: Int) -> String {
        guard let log = spec.serialConsoleLog, limit > 0, let file = try? FileHandle(forReadingFrom: log) else {
            return ""
        }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return "" }
        let start = size > UInt64(limit) ? size - UInt64(limit) : 0
        guard (try? file.seek(toOffset: start)) != nil, let contents = try? file.readToEnd() else { return "" }
        let whole = start == 0 ? contents[...] : contents.drop { $0 & 0xC0 == 0x80 }
        return String(decoding: whole, as: UTF8.self)
    }

    public func console(of spec: VirtualMachineSpec, from offset: UInt64, limit: Int) -> ConsolePiece {
        let none = ConsolePiece(offset: offset, bytes: Data())
        guard let log = spec.serialConsoleLog, limit > 0, let file = try? FileHandle(forReadingFrom: log) else {
            return none
        }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return none }
        let start = size < offset ? 0 : offset
        guard (try? file.seek(toOffset: start)) != nil else { return none }
        return ConsolePiece(offset: start, bytes: (try? file.read(upToCount: limit)) ?? Data())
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
        try? trash.discard(destination)
        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw StorageError.writeFailed(destination.path, error.localizedDescription)
        }
        try await DiskImageFile.copy(file.handle.fileDescriptor, name: file.name, to: destination, progress: progress)
    }

    public func settleDeletes(within limit: Duration) async -> Bool {
        guard trash.isRemoving else { return false }
        let deadline = ContinuousClock.now + limit
        while trash.isRemoving, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(250))
        }
        return true
    }

    public func libraryVolume() async throws -> LibraryVolume {
        do {
            try makeStartupLibrary()
            return try volume(library)
        } catch {
            throw StorageError.writeFailed(library.path, error.localizedDescription)
        }
    }

    private func makeStartupLibrary() throws {
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    }

    public func isOnLibraryVolume(_ url: URL, on volume: String?) async -> Bool {
        guard let folder = try? folders.library(on: volume, making: false),
            let library = Self.volumeIdentifier(holding: folder), let other = Self.volumeIdentifier(holding: url)
        else { return false }
        return library.isEqual(other)
    }

    // The nearest item that exists answers for a path that does not yet, as the image cache before its first download,
    // and a link answers with its target's volume, where a clone of the file would be made.
    private static func volumeIdentifier(holding url: URL) -> (any NSObjectProtocol)? {
        var url = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
        }
        return try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
    }

    public func libraryFreeSpace() async throws -> VolumeSpace {
        do {
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            return try Self.freeSpace(holding: library)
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

    // MARK: - SSH (ADR-0056)

    // One key is made at a time: ssh-keygen asks before it overwrites a key another request just made.
    private static let keyMaking = TurnQueue()

    public func sshKey(for id: VirtualMachineID, name: String) async throws -> SSHPublicKey {
        let bundle = bundle(for: id)
        guard exists(bundle.url) else { throw StorageError.noBundle(id) }
        let identity = bundle.sshIdentity
        let publicKey = identity.appendingPathExtension("pub")
        let line = try await Self.keyMaking.run { () async throws -> Data in
            do {
                if !exists(identity) {
                    try Self.makePrivateFolder(bundle.sshFolder, withParents: false)
                    try? FileManager.default.removeItem(at: publicKey)
                    _ = try await Tool.run(
                        tools.sshKeygen,
                        ["-q", "-t", "ed25519", "-N", "", "-C", "osmates \(name)", "-f", identity.path])
                } else if !exists(publicKey) {
                    let derived = try await Tool.run(tools.sshKeygen, ["-y", "-f", identity.path])
                    try derived.write(to: publicKey, options: .atomic)
                }
                return try Data(contentsOf: publicKey)
            } catch {
                throw StorageError.writeFailed(identity.path, error.localizedDescription)
            }
        }
        do {
            return try SSHPublicKey(line)
        } catch {
            throw StorageError.writeFailed(publicKey.path, error.description)
        }
    }

    // Only a missing file means no pin: one that exists but holds no key it can read keeps ssh refused.
    public func pinnedHostKeys(for id: VirtualMachineID) async throws -> [SSHPublicKey]? {
        let file = bundle(for: id).sshKnownHosts
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            throw StorageError.readFailed(file.path, error.localizedDescription)
        }
        guard let text = String(validating: data, as: UTF8.self) else {
            throw StorageError.readFailed(file.path, "it is not UTF-8 text.")
        }
        let keys = text.split(whereSeparator: \.isNewline).compactMap { line -> SSHPublicKey? in
            guard let space = line.firstIndex(of: " ") else { return nil }
            return try? SSHPublicKey(line: String(line[line.index(after: space)...]))
        }
        guard !keys.isEmpty else { throw StorageError.readFailed(file.path, "it holds no host key.") }
        return keys
    }

    // Only the host writes the file, under the alias, so nothing of the guest's but its keys reaches it.
    public func pinHostKeys(_ keys: [SSHPublicKey], alias: String, for id: VirtualMachineID) async throws {
        let bundle = bundle(for: id)
        guard exists(bundle.url) else { throw StorageError.noBundle(id) }
        let text = keys.map { $0.knownHostsLine(alias: alias) + "\n" }.joined()
        try Self.writePrivately(Data(text.utf8), to: bundle.sshKnownHosts)
    }

    public func writeSSHConfiguration(_ text: String) async throws {
        try Self.writePrivately(Data(text.utf8), to: sshConfiguration)
    }

    // A file only its owner reads, in a folder only its owner opens, replaced whole.
    private static func writePrivately(_ data: Data, to file: URL) throws {
        let temporary = file.deletingLastPathComponent().appending(path: ".\(file.lastPathComponent).\(UUID())")
        do {
            try makePrivateFolder(file.deletingLastPathComponent())
            guard
                FileManager.default.createFile(
                    atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600])
            else { throw StorageError.writeFailed(file.path, String(cString: strerror(errno))) }
            guard rename(temporary.path, file.path) == 0 else {
                throw StorageError.writeFailed(file.path, String(cString: strerror(errno)))
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(file.path, error.localizedDescription)
        }
    }

    private static func makePrivateFolder(_ folder: URL, withParents: Bool = true) throws {
        if !withParents, FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            return
        }
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: withParents, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }

    // MARK: - Snapshots

    public func snapshots(of id: VirtualMachineID) async throws -> [SnapshotRecord] {
        let interval = inputPathSignposter.beginInterval(
            "library", id: inputPathSignposter.makeSignpostID(), "snapshots")
        defer { inputPathSignposter.endInterval("library", interval) }
        let folder = bundle(for: id).snapshots
        let entries =
            (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey]))
            ?? []
        // The manifest keeps whole seconds: the folders, made as each snapshot is taken, order those of one second.
        return entries.filter { !$0.lastPathComponent.hasPrefix(".") }
            .compactMap { entry -> (record: SnapshotRecord, made: Date)? in
                guard let record = try? SnapshotRecord.decode(Data(contentsOf: SnapshotFiles(url: entry).manifest))
                else { return nil }
                return (record, (try? entry.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast)
            }
            .sorted { ($0.record.createdAt, $0.made) < ($1.record.createdAt, $1.made) }
            .map(\.record)
    }

    public func stageSnapshot(_ snapshot: UUID, of id: VirtualMachineID, withSuspendedMemory: Bool) async throws {
        let bundle = bundle(for: id)
        guard exists(bundle.url) else { throw StorageError.noBundle(id) }
        let staged = bundle.stagedSnapshot(snapshot)
        do {
            try FileManager.default.createDirectory(at: staged.url, withIntermediateDirectories: true)
            // The suspension's saved state is cloned as it is, for the snapshot's restore (ADR-0064).
            if withSuspendedMemory {
                let saved = bundle.suspension.savedState
                guard FileManager.default.fileExists(atPath: bundle.suspension.record.path) else {
                    throw StorageError.readFailed(bundle.suspension.record.path, "the machine is not suspended")
                }
                for (file, copy) in [
                    (saved.memory, staged.savedState.memory), (saved.machineState, staged.savedState.machineState),
                    (saved.virtualizationState, staged.savedState.virtualizationState),
                ] where FileManager.default.fileExists(atPath: file.path) {
                    try DiskImageFile.copy(file, to: copy)
                }
            }
            try DiskImageFile.copy(bundle.rootDisk, to: staged.rootDisk)
            for number in Self.dataDiskNumbers
            where FileManager.default.fileExists(atPath: bundle.dataDisk(number).path) {
                try DiskImageFile.copy(bundle.dataDisk(number), to: staged.dataDisk(number))
            }
            // A Linux machine that never booted has no variable store yet, and only macOS has auxiliary storage.
            for (file, copy) in [
                (bundle.variableStore, staged.variableStore), (bundle.auxiliaryStorage, staged.auxiliaryStorage),
            ] where FileManager.default.fileExists(atPath: file.path) {
                try DiskImageFile.copy(file, to: copy)
            }
            // The TPM's state goes with the disk it measured and sealed secrets for, and the clock with the zone Windows
            // keeps on it (ADR-0065).
            if FileManager.default.fileExists(atPath: bundle.tpmState.path) {
                try FileManager.default.copyItem(at: bundle.tpmState, to: staged.tpmState)
            }
            if FileManager.default.fileExists(atPath: bundle.realTimeClock.path) {
                try FileManager.default.copyItem(at: bundle.realTimeClock, to: staged.realTimeClock)
            }
            // A stopped machine's snapshot keeps the screen the machine showed last (ADR-0079).
            if FileManager.default.fileExists(atPath: bundle.thumbnail.path) {
                try FileManager.default.copyItem(at: bundle.thumbnail, to: staged.screen)
            }
        } catch {
            await discardStagedSnapshot(snapshot, of: id)
            throw (error as? StorageError) ?? StorageError.writeFailed(staged.url.path, error.localizedDescription)
        }
    }

    public func commitSnapshot(_ record: SnapshotRecord, screen: Data?, of id: VirtualMachineID) async throws {
        let bundle = bundle(for: id)
        let staged = bundle.stagedSnapshot(record.id)
        do {
            if let screen {
                try screen.write(to: staged.screen, options: .atomic)
            }
            // The firmware the TPM measured, for a running machine too: firmware.fd changes only while it is stopped
            // (ADR-0172).
            if exists(bundle.firmwareCode), !exists(staged.firmwareCode) {
                try DiskImageFile.copy(bundle.firmwareCode, to: staged.firmwareCode)
            }
            try record.encoded().write(to: staged.manifest, options: .atomic)
            try FileManager.default.moveItem(at: staged.url, to: bundle.snapshot(record.id).url)
        } catch {
            await discardStagedSnapshot(record.id, of: id)
            throw StorageError.writeFailed(staged.url.path, error.localizedDescription)
        }
    }

    public func updateSnapshot(_ record: SnapshotRecord, of id: VirtualMachineID) async throws {
        let files = bundle(for: id).snapshot(record.id)
        guard FileManager.default.fileExists(atPath: files.manifest.path) else {
            throw StorageError.noSnapshot(record.id)
        }
        do {
            try record.encoded().write(to: files.manifest, options: .atomic)
        } catch {
            throw StorageError.writeFailed(files.manifest.path, error.localizedDescription)
        }
    }

    public func snapshotScreen(_ snapshot: UUID, of id: VirtualMachineID) async throws -> Data? {
        let files = bundle(for: id).snapshot(snapshot)
        guard FileManager.default.fileExists(atPath: files.manifest.path) else {
            throw StorageError.noSnapshot(snapshot)
        }
        guard FileManager.default.fileExists(atPath: files.screen.path) else { return nil }
        do {
            return try Data(contentsOf: files.screen)
        } catch {
            throw StorageError.readFailed(files.screen.path, error.localizedDescription)
        }
    }

    public func details(of record: SnapshotRecord, of id: VirtualMachineID, includingReclaimableBytes: Bool) async
        -> SnapshotDetails
    {
        let files = bundle(for: id).snapshot(record.id)
        let state = files.savedState
        let stateFiles = [state.virtualizationState, state.memory, state.machineState]
        let stateSizes = stateFiles.compactMap {
            try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? UInt64
        }
        return SnapshotDetails(
            record: record, reclaimableBytes: includingReclaimableBytes ? PrivateSize.ofFiles(in: files.url) : nil,
            savedStateBytes: stateSizes.isEmpty ? nil : stateSizes.reduce(0, +),
            hasScreen: FileManager.default.fileExists(atPath: files.screen.path),
            space: BundleSpace.measureSnapshot(files.url))
    }

    public func discardStagedSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async {
        try? trash.discard(bundle(for: id).stagedSnapshot(snapshot).url)
    }

    public func deleteSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws {
        let files = bundle(for: id).snapshot(snapshot)
        guard FileManager.default.fileExists(atPath: files.url.path) else { throw StorageError.noSnapshot(snapshot) }
        try trash.discard(files.url)
    }

    public func revert(_ id: VirtualMachineID, to snapshot: UUID) async throws {
        let bundle = bundle(for: id)
        let files = bundle.snapshot(snapshot)
        guard FileManager.default.fileExists(atPath: files.manifest.path) else {
            throw StorageError.noSnapshot(snapshot)
        }
        // Before the disks: a suspension's memory over reverted disks would corrupt them.
        try await discardSuspension(of: id)
        // The reverted disk shares its data with the snapshot's until its machine starts (ADR-0053).
        try DiskImageFile.replace(bundle.rootDisk, withCopyOf: files.rootDisk, discard: trash.discard)
        for number in Self.dataDiskNumbers where FileManager.default.fileExists(atPath: files.dataDisk(number).path) {
            try DiskImageFile.replace(
                bundle.dataDisk(number), withCopyOf: files.dataDisk(number), discard: trash.discard)
        }
        if FileManager.default.fileExists(atPath: files.variableStore.path) {
            try DiskImageFile.replace(bundle.variableStore, withCopyOf: files.variableStore) {
                try FileManager.default.removeItem(at: $0)
            }
        } else {
            // The snapshot predates the first boot; the firmware creates a new store.
            try? FileManager.default.removeItem(at: bundle.variableStore)
        }
        if FileManager.default.fileExists(atPath: files.auxiliaryStorage.path) {
            try DiskImageFile.replace(
                bundle.auxiliaryStorage, withCopyOf: files.auxiliaryStorage, discard: trash.discard)
        }
        // A snapshot from before snapshots held the firmware leaves the machine's (ADR-0172).
        if DiskImageFile.exists(files.firmwareCode) {
            try DiskImageFile.replace(bundle.firmwareCode, withCopyOf: files.firmwareCode, discard: trash.discard)
        }
        if FileManager.default.fileExists(atPath: files.tpmState.path) {
            try Self.replaceFolder(bundle.tpmState, withCopyOf: files.tpmState)
        }
        do {
            if FileManager.default.fileExists(atPath: files.realTimeClock.path) {
                try Data(contentsOf: files.realTimeClock).write(to: bundle.realTimeClock, options: .atomic)
            } else if FileManager.default.fileExists(atPath: bundle.realTimeClock.path) {
                try FileManager.default.removeItem(at: bundle.realTimeClock)
            }
        } catch {
            throw StorageError.writeFailed(bundle.realTimeClock.path, error.localizedDescription)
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

    // MARK: - Suspensions (ADR-0064)

    public func suspension(of id: VirtualMachineID) async throws -> Suspension? {
        try FileSuspensionStore().suspension(at: bundle(for: id).suspension)
    }

    // A suspend's leftover staging goes too.
    public func discardSuspension(of id: VirtualMachineID) async throws {
        let place = bundle(for: id).suspension
        if FileManager.default.fileExists(atPath: place.staged.url.path) {
            try trash.discard(place.staged.url)
        }
        guard FileManager.default.fileExists(atPath: place.url.path) else { return }
        try trash.discard(place.url)
    }

    // MARK: - After an update (ADR-0093)

    public func afterUpdate(of id: VirtualMachineID) async throws -> AfterUpdate? {
        let file = bundle(for: id).afterUpdate
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            return try AfterUpdate.decode(Data(contentsOf: file))
        } catch {
            throw StorageError.readFailed(file.path, String(describing: error))
        }
    }

    // On permanent storage before the step it announces begins: a Mac that loses power in the drain still has it.
    public func setAfterUpdate(_ afterUpdate: AfterUpdate, of id: VirtualMachineID) async throws {
        let file = bundle(for: id).afterUpdate
        let data: Data
        do {
            data = try afterUpdate.encoded()
        } catch {
            throw StorageError.writeFailed(file.path, String(describing: error))
        }
        try DurableFile.replace(file, with: data)
    }

    public func removeAfterUpdate(of id: VirtualMachineID) async throws {
        let file = bundle(for: id).afterUpdate
        guard unlink(file.path) == 0 || errno == ENOENT else {
            throw StorageError.writeFailed(file.path, String(cString: strerror(errno)))
        }
    }

    // MARK: - Disk images in pieces (ADR-0053)

    public func diskUsage(of id: VirtualMachineID) async -> DiskUsage? {
        var status = stat()
        guard stat(bundle(for: id).rootDisk.path, &status) == 0 else { return nil }
        return DiskUsage(size: UInt64(max(status.st_size, 0)), allocated: UInt64(max(status.st_blocks, 0)) * 512)
    }

    // The guest wrote the disk, so only the bounded check reads it.
    public func rootDiskHoldsLoader(of id: VirtualMachineID) async -> Bool? {
        let path = bundle(for: id).rootDisk.path
        return try? await DiskImageFile.offThread {
            let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            defer { close(descriptor) }
            var status = stat()
            guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
            return EFIBootCheck.holdsLoader(size: UInt64(max(status.st_size, 0))) { offset, count in
                try DiskImageFile.read(descriptor, path: path, at: offset, length: count)
            }
        }
    }

    public func dataDiskUsage(of id: VirtualMachineID, _ disks: [DataDisk]) async -> [DataDiskUsage] {
        let bundle = bundle(for: id)
        return disks.enumerated().map { index, disk in
            var status = stat()
            let found = stat(bundle.url.appending(path: disk.file).path, &status) == 0
            return DataDiskUsage(
                number: index + 2, size: found ? UInt64(max(status.st_size, 0)) : disk.size,
                allocated: found ? UInt64(max(status.st_blocks, 0)) * 512 : 0, from: disk.from)
        }
    }

    // MARK: - Exports (ADR-0147 point 8)

    // A clone in the bundle, opened and unlinked at once: a cancel, a failure or a restart leaves nothing, and a clone
    // left between the two goes with ADR-0124's leftovers.
    public func cloneDiskForExport(of id: VirtualMachineID, disk number: Int, job: JobID) async throws -> FileHandle {
        let bundle = bundle(for: id)
        let disk = number == 1 ? bundle.rootDisk : bundle.dataDisk(number)
        let clone = bundle.exportClone(job)
        try? FileManager.default.removeItem(at: clone)
        try DiskImageFile.copy(disk, to: clone)
        let descriptor = open(clone.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        let code = errno
        unlink(clone.path)
        guard descriptor >= 0 else { throw StorageError.readFailed(clone.path, String(cString: strerror(code))) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    public func space(of id: VirtualMachineID) async -> MachineSpace? {
        BundleSpace.measure(bundle(for: id).url)
    }

    public func layout(of id: VirtualMachineID) async throws -> DiskLayout {
        let disk = bundle(for: id).rootDisk
        guard exists(disk) else { throw StorageError.noBundle(id) }
        return try await DiskImageFile.layout(of: disk)
    }

    // A partial copy shares nothing and is in pieces of 1 MiB or more, so it goes at once (ADR-0053).
    public func compactDisk(of id: VirtualMachineID, progress: @escaping @Sendable (UInt64) -> Void) async throws
        -> UInt64
    {
        let bundle = bundle(for: id)
        let disk = bundle.rootDisk
        guard exists(disk) else { throw StorageError.noBundle(id) }
        let compacting = bundle.url.appending(path: ".\(disk.lastPathComponent).compacting")
        try trash.discard(compacting)
        let cancellation = Atomic(false)
        let written: UInt64
        do {
            written = try await withTaskCancellationHandler {
                try await DiskImageFile.compact(
                    disk, into: compacting, progress: progress, isCancelled: { cancellation.load(ordering: .relaxed) })
            } onCancel: {
                cancellation.store(true, ordering: .relaxed)
            }
            try Task.checkCancellation()
            try DiskImageFile.swap(compacting, with: disk)
        } catch {
            unlink(compacting.path)
            throw error
        }
        try? trash.discard(compacting)
        return written
    }

    // MARK: - Disk growth (ADR-0088)

    // Linux and Windows partitions are the guest's; macOS' recovery container moves in a clone (ADR-0088).
    public func growthPlan(of id: VirtualMachineID, to size: UInt64, system: GuestOperatingSystem) async throws
        -> DiskGrowthPlan
    {
        let disk = bundle(for: id).rootDisk
        var status = stat()
        guard stat(disk.path, &status) == 0 else { throw StorageError.noBundle(id) }
        let current = UInt64(max(status.st_size, 0))
        guard system == .macOS else { return DiskGrowthPlan(current: current, size: size) }
        let values = try? URL(filePath: bundle(for: id).url.path).resourceValues(forKeys: [
            .volumeSupportsFileCloningKey, .volumeLocalizedNameKey,
        ])
        guard values?.volumeSupportsFileCloning == true else {
            throw DiskLayoutProblem.volumeCannotClone(values?.volumeLocalizedName ?? bundle(for: id).url.path)
        }
        let table = try DiskImageFile.partitionTable(of: disk, diskSize: current)
        let layout = try MacOSDiskLayout.growthPlan(table, to: size)
        let moved = try layout.move.map { try DiskImageFile.allocated(in: disk, range: $0.from) } ?? 0
        return DiskGrowthPlan(
            current: current, size: size, macOS: layout, hostWrites: moved + UInt64(table.entries.count) * 2)
    }

    // A cancel or a failure before the swap leaves a macOS disk as it was.
    public func growDisk(
        of id: VirtualMachineID, _ plan: DiskGrowthPlan, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let bundle = bundle(for: id)
        let disk = bundle.rootDisk
        guard exists(disk) else { throw StorageError.noBundle(id) }
        try Task.checkCancellation()
        guard let layout = plan.macOS else {
            try await DiskImageFile.offThread { try DiskImageFile.grow(disk, to: plan.size) }
            return
        }
        let growing = bundle.url.appending(path: ".\(disk.lastPathComponent).growing")
        try trash.discard(growing)
        let cancellation = Atomic(false)
        do {
            try await withTaskCancellationHandler {
                try await DiskImageFile.growMacOS(
                    disk, into: growing, plan, layout, progress: progress,
                    isCancelled: { cancellation.load(ordering: .relaxed) })
            } onCancel: {
                cancellation.store(true, ordering: .relaxed)
            }
            try Task.checkCancellation()
            try DiskImageFile.swap(growing, with: disk)
        } catch {
            try? trash.discard(growing)
            throw error
        }
        try? trash.discard(growing)
    }

    // What an earlier osmatesd left: the trash's items, and, born before `startedAt` so that nothing this osmatesd
    // stages goes, a revert's, a compaction's or a growth's copy, a clone cut before it joined, a snapshot or a running
    // machine's clone cut while staged, and a suspension cut while saved by a worker that has gone (ADR-0124 point 8).
    // Each attached library's; one that comes back later gets the same at the listing that finds it (ADR-0159).
    public func reclaim(leftBefore startedAt: Date) async {
        let libraries = folders.libraries()
        trash.resume()
        for library in libraries {
            reclaim(in: library.url, leftBefore: startedAt)
        }
    }

    // A library that came back: its trash goes on, what a cut operation left before it went goes, and its bundles get
    // the backup setting, which may have changed meanwhile (ADR-0124, ADR-0159).
    private func cleanUpReturning() {
        for (library, missingAt) in folders.takeReturned() {
            Self.logger.notice("\(library.path, privacy: .public) is attached again")
            trash.resume(library: library)
            reclaim(in: library, leftBefore: missingAt)
            let entries =
                (try? FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? []
            do {
                try keepBundles(entries, outOfBackups: !backsUpMachines())
            } catch {
                Self.logger.error(
                    "Bundles in \(library.path, privacy: .public) keep their backup setting: \(String(describing: error), privacy: .public)"
                )
            }
        }
    }

    private func reclaim(in library: URL, leftBefore startedAt: Date) {
        let entries = (try? FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? []
        // A move's copy that did not join the library (ADR-0159).
        for entry in entries where movingMachine(entry) != nil {
            takeUp(entry, bornBefore: startedAt)
        }
        for entry in entries where entry.lastPathComponent.hasPrefix(".") && entry.pathExtension == "creating" {
            guard stagedMachine(entry) != nil else {
                Self.logger.debug("Leaving \(entry.path, privacy: .public): not a name OSMates makes")
                continue
            }
            guard !exists(MachineBundle(url: entry).creationRecord) else { continue }
            takeUp(entry, bornBefore: startedAt)
        }
        let bundles = entries.filter {
            $0.pathExtension == MachineBundle.pathExtension || stagedMachine($0) != nil
        }
        for url in bundles {
            let files =
                (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.lastPathComponent.hasPrefix(".") {
                let isExport = file.lastPathComponent.hasPrefix(".export-") && file.pathExtension == "img"
                guard isExport || ["incoming", "compacting", "growing"].contains(file.pathExtension) else { continue }
                takeUp(file, bornBefore: startedAt)
            }
            let bundle = MachineBundle(url: url)
            if url.pathExtension == MachineBundle.pathExtension || exists(bundle.creationRecord) {
                for staged in Self.stagedSnapshots(in: bundle) {
                    takeUp(staged, bornBefore: startedAt)
                }
            }
            let saving = bundle.suspension.staged.url
            if url.pathExtension == MachineBundle.pathExtension, exists(saving),
                FileBundleLock.isFree(at: bundle.workerLock)
            {
                takeUp(saving, bornBefore: startedAt)
            }
            // Virtualization.framework's clones of discs, which a worker that ended without deleting them left
            // (ADR-0152).
            if exists(bundle.discs), FileBundleLock.isFree(at: bundle.workerLock) {
                takeUp(bundle.discs, bornBefore: startedAt)
            }
        }
    }

    // `.<identifier>.moving`, a move's copy, named as OSMates names it.
    private func movingMachine(_ entry: URL) -> VirtualMachineID? {
        let name = entry.lastPathComponent
        guard name.hasPrefix("."), entry.pathExtension == "moving",
            let id = VirtualMachineID(String(name.dropFirst().dropLast(".moving".count))),
            Self.movingName(of: id) == name
        else { return nil }
        return id
    }

    static func movingName(of id: VirtualMachineID) -> String {
        ".\(id).moving"
    }

    // `.<identifier>.creating`, a creation's or a clone's staging bundle, named as OSMates names it.
    private func stagedMachine(_ entry: URL) -> VirtualMachineID? {
        let name = entry.lastPathComponent
        guard name.hasPrefix("."), entry.pathExtension == "creating",
            let id = VirtualMachineID(String(name.dropFirst().dropLast(".creating".count))),
            stagingBundle(for: id).url.lastPathComponent == name
        else { return nil }
        return id
    }

    // `snapshots/.<uuid>.creating`; another name there is not OSMates'.
    private static func stagedSnapshots(in bundle: MachineBundle) -> [URL] {
        let entries =
            (try? FileManager.default.contentsOfDirectory(at: bundle.snapshots, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { entry in
            let name = entry.lastPathComponent
            guard name.hasPrefix("."), entry.pathExtension == "creating",
                let id = UUID(uuidString: String(name.dropFirst().dropLast(".creating".count)))
            else {
                if name.hasPrefix(".") {
                    logger.debug("Leaving \(entry.path, privacy: .public): not a name OSMates makes")
                }
                return false
            }
            return entry.lastPathComponent == bundle.stagedSnapshot(id).url.lastPathComponent
        }
    }

    private func takeUp(_ item: URL, bornBefore startedAt: Date) {
        var status = stat()
        guard lstat(item.path, &status) == 0 else { return }
        let born = Date(
            timeIntervalSince1970: TimeInterval(status.st_birthtimespec.tv_sec)
                + TimeInterval(status.st_birthtimespec.tv_nsec) / 1_000_000_000)
        guard born < startedAt else {
            Self.logger.debug("Leaving \(item.path, privacy: .public): this osmatesd made it")
            return
        }
        Self.logger.notice("Taking up \(item.path, privacy: .public), which an earlier osmatesd left")
        do {
            try trash.discard(item)
        } catch {
            Self.logger.error("Leaving \(item.path, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Backups (ADR-0124)

    // Every attached library's.
    public func keepBundles(outOfBackups excluded: Bool) async throws {
        let entries = folders.libraries().flatMap { library in
            (try? FileManager.default.contentsOfDirectory(at: library.url, includingPropertiesForKeys: nil)) ?? []
        }
        try keepBundles(entries, outOfBackups: excluded)
    }

    // The bundles and staging bundles among a listing's entries. One that went since is fine; a staging bundle that
    // joined the library is tried at its new name. Each is tried before the first failure throws.
    func keepBundles(_ entries: [URL], outOfBackups excluded: Bool) throws {
        var failure: (any Error)?
        for entry in entries {
            let committed: URL?
            if entry.pathExtension == MachineBundle.pathExtension {
                committed = nil
            } else if let id = stagedMachine(entry) {
                committed = bundle(for: id).url
            } else {
                continue
            }
            do {
                try Self.setExcludedFromBackup(excluded, entry)
            } catch  where !exists(entry) {
                guard let committed else { continue }
                do {
                    try Self.setExcludedFromBackup(excluded, committed)
                } catch  where !exists(committed) {
                    continue
                } catch {
                    failure = failure ?? error
                }
            } catch {
                failure = failure ?? error
            }
        }
        if let failure { throw failure }
    }

    // A new URL: one keeps the values it read until its run loop turns, and osmatesd's never does.
    static func setExcludedFromBackup(_ excluded: Bool, _ folder: URL) throws {
        var url = URL(filePath: folder.path, directoryHint: .isDirectory)
        var values = URLResourceValues()
        values.isExcludedFromBackup = excluded
        do {
            try url.setResourceValues(values)
        } catch {
            throw StorageError.writeFailed(folder.path, error.localizedDescription)
        }
    }
}
