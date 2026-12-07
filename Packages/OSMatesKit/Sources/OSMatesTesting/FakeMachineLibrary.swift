import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public actor FakeMachineStore: MachineStore {
    public private(set) var configurations: [VirtualMachineID: MachineConfiguration] = [:]
    public private(set) var seeds: [VirtualMachineID: CloudInitSeed] = [:]
    public private(set) var nuageinitSeeds: [VirtualMachineID: NuageinitSeed] = [:]
    public private(set) var baseImages: [VirtualMachineID: URL] = [:]
    public private(set) var stagedFirmware: [VirtualMachineID: UEFIFirmware] = [:]
    public var failure: (any Error)?

    public init() {}

    public func setFailure(_ error: (any Error)?) {
        failure = error
    }

    private var holdsListings = false
    private var heldListings: [CheckedContinuation<Void, Never>] = []
    // Each call of `machines()`, `machine(_:)` and `snapshots(of:)`, as osmatesd's reads of the library.
    public private(set) var listings = 0
    public private(set) var configurationReads = 0
    public private(set) var snapshotListings = 0

    public func machines() async throws -> [MachineConfiguration] {
        listings += 1
        if holdsListings {
            await withCheckedContinuation { heldListings.append($0) }
        }
        return configurations.values.sorted { $0.name < $1.name }
    }

    public func machine(_ id: VirtualMachineID) async throws -> MachineConfiguration? {
        configurationReads += 1
        if holdsListings {
            await withCheckedContinuation { heldListings.append($0) }
        }
        return configurations[id]
    }

    // Listings of the machines and reads of one machine wait until `releaseListings()`.
    public func holdListings() {
        holdsListings = true
    }

    public func releaseListings() {
        holdsListings = false
        for listing in heldListings { listing.resume() }
        heldListings = []
    }

    public var waitingListings: Int {
        heldListings.count
    }

    public private(set) var rewrittenSeeds: [VirtualMachineID: [CloudInitSeed]] = [:]

    public func writeSeed(_ seed: CloudInitSeed, for id: VirtualMachineID) async throws {
        if let failure { throw failure }
        rewrittenSeeds[id, default: []].append(seed)
    }

    public func delete(_ id: VirtualMachineID) async throws {
        if let failure { throw failure }
        configurations[id] = nil
        thumbnails[id] = nil
        sshKeys[id] = nil
        pins[id] = nil
    }

    public private(set) var removedSecurityKeys: [VirtualMachineID] = []

    public func removeSecurityKey(of id: VirtualMachineID) async throws {
        if let failure { throw failure }
        removedSecurityKeys.append(id)
    }

    public private(set) var configurationWrites = 0

    public func update(_ configuration: MachineConfiguration) async throws {
        if let failure { throw failure }
        configurations[configuration.id] = configuration
        configurationWrites += 1
    }

    public private(set) var clones: [(clone: VirtualMachineID, source: VirtualMachineID, files: SnapshotFiles?)] = []

    public func clone(
        _ configuration: MachineConfiguration, from source: VirtualMachineID, files: SnapshotFiles?,
        seed: MachineSeed?, outOfBackups: Bool
    ) async throws -> MachineBundle {
        if heldClones != nil {
            await withCheckedContinuation { heldClones?.append($0) }
        }
        if let failure { throw failure }
        stagedOutOfBackups[configuration.id] = outOfBackups
        backupEvents.append(.staged(configuration.id, outOfBackups: outOfBackups))
        configurations[configuration.id] = configuration
        switch seed {
        case .cloudInit(let seed): seeds[configuration.id] = seed
        case .nuageinit(let seed): nuageinitSeeds[configuration.id] = seed
        case nil: seeds[configuration.id] = nil
        }
        clones.append((configuration.id, source, files))
        if configuration.origin?.keptIdentifier == true {
            identifiers.withLock { $0[configuration.id] = $0[source] }
        }
        return bundle(for: configuration.id)
    }

    // Each bundle's machine-identifier.bin, which a first start writes.
    private nonisolated let identifiers = Mutex<[VirtualMachineID: Data]>([:])

    public nonisolated func machineIdentifier(of id: VirtualMachineID) -> Data? {
        identifiers.withLock { $0[id] }
    }

    public nonisolated func setMachineIdentifier(_ identifier: Data?, of id: VirtualMachineID) {
        identifiers.withLock { $0[id] = identifier }
    }

    public nonisolated var library: URL { URL(filePath: "/fake/Machines", directoryHint: .isDirectory) }

    public nonisolated func bundle(for id: VirtualMachineID) -> MachineBundle {
        MachineBundle(library: library, id: id)
    }

    // The persistent UUID of the volume every bundle is on, which a test moves to another.
    public private(set) var volumeUUID: String? = "4B3C1D2E-0000-4000-8000-000000000001"

    public func setVolumeUUID(_ volume: String?) {
        volumeUUID = volume
    }

    public func volumeIdentifier(of id: VirtualMachineID) async throws -> String? {
        if let failure { throw failure }
        return volumeUUID
    }

    // MARK: - Creations

    public private(set) var records: [VirtualMachineID: MachineCreation] = [:]
    public private(set) var staged: [VirtualMachineID: MachineConfiguration] = [:]
    public private(set) var answerFiles: [VirtualMachineID: WindowsAnswerFile] = [:]
    public private(set) var restaged: [VirtualMachineID] = []
    // What osmatesd read through handed descriptors, by where it put it.
    public private(set) var received: [URL: Data] = [:]

    public nonisolated func stagingBundle(for id: VirtualMachineID) -> MachineBundle {
        MachineBundle(url: library.appending(path: ".\(id).creating", directoryHint: .isDirectory))
    }

    public func beginCreation(_ creation: MachineCreation, outOfBackups: Bool) async throws {
        if let failure { throw failure }
        if let volume = creation.request.volume, volume != Self.startupVolume {
            placedOn[creation.id] = volume
        }
        stagedOutOfBackups[creation.id] = outOfBackups
        backupEvents.append(.staged(creation.id, outOfBackups: outOfBackups))
        records[creation.id] = creation
    }

    private var heldUpdates: [CheckedContinuation<Void, Never>]?

    // Updates of creation records wait until `releaseCreationUpdates()`.
    public func holdCreationUpdates() {
        heldUpdates = heldUpdates ?? []
    }

    public func releaseCreationUpdates() {
        let waiting = heldUpdates ?? []
        heldUpdates = nil
        for update in waiting { update.resume() }
    }

    public var creationUpdatesHeld: Int {
        heldUpdates?.count ?? 0
    }

    public func updateCreation(_ creation: MachineCreation) async throws {
        if heldUpdates != nil {
            await withCheckedContinuation { heldUpdates?.append($0) }
        }
        guard records[creation.id] != nil else { throw FakeStoreError.noCreation }
        records[creation.id] = creation
    }

    // A record osmatesd finds when it starts, as an earlier daemon left it, with the files it had received.
    public func record(_ creation: MachineCreation, received files: [URL: Data] = [:]) {
        records[creation.id] = creation
        received.merge(files) { $1 }
    }

    public func creations() async throws -> [MachineCreation] {
        records.values.sorted { $0.startedAt < $1.startedAt }
    }

    private var discarding: @Sendable (VirtualMachineID) -> Void = { _ in }

    // Runs as a creation's staged files are discarded or restaged.
    public func onDiscard(_ action: @escaping @Sendable (VirtualMachineID) -> Void) {
        discarding = action
    }

    public func stage(
        _ configuration: MachineConfiguration, rootDiskFrom baseImage: URL, seed: MachineSeed, firmware: UEFIFirmware?
    ) async throws {
        if let failure { throw failure }
        staged[configuration.id] = configuration
        switch seed {
        case .cloudInit(let seed): seeds[configuration.id] = seed
        case .nuageinit(let seed): nuageinitSeeds[configuration.id] = seed
        }
        baseImages[configuration.id] = baseImage
        stagedFirmware[configuration.id] = firmware
    }

    public func stage(_ configuration: MachineConfiguration) async throws -> MachineBundle {
        if let failure { throw failure }
        staged[configuration.id] = configuration
        return stagingBundle(for: configuration.id)
    }

    // The machines staged with an OSMATES disc and no seed, to install by hand (ADR-0204).
    public private(set) var stagedByHand: Set<VirtualMachineID> = []

    public func stageInstalledByHand(_ configuration: MachineConfiguration, firmware: UEFIFirmware?) async throws {
        if let failure { throw failure }
        staged[configuration.id] = configuration
        stagedByHand.insert(configuration.id)
        stagedFirmware[configuration.id] = firmware
    }

    public func stagedConfiguration(of id: VirtualMachineID) async throws -> MachineConfiguration {
        if let failure { throw failure }
        guard let configuration = staged[id] else { throw FakeStoreError.noCreation }
        return configuration
    }

    public func updateStaged(_ configuration: MachineConfiguration) async throws {
        if let failure { throw failure }
        guard staged[configuration.id] != nil else { throw FakeStoreError.noCreation }
        staged[configuration.id] = configuration
    }

    // Media that cannot boot Setup, as one macOS mounts no volume from, and a copy that fills its volume (ADR-0104).
    public private(set) var mediaProblem: WindowsMediaProblem?
    public private(set) var fillsOnReceive: String?

    public func refuseMedia(_ problem: WindowsMediaProblem?) {
        mediaProblem = problem
    }

    public func fillOnReceive(_ volume: String?) {
        fillsOnReceive = volume
    }

    // The clock each Windows staging wrote (ADR-0115).
    public private(set) var clocks: [VirtualMachineID: RealTimeClockOffset] = [:]

    public func stageWindows(
        _ configuration: MachineConfiguration, firmware: UEFIFirmware, answerFile: WindowsAnswerFile,
        clock: RealTimeClockOffset
    )
        async throws -> MachineBundle
    {
        guard received[stagingBundle(for: configuration.id).installationMedia] != nil else {
            throw FakeStoreError.noMedia
        }
        if let mediaProblem { throw mediaProblem }
        answerFiles[configuration.id] = answerFile
        clocks[configuration.id] = clock
        return try await stage(configuration)
    }

    // What each installer's staging wrote on its answer disc, and the ISO it took (ADR-0156).
    public private(set) var installerAnswers: [VirtualMachineID: InstallerAnswers] = [:]
    public private(set) var installerMedia: [VirtualMachineID: URL] = [:]

    public func stageLinuxInstall(
        _ configuration: MachineConfiguration, media: URL, answers: InstallerAnswers, seed: CloudInitSeed,
        firmware: UEFIFirmware?
    ) async throws -> MachineBundle {
        if let failure { throw failure }
        installerAnswers[configuration.id] = answers
        installerMedia[configuration.id] = media
        seeds[configuration.id] = seed
        stagedFirmware[configuration.id] = firmware
        return try await stage(configuration)
    }

    // Imports' stagings, by machine: the boot option and the clock (ADR-0117).
    // What an import staged beside its disk: Windows' boot option and clock, and whether it has the OSMATES disc.
    public struct ImportStaging: Hashable, Sendable {
        public var boot: WindowsBoot?
        public var clock: RealTimeClockOffset?
        public var agentDisc: Bool
    }

    public private(set) var importStagings: [VirtualMachineID: ImportStaging] = [:]
    public private(set) var agentDiscsWritten = 0
    public static let agentDisc = Data("OSMATES preparation disc".utf8)
    private nonisolated let libraryNames = Mutex<Set<String>>([])

    // A handed file of this name counts as a library machine's.
    public nonisolated func placeInLibrary(_ name: String) {
        libraryNames.withLock { _ = $0.insert(name) }
    }

    public func stageImport(_ configuration: MachineConfiguration, windows: WindowsImportFirmware?) async throws
        -> MachineBundle
    {
        if let failure { throw failure }
        importStagings[configuration.id] = ImportStaging(
            boot: windows?.boot, clock: windows?.clock, agentDisc: configuration.operatingSystem != .macOS)
        return try await stage(configuration)
    }

    public func writeAgentDisc(into file: FileHandle) async throws {
        if let failure { throw failure }
        agentDiscsWritten += 1
        try file.write(contentsOf: Self.agentDisc)
    }

    public nonisolated func isInLibrary(_ file: HandedFile) -> Bool {
        libraryNames.withLock { $0.contains(file.name) }
    }

    // The person's user-data by machine, which a creation writes and a clone does not take.
    public private(set) var userData: [VirtualMachineID: GuestUserData] = [:]

    public func writeUserData(_ userData: GuestUserData, for id: VirtualMachineID) async throws {
        if let failure { throw failure }
        self.userData[id] = userData
    }

    public func userData(of id: VirtualMachineID) async throws -> GuestUserData? {
        if let failure { throw failure }
        return userData[id]
    }

    // The password hashes a creation writes, which its commit leaves out of the library.
    public private(set) var passwordHashes: [VirtualMachineID: String] = [:]

    public func writePasswordHash(_ hash: String, for id: VirtualMachineID) async throws {
        if let failure { throw failure }
        passwordHashes[id] = hash
    }

    public func passwordHash(of id: VirtualMachineID) async throws -> String? {
        if let failure { throw failure }
        return passwordHashes[id]
    }

    public func restageInstall(_ id: VirtualMachineID) async throws {
        discarding(id)
        restaged.append(id)
        staged[id] = nil
        answerFiles[id] = nil
        installerAnswers[id] = nil
    }

    // The creations whose handed file was refused and discarded (ADR-0104).
    public private(set) var discardedInstallationFiles: [VirtualMachineID] = []

    public func discardInstallationFile(_ id: VirtualMachineID) async throws {
        try await restageInstall(id)
        discardedInstallationFiles.append(id)
        let bundle = stagingBundle(for: id)
        received[bundle.installationMedia] = nil
        received[bundle.restoreImage] = nil
    }

    public func commitStaged(_ id: VirtualMachineID) async throws {
        if let failure { throw failure }
        configurations[id] = staged.removeValue(forKey: id)
        records[id] = nil
        passwordHashes[id] = nil
        let bundle = stagingBundle(for: id)
        received[bundle.installationMedia] = nil
        received[bundle.restoreImage] = nil
        for (file, data) in received where bundle.holdsCopiedDisc(file) {
            received[file] = nil
            received[self.bundle(for: id).copiedDisc(named: file.lastPathComponent)] = data
        }
    }

    public private(set) var discardedCopies: [URL] = []

    public func discardCopiedDisc(_ disc: URL) async {
        discardedCopies.append(disc)
        received[disc] = nil
    }

    // Discards wait until `releaseDiscards()`, as while the trash takes a bundle.
    public func holdDiscards() {
        heldDiscards = heldDiscards ?? []
    }

    public func releaseDiscards() {
        let waiting = heldDiscards ?? []
        heldDiscards = nil
        for discard in waiting { discard.resume() }
    }

    public var discardsHeld: Int {
        heldDiscards?.count ?? 0
    }

    @discardableResult
    public func discardStaged(_ id: VirtualMachineID) async -> Bool {
        if heldDiscards != nil {
            await withCheckedContinuation { heldDiscards?.append($0) }
        }
        discarding(id)
        staged[id] = nil
        importStagings[id] = nil
        if configurations[id] == nil {
            userData[id] = nil
            passwordHashes[id] = nil
        }
        let hadRecord = records.removeValue(forKey: id) != nil
        let bundle = stagingBundle(for: id)
        received[bundle.installationMedia] = nil
        received[bundle.restoreImage] = nil
        return hadRecord
    }

    private let consoles = Mutex<(texts: [VirtualMachineID: String], reads: [ConsoleRead])>(([:], []))

    public struct ConsoleRead: Hashable, Sendable {
        public var machine: VirtualMachineID
        public var limit: Int
        // Nil for a read of the end.
        public var offset: UInt64?

        public init(machine: VirtualMachineID, limit: Int, offset: UInt64? = nil) {
            self.machine = machine
            self.limit = limit
            self.offset = offset
        }
    }

    public nonisolated func setConsole(_ text: String, of id: VirtualMachineID) {
        consoles.withLock { $0.texts[id] = text }
    }

    // What the guest prints after what its console log holds.
    public nonisolated func appendConsole(_ text: String, of id: VirtualMachineID) {
        consoles.withLock { $0.texts[id, default: ""] += text }
    }

    // Each read of a console, as a file read from its end or on from an offset.
    public nonisolated var consoleReads: [ConsoleRead] {
        consoles.withLock { $0.reads }
    }

    public nonisolated func console(of spec: VirtualMachineSpec, last limit: Int) -> String {
        consoles.withLock { consoles in
            consoles.reads.append(ConsoleRead(machine: spec.id, limit: limit))
            return String(decoding: (consoles.texts[spec.id] ?? "").utf8.suffix(limit), as: UTF8.self)
        }
    }

    // A console set to a text shorter than a read reached reads as a log a new run emptied.
    public nonisolated func console(of spec: VirtualMachineSpec, from offset: UInt64, limit: Int) -> ConsolePiece {
        consoles.withLock { consoles in
            consoles.reads.append(ConsoleRead(machine: spec.id, limit: limit, offset: offset))
            let log = Array((consoles.texts[spec.id] ?? "").utf8)
            let start = UInt64(log.count) < offset ? 0 : Int(offset)
            return ConsolePiece(offset: UInt64(start), bytes: Data(log[start...].prefix(limit)))
        }
    }

    // MARK: - Handed files

    public private(set) var volume = LibraryVolume(name: "Macintosh HD", available: 1 << 40, free: 1 << 40)
    private var volumeIsUnreadable = false
    private var holdsCopies = false
    private var heldCopies: [CheckedContinuation<Void, Never>] = []
    private var heldDiscards: [CheckedContinuation<Void, Never>]?

    public func setVolume(_ volume: LibraryVolume) {
        self.volume = volume
    }

    public func setVolumeUnreadable(_ unreadable: Bool) {
        volumeIsUnreadable = unreadable
    }

    public func releaseCopies() {
        holdsCopies = false
        for copy in heldCopies { copy.resume() }
        heldCopies = []
    }

    public func size(of file: HandedFile) async throws -> UInt64 {
        var status = stat()
        guard fstat(file.handle.fileDescriptor, &status) == 0 else { throw FakeStoreError.unreadable }
        return UInt64(status.st_size)
    }

    // Reads the file from its start through the descriptor, whatever its offset.
    public func receive(
        _ file: HandedFile, at destination: URL, progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws {
        try file.handle.seek(toOffset: 0)
        let data = try file.handle.readToEnd() ?? Data()
        progress(UInt64(data.count / 2), UInt64(data.count))
        if let fillsOnReceive { throw VolumeFilled(volume: fillsOnReceive) }
        if holdsCopies {
            await withTaskCancellationHandler {
                await withCheckedContinuation { heldCopies.append($0) }
            } onCancel: {
                Task { await self.releaseCopies() }
            }
        }
        try Task.checkCancellation()
        received[destination] = data
        progress(UInt64(data.count), UInt64(data.count))
    }

    public func libraryVolume() async throws -> LibraryVolume {
        guard !volumeIsUnreadable else { throw FakeStoreError.unreadable }
        return volume
    }

    // Folders on another volume than the library's, and what is in them.
    public private(set) var otherVolumes: [URL] = []

    public func placeOnAnotherVolume(_ folder: URL) {
        otherVolumes.append(folder)
    }

    public func isOnLibraryVolume(_ url: URL, on volume: String?) async -> Bool {
        !otherVolumes.contains { url.standardizedFileURL.path.hasPrefix($0.standardizedFileURL.path) }
    }

    public func libraryFreeSpace() async throws -> VolumeSpace {
        guard !volumeIsUnreadable else { throw FakeStoreError.unreadable }
        return VolumeSpace(name: volume.name, free: volume.free)
    }

    // The volume once the deletes under way have finished; nil when none is.
    public private(set) var volumeAfterDeletes: LibraryVolume?
    public private(set) var settledDeletes = 0

    public func setDeletesUnderWay(freeing volume: LibraryVolume?) {
        volumeAfterDeletes = volume
    }

    public func settleDeletes(within limit: Duration) async -> Bool {
        guard let freed = volumeAfterDeletes else { return false }
        settledDeletes += 1
        volume = freed
        volumeAfterDeletes = nil
        return true
    }

    // MARK: - Thumbnails

    public private(set) var thumbnails: [VirtualMachineID: MachineThumbnail] = [:]
    public private(set) var thumbnailWrites = 0

    public func saveThumbnail(_ png: Data, for id: VirtualMachineID) async throws {
        thumbnailWrites += 1
        thumbnails[id] = MachineThumbnail(png: png, takenAt: .now)
    }

    public func thumbnail(of id: VirtualMachineID) async -> MachineThumbnail? {
        thumbnails[id]
    }

    // MARK: - Snapshots

    public private(set) var snapshotRecords: [VirtualMachineID: [SnapshotRecord]] = [:]
    public private(set) var stagedSnapshots: [VirtualMachineID: Set<UUID>] = [:]
    public private(set) var reverts: [(machine: VirtualMachineID, snapshot: UUID)] = []

    public func snapshots(of id: VirtualMachineID) async throws -> [SnapshotRecord] {
        snapshotListings += 1
        return snapshotRecords[id] ?? []
    }

    // The screens of snapshots, by snapshot, and what deleting each frees, which a test sets.
    public private(set) var screens: [UUID: Data] = [:]
    public private(set) var reclaimable: [UUID: UInt64] = [:]
    public private(set) var reclaimableReads = 0

    public func setReclaimable(_ bytes: UInt64, of snapshot: UUID) {
        reclaimable[snapshot] = bytes
    }

    // The snapshots staged with a suspension's memory.
    public private(set) var snapshotsOfSuspensions: Set<UUID> = []

    // Staging a snapshot fails with this until it is cleared, as a clone of the disk that fails.
    public private(set) var stagingFailure: (any Error)?

    public func failSnapshotStaging(with error: (any Error)?) {
        stagingFailure = error
    }

    private var holdsStaging = false
    private var heldStaging: [CheckedContinuation<Void, Never>] = []

    // Stagings wait, before they clone anything, until `releaseStaging()`.
    public func holdStaging() {
        holdsStaging = true
    }

    public func releaseStaging() {
        holdsStaging = false
        for staging in heldStaging { staging.resume() }
        heldStaging = []
    }

    public var heldStagingCount: Int { heldStaging.count }

    // A stopped machine's snapshot keeps its newest thumbnail as its screen.
    public func stageSnapshot(_ snapshot: UUID, of id: VirtualMachineID, withSuspendedMemory: Bool) async throws {
        if holdsStaging {
            await withCheckedContinuation { heldStaging.append($0) }
        }
        if let failure = failure ?? stagingFailure { throw failure }
        if withSuspendedMemory {
            guard suspensions[id] != nil else { throw ServiceError.storageFailed("the machine is not suspended") }
            snapshotsOfSuspensions.insert(snapshot)
        }
        stagedSnapshots[id, default: []].insert(snapshot)
        if let thumbnail = thumbnails[id] {
            screens[snapshot] = thumbnail.png
        }
    }

    public func commitSnapshot(_ record: SnapshotRecord, screen: Data?, of id: VirtualMachineID) async throws {
        if let failure { throw failure }
        stagedSnapshots[id]?.remove(record.id)
        if let screen {
            screens[record.id] = screen
        }
        snapshotRecords[id, default: []].append(record)
        if let code = firmwareFiles[bundle(for: id).firmwareCode.path] {
            snapshotFirmware[record.id] = code
        }
    }

    public func updateSnapshot(_ record: SnapshotRecord, of id: VirtualMachineID) async throws {
        if let failure { throw failure }
        guard let index = snapshotRecords[id]?.firstIndex(where: { $0.id == record.id }) else {
            throw ServiceError.noSuchSnapshot(record.id.uuidString)
        }
        snapshotRecords[id]?[index] = record
    }

    private var holdsScreens = false
    private var heldScreens: [CheckedContinuation<Void, Never>] = []

    // Reads of a snapshot's screen wait until `releaseScreens()`.
    public func holdScreens() {
        holdsScreens = true
    }

    public func releaseScreens() {
        holdsScreens = false
        for read in heldScreens { read.resume() }
        heldScreens = []
    }

    public var heldScreenCount: Int { heldScreens.count }

    public func snapshotScreen(_ snapshot: UUID, of id: VirtualMachineID) async throws -> Data? {
        if holdsScreens {
            await withCheckedContinuation { heldScreens.append($0) }
        }
        return screens[snapshot]
    }

    public func details(of record: SnapshotRecord, of id: VirtualMachineID, includingReclaimableBytes: Bool) async
        -> SnapshotDetails
    {
        if includingReclaimableBytes {
            reclaimableReads += 1
        }
        return SnapshotDetails(
            record: record, reclaimableBytes: includingReclaimableBytes ? reclaimable[record.id] : nil,
            hasScreen: screens[record.id] != nil, space: spaces[id]?.snapshot(record.id))
    }

    public func discardStagedSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async {
        stagedSnapshots[id]?.remove(snapshot)
    }

    // A deletion fails with this until it is cleared, as a move into the trash that fails.
    public private(set) var snapshotDeleteFailure: (any Error)?

    public func failSnapshotDeletes(with error: (any Error)?) {
        snapshotDeleteFailure = error
    }

    public func deleteSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws {
        if let snapshotDeleteFailure { throw snapshotDeleteFailure }
        snapshotRecords[id]?.removeAll { $0.id == snapshot }
        screens[snapshot] = nil
    }

    private var holdsReverts = false
    private var heldReverts: [CheckedContinuation<Void, Never>] = []

    // Reverts wait, before they change anything, until `releaseReverts()`.
    public func holdReverts() {
        holdsReverts = true
    }

    public func releaseReverts() {
        holdsReverts = false
        for revert in heldReverts { revert.resume() }
        heldReverts = []
    }

    public var heldRevertCount: Int { heldReverts.count }

    // A revert fails with this, before it changes anything, until it is cleared.
    private var revertFailure: (any Error)?

    public func failReverts(with error: (any Error)?) {
        revertFailure = error
    }

    public func revert(_ id: VirtualMachineID, to snapshot: UUID) async throws {
        if holdsReverts {
            await withCheckedContinuation { heldReverts.append($0) }
        }
        if let revertFailure { throw revertFailure }
        suspensions[id] = nil
        unreadableSuspensions[id] = nil
        reverts.append((id, snapshot))
        if let code = snapshotFirmware[snapshot] {
            firmwareFiles[bundle(for: id).firmwareCode.path] = code
        }
    }

    // MARK: - Firmware (ADR-0172)

    // Firmware files by path: a machine's firmware.fd, the cache's code; a path not set reads as `defaultFirmware`.
    public private(set) var firmwareFiles: [String: FirmwareFile] = [:]
    public private(set) var snapshotFirmware: [UUID: FirmwareFile] = [:]
    public private(set) var variableStores: [String: FirmwareVariableStore.Layout] = [:]
    public private(set) var firmwareReplacements: [(machine: VirtualMachineID, code: URL)] = []
    public var replaceFirmwareFailure: (any Error)?
    public static let defaultFirmware = FirmwareFile(
        size: FirmwareUpdate.codeSize, sha256: String(repeating: "0", count: 64))
    public static let defaultVariableStore = FirmwareVariableStore.Layout(
        fileSize: 64 << 20, volumeLength: 0xC0000, headerLength: 72, blocks: [.init(count: 3, length: 0x40000)],
        storeOffset: 72, storeSize: 0x3FFB8, workingBlock: .init(offset: 0x40000, writeQueueSize: 0x3FFE0))

    public func setFirmwareFile(_ file: FirmwareFile, at url: URL) {
        firmwareFiles[url.path] = file
    }

    public func setFirmware(_ file: FirmwareFile, of id: VirtualMachineID) {
        firmwareFiles[bundle(for: id).firmwareCode.path] = file
    }

    public func firmware(of id: VirtualMachineID) -> FirmwareFile? {
        firmwareFiles[bundle(for: id).firmwareCode.path]
    }

    public func setVariableStore(_ layout: FirmwareVariableStore.Layout, at url: URL) {
        variableStores[url.path] = layout
    }

    public func setReplaceFirmwareFailure(_ error: (any Error)?) {
        replaceFirmwareFailure = error
    }

    public func snapshotHoldsFirmware(_ snapshot: UUID, of id: VirtualMachineID) async -> Bool {
        snapshotFirmware[snapshot] != nil
    }

    public func firmwareFile(_ file: URL) async throws -> FirmwareFile {
        if let failure { throw failure }
        return firmwareFiles[file.path] ?? Self.defaultFirmware
    }

    public func variableStoreLayout(of file: URL) async throws -> FirmwareVariableStore.Layout {
        if let failure { throw failure }
        return variableStores[file.path] ?? Self.defaultVariableStore
    }

    public func replaceFirmware(of id: VirtualMachineID, with code: URL) async throws {
        if let replaceFirmwareFailure { throw replaceFirmwareFailure }
        firmwareReplacements.append((id, code))
        firmwareFiles[bundle(for: id).firmwareCode.path] = firmwareFiles[code.path] ?? Self.defaultFirmware
    }

    #if DEBUG
        // Each machine's SecureBootEnable as the Debug build's switch last wrote it.
        public private(set) var secureBootEnable: [VirtualMachineID: Bool] = [:]

        public func setSecureBootEnable(_ on: Bool, of id: VirtualMachineID) async throws {
            if let failure { throw failure }
            secureBootEnable[id] = on
        }
    #endif

    // MARK: - Suspensions (ADR-0064)

    public private(set) var suspensions: [VirtualMachineID: Suspension] = [:]
    // Suspensions whose record cannot be read, and why.
    public private(set) var unreadableSuspensions: [VirtualMachineID: String] = [:]
    public private(set) var discardedSuspensions: [VirtualMachineID] = []

    // As a worker's suspend leaves the bundle.
    public func suspend(_ id: VirtualMachineID, _ suspension: Suspension) {
        suspensions[id] = suspension
    }

    // As a record a later build no longer decodes.
    public func suspendUnreadably(_ id: VirtualMachineID, because reason: String) {
        unreadableSuspensions[id] = reason
    }

    public func suspension(of id: VirtualMachineID) async throws -> Suspension? {
        if let reason = unreadableSuspensions[id] { throw ServiceError.storageFailed(reason) }
        return suspensions[id]
    }

    public func discardSuspension(of id: VirtualMachineID) async throws {
        if let failure { throw failure }
        let held = suspensions.removeValue(forKey: id) != nil
        if unreadableSuspensions.removeValue(forKey: id) != nil || held {
            discardedSuspensions.append(id)
        }
    }

    // MARK: - After an update (ADR-0093)

    public private(set) var afterUpdates: [VirtualMachineID: AfterUpdate] = [:]
    // Every write and removal, in order, as (machine, action or nil for a removal).
    public private(set) var afterUpdateChanges: [(machine: VirtualMachineID, action: AfterUpdate.Action?)] = []
    public var afterUpdateFailure: (any Error)?

    public func afterUpdate(of id: VirtualMachineID) async throws -> AfterUpdate? {
        afterUpdates[id]
    }

    public func setAfterUpdate(_ afterUpdate: AfterUpdate, of id: VirtualMachineID) async throws {
        if let afterUpdateFailure { throw afterUpdateFailure }
        afterUpdates[id] = afterUpdate
        afterUpdateChanges.append((id, afterUpdate.action))
    }

    public func removeAfterUpdate(of id: VirtualMachineID) async throws {
        guard afterUpdates.removeValue(forKey: id) != nil else { return }
        afterUpdateChanges.append((id, nil))
    }

    public func failAfterUpdates(_ error: (any Error)?) {
        afterUpdateFailure = error
    }

    // MARK: - Disk images in pieces (ADR-0053)

    // A disk's layout until a test sets one.
    public static let fragmentedLayout = DiskLayout(extents: 300_000, compactedSize: 50 << 30)
    public private(set) var diskUsages: [VirtualMachineID: DiskUsage] = [:]
    public private(set) var layouts: [VirtualMachineID: DiskLayout] = [:]
    // How many times each machine's layout was counted.
    public private(set) var countings: [VirtualMachineID: Int] = [:]
    public private(set) var compactions: [VirtualMachineID] = []
    // What a compaction leaves, and the bytes it copies.
    private let compactedLayout = DiskLayout(extents: 60_000, compactedSize: 50 << 30)
    public private(set) var compactionFailure: (any Error)?
    private var holdsCountings = false
    private var heldCountings: [CheckedContinuation<Void, Never>] = []
    private var holdsCompactions = false
    private var heldCompactions: [CheckedContinuation<Void, Never>] = []

    public func setDiskUsage(_ usage: DiskUsage?, of id: VirtualMachineID) {
        diskUsages[id] = usage
    }

    // What the boot check finds on a machine's root disk: a loader until a test sets otherwise.
    public private(set) var rootDiskLoaders: [VirtualMachineID: Bool?] = [:]

    public func setRootDiskHoldsLoader(_ holds: Bool?, of id: VirtualMachineID) {
        rootDiskLoaders[id] = .some(holds)
    }

    public func setLayout(_ layout: DiskLayout, of id: VirtualMachineID) {
        layouts[id] = layout
    }

    public func setCompactionFailure(_ error: (any Error)?) {
        compactionFailure = error
    }

    // Counts wait until `releaseCountings()`, as on a disk in many pieces, and return the layout they began on.
    public func holdCountings() {
        holdsCountings = true
    }

    public func releaseCountings() {
        holdsCountings = false
        for counting in heldCountings { counting.resume() }
        heldCountings = []
    }

    // Compactions report half their work and wait until `releaseCompactions()` or their cancellation.
    public func holdCompactions() {
        holdsCompactions = true
    }

    public func releaseCompactions() {
        holdsCompactions = false
        for compaction in heldCompactions { compaction.resume() }
        heldCompactions = []
    }

    public func diskUsage(of id: VirtualMachineID) async -> DiskUsage? {
        diskUsages[id]
    }

    public func rootDiskHoldsLoader(of id: VirtualMachineID) async -> Bool? {
        rootDiskLoaders[id] ?? true
    }

    public func dataDiskUsage(of id: VirtualMachineID, _ disks: [DataDisk]) async -> [DataDiskUsage] {
        disks.enumerated().map { DataDiskUsage(number: $0 + 2, size: $1.size, allocated: $1.size / 2, from: $1.from) }
    }

    // MARK: - Exports (ADR-0147)

    // Each export's clone by the disk it cloned, opened over a file the test writes, already unlinked.
    public private(set) var exportClones: [(id: VirtualMachineID, disk: Int, job: JobID)] = []
    public var exportCloneContents = Data(repeating: 0x5A, count: 1 << 20)
    private var holdsExportClones = false
    private var heldExportClones: [CheckedContinuation<Void, Never>] = []

    public func holdExportClones() {
        holdsExportClones = true
    }

    public func releaseExportClones() {
        holdsExportClones = false
        for clone in heldExportClones { clone.resume() }
        heldExportClones = []
    }

    public var waitingExportClones: Int { heldExportClones.count }

    public func cloneDiskForExport(of id: VirtualMachineID, disk: Int, job: JobID) async throws -> FileHandle {
        if let failure { throw failure }
        if holdsExportClones {
            await withCheckedContinuation { heldExportClones.append($0) }
        }
        exportClones.append((id, disk, job))
        return try FakeHandedFiles.make(exportCloneContents, named: "disk-\(disk)").handle
    }

    // MARK: - Space and backups (ADR-0124)

    public private(set) var spaces: [VirtualMachineID: MachineSpace] = [:]
    public private(set) var spaceReads = 0
    // Whether each staging bundle was made out of backups, and each switch of every bundle.
    public private(set) var stagedOutOfBackups: [VirtualMachineID: Bool] = [:]
    public private(set) var backupSwitches: [Bool] = []
    public private(set) var backupFailure: (any Error)?

    public enum BackupEvent: Equatable, Sendable {
        case staged(VirtualMachineID, outOfBackups: Bool)
        case switched(outOfBackups: Bool)
    }

    public private(set) var backupEvents: [BackupEvent] = []
    private var heldClones: [CheckedContinuation<Void, Never>]?
    private var heldBackupSwitches: [CheckedContinuation<Void, Never>]?

    // Clones wait before they stage anything, and switches before they change any bundle, until released.
    public func holdClones() {
        heldClones = heldClones ?? []
    }

    public func releaseClones() {
        let held = heldClones ?? []
        heldClones = nil
        for clone in held { clone.resume() }
    }

    public var heldCloneCount: Int { heldClones?.count ?? 0 }

    public func holdBackupSwitches() {
        heldBackupSwitches = heldBackupSwitches ?? []
    }

    public func releaseBackupSwitches() {
        let held = heldBackupSwitches ?? []
        heldBackupSwitches = nil
        for backupSwitch in held { backupSwitch.resume() }
    }

    public var heldBackupSwitchCount: Int { heldBackupSwitches?.count ?? 0 }

    public func setSpace(_ space: MachineSpace?, of id: VirtualMachineID) {
        spaces[id] = space
    }

    public func failBackupSwitches(with error: (any Error)?) {
        backupFailure = error
    }

    public func space(of id: VirtualMachineID) async -> MachineSpace? {
        spaceReads += 1
        return spaces[id]
    }

    public func keepBundles(outOfBackups excluded: Bool) async throws {
        if heldBackupSwitches != nil {
            await withCheckedContinuation { heldBackupSwitches?.append($0) }
        }
        backupSwitches.append(excluded)
        backupEvents.append(.switched(outOfBackups: excluded))
        if let backupFailure { throw backupFailure }
    }

    public func layout(of id: VirtualMachineID) async throws -> DiskLayout {
        countings[id, default: 0] += 1
        let layout = layouts[id] ?? Self.fragmentedLayout
        if holdsCountings {
            await withCheckedContinuation { heldCountings.append($0) }
        }
        return layout
    }

    public func compactDisk(of id: VirtualMachineID, progress: @escaping @Sendable (UInt64) -> Void) async throws
        -> UInt64
    {
        compactions.append(id)
        let total = (layouts[id] ?? Self.fragmentedLayout).compactedSize
        progress(total / 2)
        if holdsCompactions {
            await withTaskCancellationHandler {
                await withCheckedContinuation { heldCompactions.append($0) }
            } onCancel: {
                Task { await self.releaseCompactions() }
            }
        }
        try Task.checkCancellation()
        if let compactionFailure { throw compactionFailure }
        progress(total)
        layouts[id] = compactedLayout
        return compactedLayout.compactedSize
    }

    // MARK: - Disk growth (ADR-0088)

    public private(set) var growths: [(machine: VirtualMachineID, plan: DiskGrowthPlan)] = []
    // What the host writes beside the growth, as for a macOS disk's recovery container.
    public private(set) var growthHostWrites: UInt64 = 0
    // Thrown by the plan, as a layout that cannot grow does, or by the growth before the image grew.
    public private(set) var growthPlanFailure: (any Error)?
    public private(set) var growthFailure: (any Error)?
    private var holdsGrowths = false
    private var heldGrowths: [CheckedContinuation<Void, Never>] = []

    public func setGrowthHostWrites(_ bytes: UInt64) {
        growthHostWrites = bytes
    }

    public func setGrowthPlanFailure(_ error: (any Error)?) {
        growthPlanFailure = error
    }

    public func setGrowthFailure(_ error: (any Error)?) {
        growthFailure = error
    }

    // Growths report half their work and wait until `releaseGrowths()` or their cancellation.
    public func holdGrowths() {
        holdsGrowths = true
    }

    public func releaseGrowths() {
        holdsGrowths = false
        for growth in heldGrowths { growth.resume() }
        heldGrowths = []
    }

    public var heldGrowthCount: Int { heldGrowths.count }

    public func growthPlan(of id: VirtualMachineID, to size: UInt64, system: GuestOperatingSystem) async throws
        -> DiskGrowthPlan
    {
        if let growthPlanFailure { throw growthPlanFailure }
        let current = diskUsages[id]?.size ?? configurations[id]?.diskSize ?? 0
        return DiskGrowthPlan(current: current, size: size, hostWrites: growthHostWrites)
    }

    // The image's size follows, as stat reads it.
    public func growDisk(
        of id: VirtualMachineID, _ plan: DiskGrowthPlan, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        growths.append((id, plan))
        progress(0.5)
        if holdsGrowths {
            await withTaskCancellationHandler {
                await withCheckedContinuation { heldGrowths.append($0) }
            } onCancel: {
                Task { await self.releaseGrowths() }
            }
        }
        try Task.checkCancellation()
        if let growthFailure { throw growthFailure }
        progress(1)
        if var usage = diskUsages[id] {
            usage.size = plan.size
            diskUsages[id] = usage
        }
    }

    // MARK: - SSH

    public nonisolated var sshConfiguration: URL { URL(filePath: "/fake/SSH/config") }
    public private(set) var sshKeys: [VirtualMachineID: SSHPublicKey] = [:]
    public private(set) var keysMade = 0
    public private(set) var pins: [VirtualMachineID: (alias: String, keys: [SSHPublicKey])] = [:]
    public private(set) var writtenSSHConfigurations: [String] = []
    public var sshConfigurationFailure: (any Error)?
    public var pinReadFailure: (any Error)?
    private var holdsSSHWrite = false
    private var heldSSHWrite: CheckedContinuation<Void, Never>?
    private var heldSSHWriteWaiters: [CheckedContinuation<Void, Never>] = []

    public func setSSHConfigurationFailure(_ error: (any Error)?) {
        sshConfigurationFailure = error
    }

    public func setPinReadFailure(_ error: (any Error)?) {
        pinReadFailure = error
    }

    // The next write of the ssh configuration waits in the store until `releaseSSHWrite()`.
    public func holdSSHWrite() {
        holdsSSHWrite = true
    }

    public func untilSSHWriteIsHeld() async {
        guard heldSSHWrite == nil else { return }
        await withCheckedContinuation { heldSSHWriteWaiters.append($0) }
    }

    public func releaseSSHWrite() {
        heldSSHWrite?.resume()
        heldSSHWrite = nil
    }

    // A key of its own for each machine, as ssh-keygen makes them.
    public func sshKey(for id: VirtualMachineID, name: String) async throws -> SSHPublicKey {
        if let failure { throw failure }
        if let key = sshKeys[id] { return key }
        keysMade += 1
        let key = try FakeSSHKeys.ed25519(UInt8(truncatingIfNeeded: keysMade))
        sshKeys[id] = key
        return key
    }

    public func pinnedHostKeys(for id: VirtualMachineID) async throws -> [SSHPublicKey]? {
        if let pinReadFailure { throw pinReadFailure }
        return pins[id]?.keys
    }

    public func pinHostKeys(_ keys: [SSHPublicKey], alias: String, for id: VirtualMachineID) async throws {
        if let failure { throw failure }
        pins[id] = (alias, keys)
    }

    public func writeSSHConfiguration(_ text: String) async throws {
        if holdsSSHWrite {
            holdsSSHWrite = false
            await withCheckedContinuation { continuation in
                heldSSHWrite = continuation
                for waiter in heldSSHWriteWaiters { waiter.resume() }
                heldSSHWriteWaiters = []
            }
        }
        if let sshConfigurationFailure { throw sshConfigurationFailure }
        writtenSSHConfigurations.append(text)
    }

    // MARK: - Volumes (ADR-0159)

    public static let startupVolume = "4B3C1D2E-0000-4000-8000-000000000001"
    public private(set) var knownVolumes = [
        MachineVolume(id: FakeMachineStore.startupVolume, name: "Macintosh HD", isStartup: true)
    ]
    // The volume of each machine and creation not on the startup volume.
    public private(set) var placedOn: [VirtualMachineID: String] = [:]
    public private(set) var offline: [OfflineMachine] = []
    public private(set) var offlinePlaces: [VirtualMachineID: String] = [:]
    public private(set) var moves: [(machine: VirtualMachineID, volume: String)] = []
    public private(set) var spaceOnVolumes: [String: LibraryVolume] = [:]
    // What a move copies, and the failure it ends with halfway; a held move waits for `releaseMoves()`.
    public var moveSizeOfBundles: UInt64 = 8 << 30
    public private(set) var moveFailure: (any Error)?
    private var heldMoves: [CheckedContinuation<Void, Never>]?

    public func addVolume(_ volume: MachineVolume, space: LibraryVolume? = nil) {
        knownVolumes.removeAll { $0.id == volume.id }
        knownVolumes.append(volume)
        if let space {
            spaceOnVolumes[volume.id] = space
        }
    }

    public func place(_ id: VirtualMachineID, onVolume volume: String) {
        placedOn[id] = volume
    }

    // Its machines go offline, kept as listed, and come back with `attach`.
    public func detach(_ volume: String) {
        guard let index = knownVolumes.firstIndex(where: { $0.id == volume }) else { return }
        knownVolumes[index].isAttached = false
        knownVolumes[index].refusal = .notAttached
        for (id, on) in placedOn where on == volume {
            guard let configuration = configurations[id] else { continue }
            offline.append(
                OfflineMachine(configuration: configuration, volume: knownVolumes[index].name, volumeID: volume))
            offlinePlaces[id] = volume
            configurations[id] = nil
        }
    }

    public func attach(_ volume: String) {
        guard let index = knownVolumes.firstIndex(where: { $0.id == volume }) else { return }
        knownVolumes[index].isAttached = true
        knownVolumes[index].refusal = nil
        for machine in offline where offlinePlaces[machine.configuration.id] == volume {
            configurations[machine.configuration.id] = machine.configuration
            offlinePlaces[machine.configuration.id] = nil
        }
        offline.removeAll { offlinePlaces[$0.configuration.id] == nil }
    }

    public func setMoveFailure(_ error: (any Error)?) {
        moveFailure = error
    }

    public func holdMoves() {
        heldMoves = heldMoves ?? []
    }

    public func releaseMoves() {
        let held = heldMoves ?? []
        heldMoves = nil
        for move in held { move.resume() }
    }

    public var waitingMoves: Int {
        heldMoves?.count ?? 0
    }

    public nonisolated func libraryFolders() -> [URL] {
        [library]
    }

    public func volumes() async -> [MachineVolume] {
        knownVolumes.map { volume in
            var volume = volume
            volume.machines =
                volume.isAttached
                ? configurations.keys.filter { (placedOn[$0] ?? Self.startupVolume) == volume.id }.count
                : offlinePlaces.values.filter { $0 == volume.id }.count
            return volume
        }
    }

    public func offlineMachines() async -> [OfflineMachine] {
        offline
    }

    public func volume(of id: VirtualMachineID) async -> MachineVolume? {
        let volume = placedOn[id] ?? offlinePlaces[id] ?? records[id]?.request.volume ?? Self.startupVolume
        return await volumes().first { $0.id == volume }
    }

    public func libraryVolume(on volume: String?) async throws -> LibraryVolume {
        guard let volume, volume != Self.startupVolume else { return try await libraryVolume() }
        guard let known = knownVolumes.first(where: { $0.id == volume }) else {
            throw VolumeProblem.noSuchVolume(volume)
        }
        guard known.isAttached else { throw VolumeProblem.volume(.notAttached, volume: known.name, format: nil) }
        return spaceOnVolumes[volume] ?? LibraryVolume(name: known.name, available: 1 << 40, free: 1 << 40)
    }

    public func moveSize(of id: VirtualMachineID) async throws -> UInt64 {
        guard configurations[id] != nil else { throw FakeStoreError.unreadable }
        return moveSizeOfBundles
    }

    // Half the copy, then the failure set, a cancel or the rest; a bundle that did not move stays where it was.
    public func move(_ id: VirtualMachineID, to volume: String, progress: @escaping @Sendable (MoveProgress) -> Void)
        async throws
    {
        guard configurations[id] != nil else { throw FakeStoreError.unreadable }
        let total = moveSizeOfBundles
        progress(MoveProgress(copied: total / 2, total: total))
        if heldMoves != nil {
            await withTaskCancellationHandler {
                await withCheckedContinuation { heldMoves?.append($0) }
            } onCancel: {
                Task { await self.releaseMoves() }
            }
        }
        try Task.checkCancellation()
        if let moveFailure { throw moveFailure }
        progress(MoveProgress(copied: total, checked: total, total: total))
        moves.append((id, volume))
        placedOn[id] = volume == Self.startupVolume ? nil : volume
    }
}

// Keys of the shape ssh-keygen writes, told apart by one byte.
public enum FakeSSHKeys {
    public static let command = URL(filePath: "/Applications/OSMates.app/Contents/Helpers/osmates")

    public static func ed25519(_ seed: UInt8) throws -> SSHPublicKey {
        try SSHPublicKey(line: line(seed))
    }

    public static func line(_ seed: UInt8, comment: String = "root@fake") -> String {
        let type = Array("ssh-ed25519".utf8)
        var blob = Data([0, 0, 0, UInt8(type.count)] + type + [0, 0, 0, 32])
        blob.append(Data(repeating: seed, count: 32))
        return "ssh-ed25519 \(blob.base64EncodedString()) \(comment)"
    }
}

// The person's ssh configuration, which a test may change as the person would.
public final class FakePersonSSHConfiguration: PersonSSHConfiguration {
    private let state: Mutex<[String]>

    public init(_ patterns: [String] = []) {
        state = Mutex(patterns)
    }

    public var patterns: [String] {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    public func hostPatterns() async -> [String] {
        patterns
    }
}

public enum FakeStoreError: Error {
    case noCreation, noMedia, unreadable
}

public actor FakeImageProvider: ImageProvider {
    public nonisolated let directory = URL(filePath: "/fake/Images", directoryHint: .isDirectory)
    public private(set) var requests: [String] = []
    public var failure: (any Error)?
    public private(set) var cancelledDownloads = 0
    private var waiting = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var cached: Set<String> = []
    private var sizes: [URL: UInt64] = [:]
    public private(set) var sizeRequests: [URL] = []
    private var parts: [String: UInt64] = [:]
    private var holdsSizes = false
    private var heldSizes: [CheckedContinuation<Void, Never>] = []
    private var steps: [CreationStep] = [
        .downloading(received: 0, total: 100), .downloading(received: 100, total: 100), .verifying, .unpacking,
    ]

    public init() {}

    public func setFailure(_ error: (any Error)?) {
        failure = error
    }

    public func setSteps(_ steps: [CreationStep]) {
        self.steps = steps
    }

    public func setSize(_ size: UInt64, of url: URL) {
        sizes[url] = size
    }

    public func cache(_ id: String) {
        cached.insert(id)
    }

    // What an earlier download of the image, by its id or the restore image's `macos-<build>`, kept.
    public func setDownloadedPart(_ bytes: UInt64, of id: String) {
        parts[id] = bytes
    }

    // A move of the cache: refused with `busy`, else held until it ends (ADR-0068).
    public private(set) var isHeldForMove = false
    public private(set) var moveHolds = 0
    private var busy = false

    public func setBusy(_ busy: Bool) {
        self.busy = busy
    }

    public func beginMove() async throws {
        if busy { throw ServiceError.imageCacheRefused(.downloading) }
        isHeldForMove = true
        moveHolds += 1
    }

    public func endMove() async {
        isHeldForMove = false
    }

    // Downloads wait after their first step until `release()` or their cancellation.
    public func holdRequests() {
        waiting = true
    }

    public func release() {
        waiting = false
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    private func download(_ id: String, progress: ImageProgress) async throws {
        requests.append(id)
        for (index, step) in steps.enumerated() {
            progress(step)
            if index == 0, waiting {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { waiters.append($0) }
                } onCancel: {
                    Task { await self.release() }
                }
            }
            if Task.isCancelled {
                cancelledDownloads += 1
                throw CancellationError()
            }
        }
        if let failure { throw failure }
        cached.insert(id)
    }

    public func restoreImage(_ image: RestoreImage, progress: @escaping ImageProgress) async throws -> URL {
        try await download("\(RestoreImage.catalogID)-\(image.build)", progress: progress)
        return URL(filePath: "/fake/Images/macos-\(image.build)/restore.ipsw")
    }

    // The build Debian offers, and the newest the cache holds; a version names its folder (ADR-0172).
    public var firmwareVersion = "1"
    public var cachedFirmwareVersion: String?

    public func setFirmwareVersion(_ version: String, cached: String? = nil) {
        firmwareVersion = version
        cachedFirmwareVersion = cached
    }

    public static func firmware(_ package: FirmwarePackage, version: String) -> UEFIFirmware {
        let entry = URL(filePath: "/fake/Images/\(package.id)-\(version)", directoryHint: .isDirectory)
        return UEFIFirmware(
            code: entry.appending(path: "code.fd"), variables: entry.appending(path: "variables.fd"), version: version)
    }

    public func firmware(_ package: FirmwarePackage) async throws -> UEFIFirmware {
        requests.append(package.id)
        if let failure { throw failure }
        return Self.firmware(package, version: firmwareVersion)
    }

    public func cachedFirmware(_ package: FirmwarePackage) async -> UEFIFirmware? {
        cachedFirmwareVersion.map { Self.firmware(package, version: $0) }
    }

    public private(set) var limits: [UInt64] = []

    public func baseImage(of image: GuestImage, limit: UInt64, progress: @escaping ImageProgress) async throws
        -> BaseImage
    {
        limits.append(limit)
        try await download(image.id, progress: progress)
        return BaseImage(
            url: URL(filePath: "/fake/Images/\(image.id).img"),
            digest: FileDigest(algorithm: image.digestAlgorithm, hex: "ab"),
            info: DiskImageInfo(
                format: .raw, virtualSize: 3 << 30, bootLoader: catalogLoaderSigners.map { _ in Self.catalogLoader },
                loaderSigners: catalogLoaderSigners))
    }

    // What the catalog's images' loaders are signed with; nil, as by default, leaves their machines' stores alone
    // (ADR-0167).
    public private(set) var catalogLoaderSigners: [String]?
    public static let catalogLoader = "\\EFI\\BOOT\\BOOTAA64.EFI on partition 15 (EFI system)"

    public func setCatalogLoaderSigners(_ signers: [String]?) {
        catalogLoaderSigners = signers
    }

    // MARK: - Disk images by file or URL (ADR-0090)

    // What a disk image unpacks to, what inspection and a checksum file give, and the checksum file found beside an
    // image.
    public private(set) var diskImageInfo = DiskImageInfo(
        format: .qcow2, virtualSize: 10 << 30, allocated: 2 << 30, bootLoader: "\\EFI\\BOOT\\BOOTAA64.EFI")
    public let listedDigest = FileDigest(algorithm: .sha256, hex: String(repeating: "c", count: 64))
    public private(set) var offered: [URL: URL] = [:]
    public private(set) var diskImageFailure: (any Error)?
    // What each call asked for, in order.
    public private(set) var diskImageRequests: [(source: DiskImageSource, handed: Bool, digest: FileDigest?)] = []
    public private(set) var digestRequests: [ImageChecksum] = []
    public private(set) var inspections: [String] = []
    public private(set) var removedPartials: [FileDigest] = []
    private var cachedDigests: Set<FileDigest> = []
    private var digestParts: [FileDigest: UInt64] = [:]

    public func setDiskImageInfo(_ info: DiskImageInfo) {
        diskImageInfo = info
    }

    public func offer(_ checksum: URL, for image: URL) {
        offered[image] = checksum
    }

    public func setDiskImageFailure(_ error: (any Error)?) {
        diskImageFailure = error
    }

    public func cache(_ digest: FileDigest) {
        cachedDigests.insert(digest)
    }

    // A handed file's digest is the SHA-256 the fake gives every file.
    public static let handedDigest = FileDigest(algorithm: .sha256, hex: String(repeating: "d", count: 64))

    public func diskImage(
        _ source: DiskImageSource, file: HandedFile?, digest: FileDigest?, limit: UInt64,
        progress: @escaping ImageProgress
    ) async throws -> BaseImage {
        diskImageRequests.append((source, file != nil, digest))
        limits.append(limit)
        let key: FileDigest
        switch source {
        case .download:
            guard let digest else { throw FakeStoreError.noMedia }
            key = digest
            if !cachedDigests.contains(digest) {
                try await download("url-\(digest.hex)", progress: progress)
            }
        case .file(let name):
            if let digest, cachedDigests.contains(digest) {
                key = digest
            } else {
                guard file != nil else { throw DiskImageFileNeeded(file: name) }
                key = Self.handedDigest
                try await download("file-\(key.hex)", progress: progress)
            }
        }
        if let diskImageFailure { throw diskImageFailure }
        cachedDigests.insert(key)
        return BaseImage(url: URL(filePath: "/fake/Images/\(key.hex)/disk.img"), digest: key, info: diskImageInfo)
    }

    public func resolveDigest(_ checksum: ImageChecksum, image: URL) async throws -> FileDigest {
        digestRequests.append(checksum)
        if case .digest(let digest) = checksum { return digest }
        return listedDigest
    }

    public func inspect(_ file: HandedFile) async throws -> DiskImageInfo {
        inspections.append(file.name)
        if let diskImageFailure { throw diskImageFailure }
        return diskImageInfo
    }

    // Reads every Windows ISO as Microsoft's 26300 one, unless told otherwise (ADR-0115).
    public private(set) var windowsMediaReads: [String] = []
    public private(set) var windowsReading = WindowsMediaReading.media(WindowsMediaSamples.microsoft26300)
    public private(set) var windowsReadings: [String: WindowsMediaReading] = [:]

    public func setWindowsReading(_ reading: WindowsMediaReading, for name: String? = nil) {
        if let name {
            windowsReadings[name] = reading
        } else {
            windowsReading = reading
        }
    }

    public func windowsMedia(of file: HandedFile) async throws -> WindowsMediaReading {
        windowsMediaReads.append(file.name)
        return windowsReadings[file.name] ?? windowsReading
    }

    // What an ISO's reading answers, by its name; an ISO without one has an arm64 loader.
    public private(set) var installerDiscReadings: [String: Result<DiskImageInfo, ServiceError>] = [:]
    public private(set) var installerDiscReads: [String] = []

    public func setInstallerDiscReading(_ reading: Result<DiskImageInfo, ServiceError>, for name: String) {
        installerDiscReadings[name] = reading
    }

    public func installerDisc(of file: HandedFile) async throws -> DiskImageInfo {
        installerDiscReads.append(file.name)
        return try installerDiscReadings[file.name]?.get()
            ?? DiskImageInfo(
                format: .raw, bootLoader: #"\EFI\BOOT\BOOTAA64.EFI on partition 2 (EFI system)"#, loaderSigners: [])
    }

    public func offeredChecksum(for url: URL) async -> URL? {
        offered[url]
    }

    public func isCached(_ digest: FileDigest) async -> Bool {
        cachedDigests.contains(digest)
    }

    public func downloadedPart(of digest: FileDigest) async -> UInt64 {
        digestParts[digest] ?? 0
    }

    public func removePartial(_ digest: FileDigest) async {
        removedPartials.append(digest)
    }

    public func isCached(_ image: GuestImage) async -> Bool {
        cached.contains(image.id)
    }

    public func isCached(_ image: RestoreImage) async -> Bool {
        cached.contains("\(RestoreImage.catalogID)-\(image.build)")
    }

    // Questions for a download's size wait until `releaseSizes()`.
    public func holdSizes() {
        holdsSizes = true
    }

    public func releaseSizes() {
        holdsSizes = false
        for waiter in heldSizes { waiter.resume() }
        heldSizes = []
    }

    public var sizeQuestionsHeld: Int {
        heldSizes.count
    }

    public func downloadSize(of url: URL) async -> UInt64? {
        sizeRequests.append(url)
        if holdsSizes {
            await withCheckedContinuation { heldSizes.append($0) }
        }
        return sizes[url]
    }

    public func downloadedPart(of image: GuestImage) async -> UInt64 {
        parts[image.id] ?? 0
    }

    public func downloadedPart(of image: RestoreImage) async -> UInt64 {
        parts["\(RestoreImage.catalogID)-\(image.build)"] ?? 0
    }
}

// The Mac's name servers, routes and firewall as a test sets them; an address without a route of its own takes the
// internet's.
public final class FakeHostNetwork: HostNetwork {
    private struct State {
        var servers: [IPv4Address]
        var searchDomains: [String] = []
        var internet: HostRoute?
        var subnetRoutes: [(subnet: IPv4Subnet, interface: String)] = []
        var firewall: [String]
        var mtus: [String: Int] = [:]
        var watchers: [UUID: AsyncStream<Void>.Continuation] = [:]
    }

    private let state: Mutex<State>

    public init(
        _ servers: [IPv4Address] = [], internet: HostRoute? = HostRoute(interface: "en1", isTunnel: false),
        firewall: [String] = ["Firewall is disabled. (State = 0)", "Firewall stealth mode is off"]
    ) {
        state = Mutex(State(servers: servers, internet: internet, firewall: firewall))
    }

    public var servers: [IPv4Address] {
        get { state.withLock { $0.servers } }
        set { state.withLock { $0.servers = newValue } }
    }

    public var internet: HostRoute? {
        get { state.withLock { $0.internet } }
        set { state.withLock { $0.internet = newValue } }
    }

    // As a VPN that adds its domain changes them, with the path change it makes.
    public func setSearchDomains(_ domains: [String]) {
        let watchers = state.withLock { state in
            state.searchDomains = domains
            return Array(state.watchers.values)
        }
        for watcher in watchers {
            watcher.yield()
        }
    }

    // Without a path change, as the Mac may change them.
    public func setSearchDomainsQuietly(_ domains: [String]) {
        state.withLock { $0.searchDomains = domains }
    }

    public func searchDomains() -> [String] {
        state.withLock { $0.searchDomains }
    }

    public var firewall: [String] {
        get { state.withLock { $0.firewall } }
        set { state.withLock { $0.firewall = newValue } }
    }

    // A route of the Mac's own into a range, as its local network's or a VPN's.
    public func route(_ subnet: IPv4Subnet, through interface: String) {
        state.withLock { $0.subnetRoutes.append((subnet, interface)) }
    }

    public func interface(routing subnet: IPv4Subnet) -> String? {
        state.withLock { state in
            state.subnetRoutes.filter { $0.subnet.overlaps(subnet) }
                .min { $0.subnet.prefixLength < $1.subnet.prefixLength }?.interface
        }
    }

    // The internet's route through a new interface, as a VPN turned on or off moves it, and the path change it makes.
    public func moveInternet(to route: HostRoute?, mtu: Int? = nil) {
        let watchers = state.withLock { state in
            state.internet = route
            if let route, let mtu { state.mtus[route.interface] = mtu }
            return Array(state.watchers.values)
        }
        for watcher in watchers {
            watcher.yield()
        }
    }

    public var pathWatchers: Int {
        state.withLock { $0.watchers.count }
    }

    public func mtu(toward destination: IPv4Address) -> Int? {
        state.withLock { state in state.internet.flatMap { state.mtus[$0.interface] } }
    }

    public func pathChanges() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
        let id = UUID()
        state.withLock { $0.watchers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.watchers.removeValue(forKey: id) }
        }
        return stream
    }

    public func nameservers() -> [IPv4Address] {
        servers
    }

    public func route(toward destination: IPv4Address) -> HostRoute? {
        state.withLock { $0.internet }
    }

    public func firewallState() async -> [String] {
        firewall
    }
}

// Apple's newest restore image, and what an IPSW file turns out to be.
public final class FakeRestoreImageCatalog: RestoreImageCatalog {
    public static let latest = RestoreImage(
        url: URL(string: "https://updates.cdn-apple.com/fake/Restore.ipsw") ?? URL(filePath: "/"),
        build: "26A434", version: "27.0.1", minimumCPUCount: 2, minimumMemorySize: 4 << 30)

    public struct Refused: Error, CustomStringConvertible {
        public var description: String
    }

    private let state = Mutex<
        (file: Result<RestoreImage, any Error>?, loaded: [URL], asked: Int, refusal: String?)
    >((nil, [], 0, nil))
    private let models = Mutex<(runs: Bool?, asked: [URL])>((true, []))

    public init() {}

    // Every bundle's hardware model runs here unless a test says otherwise; nil is a file that is not a model.
    public func setHardwareModelRuns(_ runs: Bool?) {
        models.withLock { $0.runs = runs }
    }

    public var hardwareModelsAsked: [URL] {
        models.withLock { $0.asked }
    }

    public func runs(hardwareModelAt file: URL) async -> Bool? {
        models.withLock { models in
            models.asked.append(file)
            return models.runs
        }
    }

    // A file loads as `image`, or is refused for `reason`; without either, as the newest image.
    public func setFile(_ image: RestoreImage) {
        state.withLock { $0.file = .success(image) }
    }

    public func refuseFiles(_ reason: String) {
        state.withLock { $0.file = .failure(Refused(description: reason)) }
    }

    // As Virtualization.framework refuses a file, or as this Mac cannot run its macOS (ADR-0104).
    public func refuseFiles(as problem: RestoreImageProblem) {
        state.withLock { $0.file = .failure(problem) }
    }

    public var loaded: [URL] {
        state.withLock { $0.loaded }
    }

    // How often Apple was asked for the newest image.
    public var latestRequests: Int {
        state.withLock { $0.asked }
    }

    // As when Apple cannot be reached.
    public func refuseLatest(_ reason: String?) {
        state.withLock { $0.refusal = reason }
    }

    public func latest() async throws -> RestoreImage {
        let refusal = state.withLock { state in
            state.asked += 1
            return state.refusal
        }
        if let refusal { throw Refused(description: refusal) }
        return Self.latest
    }

    public func image(at file: URL) async throws -> RestoreImage {
        let result = state.withLock { state in
            state.loaded.append(file)
            return state.file
        }
        var image = try result?.get() ?? Self.latest
        image.url = file
        return image
    }
}

public final class FakeSecretStore: ReplaceableSecretStore {
    // What a locked or refusing keychain throws.
    public struct Refusal: Error, Hashable, Sendable {}

    private let secrets = Mutex<[String: String]>([:])
    private let refusals = Mutex<(reads: Bool, writes: Bool, removals: Bool)>((false, false, false))
    private let lock = Mutex((locked: false, skips: false))
    private let replacements = Mutex(0)

    public init() {}

    public var keys: Set<String> {
        secrets.withLock { Set($0.keys) }
    }

    // Reads and replacements throw SecretLocked, as a keychain that would have to ask the person.
    public var isLocked: Bool {
        get { lock.withLock { $0.locked } }
        set { lock.withLock { $0.locked = newValue } }
    }

    // Skips every secret, as a quiet keychain search skips one it would ask about.
    public var skipsSecrets: Bool {
        get { lock.withLock { $0.skips } }
        set { lock.withLock { $0.skips = newValue } }
    }

    // How many replacements changed a secret, each in place.
    public var replaced: Int {
        replacements.withLock { $0 }
    }

    public func replaceSecret(_ secret: String, for key: String) throws {
        if isLocked || refusesWrites || (skipsSecrets && secrets.withLock { $0[key] != nil }) {
            throw SecretLocked(key: key)
        }
        secrets.withLock { $0[key] = secret }
        replacements.withLock { $0 += 1 }
    }

    public var refusesReads: Bool {
        get { refusals.withLock { $0.reads } }
        set { refusals.withLock { $0.reads = newValue } }
    }

    // Reads but takes no new secret, as a keychain that would ask before a change.
    public var refusesWrites: Bool {
        get { refusals.withLock { $0.writes } }
        set { refusals.withLock { $0.writes = newValue } }
    }

    public var refusesRemovals: Bool {
        get { refusals.withLock { $0.removals } }
        set { refusals.withLock { $0.removals = newValue } }
    }

    public func store(_ secret: String, for key: String) throws {
        if refusesWrites { throw SecretLocked(key: key) }
        secrets.withLock { $0[key] = secret }
    }

    public func secret(for key: String) throws -> String? {
        if refusesReads { throw Refusal() }
        if isLocked { throw SecretLocked(key: key) }
        if skipsSecrets { return nil }
        return secrets.withLock { $0[key] }
    }

    public func removeSecret(for key: String) throws {
        if refusesRemovals { throw Refusal() }
        if skipsSecrets { return }
        _ = secrets.withLock { $0.removeValue(forKey: key) }
    }
}

extension HostCapacity {
    // A Mac with 10 processors and 32 GiB.
    public static let fake = HostCapacity(
        processorCount: 10, memorySize: 32 << 30,
        virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)))

    // The same Mac on OSMates' floor, macOS 26.4 (ADR-0221).
    public static let fakeOnTheFloor: HostCapacity = {
        var host = HostCapacity.fake
        host.macOS = .floor
        return host
    }()
}

extension MachineLibrary {
    public static func fake(
        store: any MachineStore = FakeMachineStore(),
        images: FakeImageProvider = FakeImageProvider(),
        restoreImages: FakeRestoreImageCatalog = FakeRestoreImageCatalog(),
        secrets: FakeSecretStore = FakeSecretStore(),
        hostNetwork: FakeHostNetwork = FakeHostNetwork(),
        host: HostCapacity = .fake,
        defaultUser: String = "me",
        personSSH: FakePersonSSHConfiguration = FakePersonSSHConfiguration(),
        macName: String = "dats-mac", bundleLock: FakeBundleLock = FakeBundleLock(), appBuild: AppBuild? = nil,
        hostBuild: String? = nil, gate: UpdateGate = UpdateGate(), protecting: [URL] = [],
        settings: FakeLibrarySettings = FakeLibrarySettings(), hostLocale: FakeHostLocale = FakeHostLocale(),
        importer: FakeMachineImporter = FakeMachineImporter(),
        exporter: FakeDiskExporter = FakeDiskExporter(),
        hostXcode: FakeHostXcode = FakeHostXcode(),
        log: @escaping @Sendable (String) -> Void = { _ in },
        egressFolder: URL? = nil, discClones: URL = URL(filePath: "/fake/Discs", directoryHint: .isDirectory),
        imageCache: ImageCacheLocation? = nil
    ) -> MachineLibrary {
        MachineLibrary(
            store: store, images: images, restoreImages: restoreImages, secrets: secrets, hostNetwork: hostNetwork,
            bundleLock: bundleLock, settings: settings, hostLocale: hostLocale, importer: importer,
            exporter: exporter, hostXcode: hostXcode, host: host,
            defaultUser: defaultUser,
            sshCommand: FakeSSHKeys.command,
            personSSH: personSSH, macName: macName, hostBuild: hostBuild, appBuild: appBuild, gate: gate,
            protecting: protecting, log: log, egressFolder: egressFolder, discClones: discClones,
            imageCache: imageCache)
    }
}

// A file a test hands over as a client does: open, and reachable through its descriptor alone.
public enum FakeHandedFiles {
    // `opened` is where the client says it opened the file, as the app's panel and drops give it.
    public static func make(_ contents: Data, named name: String, opened: URL? = nil) throws -> HandedFile {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-handed-\(UUID().uuidString)")
        try contents.write(to: url)
        let handle = try FileHandle(forReadingFrom: url)
        try FileManager.default.removeItem(at: url)
        return HandedFile(handle: handle, name: name, url: opened)
    }
}
