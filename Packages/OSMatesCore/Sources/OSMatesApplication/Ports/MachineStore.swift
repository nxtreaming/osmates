import Foundation
import OSMatesDomain

// What an imported Windows machine's firmware starts from (ADR-0117).
public struct WindowsImportFirmware: Sendable {
    public var firmware: UEFIFirmware
    public var boot: WindowsBoot
    public var clock: RealTimeClockOffset

    public init(firmware: UEFIFirmware, boot: WindowsBoot, clock: RealTimeClockOffset) {
        self.firmware = firmware
        self.boot = boot
        self.clock = clock
    }
}

public protocol MachineStore: Sendable {
    // Every library machine whose volume is attached. A bundle counts only under its identifier's name, in the one
    // library that holds that identifier: a copy Finder made, there or on another volume, stays out (ADR-0159).
    func machines() async throws -> [MachineConfiguration]
    // One bundle's configuration; nil when the library has no readable bundle of that machine.
    func machine(_ id: VirtualMachineID) async throws -> MachineConfiguration?
    // Replaces the seed of a stopped machine, so that it carries the current guest agent.
    func writeSeed(_ seed: CloudInitSeed, for id: VirtualMachineID) async throws
    func delete(_ id: VirtualMachineID) async throws
    // The security key's sealed passkeys go at once, as when the person turns the key off (ADR-0199).
    func removeSecurityKey(of id: VirtualMachineID) async throws
    func bundle(for id: VirtualMachineID) -> MachineBundle
    // The bytes of a bundle's machine identifier: a regular file of at most 4 KiB, read without following a link; nil
    // when it has none, as before a first start. Read at once, so that osmatesd compares it in the turn it takes a
    // place in (ADR-0176).
    func machineIdentifier(of id: VirtualMachineID) -> Data?
    // The persistent UUID of the volume that holds the machine's bundle; nil when the volume has none (ADR-0064).
    func volumeIdentifier(of id: VirtualMachineID) async throws -> String?
    func update(_ configuration: MachineConfiguration) async throws
    // A new machine with the files of another, as they are in its bundle or in `files`, a snapshot of it. The clone
    // gets no machine identifier, so the engine makes a new one on its first start, unless its origin kept the
    // source's (ADR-0176). `outOfBackups` sets the backup exclusion on its staging bundle, which the bundle keeps in the
    // library (ADR-0124). It goes in its source's library, where its files clone (ADR-0159).
    func clone(
        _ configuration: MachineConfiguration, from source: VirtualMachineID, files: SnapshotFiles?,
        seed: MachineSeed?, outOfBackups: Bool
    ) async throws -> MachineBundle

    // A new machine is made in a staging bundle that holds its creation's record, and appears in the library once
    // it is whole (ADR-0047), in the library on the volume its request names (ADR-0159).
    func stagingBundle(for id: VirtualMachineID) -> MachineBundle
    func beginCreation(_ creation: MachineCreation, outOfBackups: Bool) async throws
    func updateCreation(_ creation: MachineCreation) async throws
    func creations() async throws -> [MachineCreation]
    // A Linux or FreeBSD machine's root disk, cloned from the base image and grown, with its seed and configuration.
    func stage(
        _ configuration: MachineConfiguration, rootDiskFrom baseImage: URL, seed: MachineSeed, firmware: UEFIFirmware?
    ) async throws
    // An empty disk and the configuration, for a system that installs into it.
    func stage(_ configuration: MachineConfiguration) async throws -> MachineBundle
    // An empty disk, the OSMATES disc and the configuration, for Linux the person installs by hand (ADR-0204), with
    // the engine's firmware where it runs there (ADR-0223).
    func stageInstalledByHand(_ configuration: MachineConfiguration, firmware: UEFIFirmware?) async throws
    // The configuration a staging bundle holds, as a resumed macOS set-up boots it (ADR-0080).
    func stagedConfiguration(of id: VirtualMachineID) async throws -> MachineConfiguration
    // Replaces it, as when the set-up says what the guest did not take (ADR-0125).
    func updateStaged(_ configuration: MachineConfiguration) async throws
    // A Windows machine's firmware, which boots Setup once, and the answer disc it boots, with the answer file and
    // the media's boot files, beside the installation media it received (ADR-0051), and its clock at the offset of
    // the zone the answer file installs (ADR-0065, ADR-0115). Media that cannot boot Setup throws its
    // `WindowsMediaProblem` (ADR-0104).
    func stageWindows(
        _ configuration: MachineConfiguration, firmware: UEFIFirmware, answerFile: WindowsAnswerFile,
        clock: RealTimeClockOffset
    ) async throws -> MachineBundle
    // The cached ISO is cloned as the installation media where the volume allows, else copied (ADR-0156), with the
    // engine's firmware where the machine runs there (ADR-0223).
    func stageLinuxInstall(
        _ configuration: MachineConfiguration, media: URL, answers: InstallerAnswers, seed: CloudInitSeed,
        firmware: UEFIFirmware?
    ) async throws -> MachineBundle
    // An imported machine's disk and configuration; for Windows the firmware, its variables with Windows Boot Manager
    // first, an empty TPM folder and its clock; for Windows and Linux the OSMATES disc, which the machine keeps
    // unchanged for its life (ADR-0117, ADR-0147). The import's child then writes its disks and a macOS machine's
    // platform files.
    func stageImport(_ configuration: MachineConfiguration, windows: WindowsImportFirmware?) async throws
        -> MachineBundle
    // The OSMATES disc, built in osmatesd's temporary folder and copied into a file a client opened for writing
    // (ADR-0117).
    func writeAgentDisc(into file: FileHandle) async throws
    // A handed file in the library's machine bundles or staging bundles, by the path its descriptor has (ADR-0117).
    func isInLibrary(_ file: HandedFile) -> Bool
    // The person's cloud-init user-data, in the staging bundle from the creation's start and then in the machine's;
    // nil when it has none. A clone takes none (ADR-0090).
    func writeUserData(_ userData: GuestUserData, for id: VirtualMachineID) async throws
    func userData(of id: VirtualMachineID) async throws -> GuestUserData?
    // The hash of a new Linux account's password, in the staging bundle from the creation's start, for a resume; the
    // commit leaves it out of the library, and nil is none (ADR-0215).
    func writePasswordHash(_ hash: String, for id: VirtualMachineID) async throws
    func passwordHash(of id: VirtualMachineID) async throws -> String?
    // Removes what an installation wrote, so that it starts over from the staged files.
    func restageInstall(_ id: VirtualMachineID) async throws
    // Removes that and the handed file it staged, which cannot install its system; the record stays (ADR-0104).
    func discardInstallationFile(_ id: VirtualMachineID) async throws
    // A machine's copy of an ISO, once no drive holds it (ADR-0204).
    func discardCopiedDisc(_ disc: URL) async
    // The staging bundle joins the library, and then loses what only the installation read and the record.
    func commitStaged(_ id: VirtualMachineID) async throws
    // True when a staging bundle with a creation's record went.
    @discardableResult func discardStaged(_ id: VirtualMachineID) async -> Bool

    // A handed file is read through its descriptor only, and copied from its start, with the bytes copied and the
    // file's size reported as the copy goes. A clone would let the system check osmatesd against the file's folder
    // (ADR-0047). A copy that fills the volume throws `VolumeFilled`, and one that does not finish leaves nothing at
    // `destination` (ADR-0104).
    func size(of file: HandedFile) async throws -> UInt64
    func receive(_ file: HandedFile, at destination: URL, progress: @escaping @Sendable (UInt64, UInt64) -> Void)
        async throws
    // The startup volume's library's.
    func libraryVolume() async throws -> LibraryVolume
    // Whether a file at `url`, or the folder that would hold it, is on the volume of the library on `volume`, the
    // startup volume's for nil, where a bundle clones it without taking space; false when either cannot be read.
    func isOnLibraryVolume(_ url: URL, on volume: String?) async -> Bool
    // Without the capacity for important use, which macOS works out slowly: read every 15 seconds (ADR-0110).
    func libraryFreeSpace() async throws -> VolumeSpace
    // Deletes give their space back in the background (ADR-0053): waits up to `limit` for those under way, and is
    // false when there were none.
    func settleDeletes(within limit: Duration) async -> Bool

    // The newest picture of a machine's screen, in its bundle or its staging bundle.
    func saveThumbnail(_ png: Data, for id: VirtualMachineID) async throws
    func thumbnail(of id: VirtualMachineID) async -> MachineThumbnail?
    // The end of what a machine has written to the serial console log that its spec names: at most `limit` bytes,
    // read from the file's end.
    func console(of spec: VirtualMachineSpec, last limit: Int) -> String
    // At most `limit` bytes of that log from `offset` on; a log shorter than `offset`, which a new run emptied, from its
    // start.
    func console(of spec: VirtualMachineSpec, from offset: UInt64, limit: Int) -> ConsolePiece

    func snapshots(of id: VirtualMachineID) async throws -> [SnapshotRecord]
    // A stopped machine's snapshot keeps the machine's newest screen (ADR-0079); a suspended one's takes its saved
    // memory with clones of its files when asked (ADR-0064).
    func stageSnapshot(_ snapshot: UUID, of id: VirtualMachineID, withSuspendedMemory: Bool) async throws
    // `screen` is a PNG of the display, which a running machine's snapshot keeps.
    func commitSnapshot(_ record: SnapshotRecord, screen: Data?, of id: VirtualMachineID) async throws
    // Rewrites the manifest whole, as when a snapshot is renamed or kept or its agent's session ends.
    func updateSnapshot(_ record: SnapshotRecord, of id: VirtualMachineID) async throws
    func snapshotScreen(_ snapshot: UUID, of id: VirtualMachineID) async throws -> Data?
    // What deleting it frees only when asked, as that costs a file system call per file (ADR-0079).
    func details(of record: SnapshotRecord, of id: VirtualMachineID, includingReclaimableBytes: Bool) async
        -> SnapshotDetails
    func discardStagedSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async
    func deleteSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws
    // Discards a suspension first: its memory belongs to the disks the revert replaces.
    func revert(_ id: VirtualMachineID, to snapshot: UUID) async throws
    // Whether a snapshot holds firmware.fd, which its revert and a clone of it take (ADR-0172).
    func snapshotHoldsFirmware(_ snapshot: UUID, of id: VirtualMachineID) async -> Bool
    // A firmware file's size and SHA-256, and a variable store's layout from its headers alone (ADR-0172).
    func firmwareFile(_ file: URL) async throws -> FirmwareFile
    func variableStoreLayout(of file: URL) async throws -> FirmwareVariableStore.Layout
    // A stopped machine's firmware.fd replaced in one step by a clone of `code`, its mode kept; its variables stay.
    func replaceFirmware(of id: VirtualMachineID, with code: URL) async throws
    #if DEBUG
        // A stopped machine's SecureBootEnable in nvram.bin, its other variables kept (ADR-0193 point 11).
        func setSecureBootEnable(_ on: Bool, of id: VirtualMachineID) async throws
    #endif
    // The suspension the machine's bundle holds, nil when none, and its end (ADR-0064).
    func suspension(of id: VirtualMachineID) async throws -> Suspension?
    func discardSuspension(of id: VirtualMachineID) async throws
    // The bundle's after-update.json, which an update writes before it ends the machine and the next osmatesd reads
    // (ADR-0093 point 7); nil when it has none, throws when it cannot be read.
    func afterUpdate(of id: VirtualMachineID) async throws -> AfterUpdate?
    func setAfterUpdate(_ afterUpdate: AfterUpdate, of id: VirtualMachineID) async throws
    func removeAfterUpdate(of id: VirtualMachineID) async throws

    // What the root disk takes, from one stat; nil when it is missing.
    func diskUsage(of id: VirtualMachineID) async -> DiskUsage?
    // Whether a stopped machine's root disk gives its firmware a program to start, as EFIBootCheck.holdsLoader reads
    // it; nil when it cannot tell (ADR-0204).
    func rootDiskHoldsLoader(of id: VirtualMachineID) async -> Bool?
    // What each disk an import brought takes, from one stat each (ADR-0147 point 7).
    func dataDiskUsage(of id: VirtualMachineID, _ disks: [DataDisk]) async -> [DataDiskUsage]
    // A clone of a stopped machine's disk, 1 for `disk.img` and 2 and on for `disk-2.img` and on, in its bundle, opened
    // read-only and unlinked at once, so that nothing of it stays once the descriptor closes (ADR-0147 point 8).
    func cloneDiskForExport(of id: VirtualMachineID, disk: Int, job: JobID) async throws -> FileHandle
    // What the bundle and each snapshot in it take, from a walk that opens no file; nil when an entry cannot be read
    // (ADR-0124).
    func space(of id: VirtualMachineID) async -> MachineSpace?
    // Sets or clears the backup exclusion of every bundle and staging bundle; a bundle that went meanwhile is no
    // failure (ADR-0124).
    func keepBundles(outOfBackups excluded: Bool) async throws
    func layout(of id: VirtualMachineID) async throws -> DiskLayout
    // Copies the root disk's 1 MiB units with data in order and puts the copy in its place; returns the bytes copied,
    // which `progress` reports as it goes. A cancelled one keeps the disk as it was (ADR-0053).
    func compactDisk(of id: VirtualMachineID, progress: @escaping @Sendable (UInt64) -> Void) async throws -> UInt64
    // Read before anything changes; a layout that cannot grow throws DiskLayoutProblem (ADR-0088).
    func growthPlan(of id: VirtualMachineID, to size: UInt64, system: GuestOperatingSystem) async throws
        -> DiskGrowthPlan
    // A cancel or a failure leaves the disk as it was.
    func growDisk(of id: VirtualMachineID, _ plan: DiskGrowthPlan, progress: @escaping @Sendable (Double) -> Void)
        async throws

    // MARK: Volumes (ADR-0159)

    // Every library folder OSMates keeps, where each volume was last attached, the startup volume's first.
    func libraryFolders() -> [URL]
    // The startup volume, every other attached volume the Finder shows, and the volume of each library that is not
    // attached, with the library machines on each.
    func volumes() async -> [MachineVolume]
    // Library machines on volumes that are not attached, as osmatesd last read them.
    func offlineMachines() async -> [OfflineMachine]
    // The volume of the library that holds the machine's bundle, or its staging bundle while it is made.
    func volume(of id: VirtualMachineID) async -> MachineVolume?
    // The space of the library on a volume, by its UUID; nil is the startup volume's.
    func libraryVolume(on volume: String?) async throws -> LibraryVolume
    // What a copy of the bundle on another volume writes: each file's data, a clone's counted again.
    func moveSize(of id: VirtualMachineID) async throws -> UInt64
    // A stopped machine's bundle into the library on the volume: a copy, read back before the bundle goes. A cancel
    // or a failure leaves the bundle as it was and puts the copy in the trash of the volume's library.
    func move(_ id: VirtualMachineID, to volume: String, progress: @escaping @Sendable (MoveProgress) -> Void)
        async throws

    // OSMates' ssh_config file, outside every bundle (ADR-0056).
    var sshConfiguration: URL { get }
    // The machine's SSH key in its bundle, made the first time it is asked for; the private key never leaves the Mac.
    func sshKey(for id: VirtualMachineID, name: String) async throws -> SSHPublicKey
    // Nil until the machine's first connection pinned its guest's host keys; a pin that cannot be read throws.
    func pinnedHostKeys(for id: VirtualMachineID) async throws -> [SSHPublicKey]?
    func pinHostKeys(_ keys: [SSHPublicKey], alias: String, for id: VirtualMachineID) async throws
    func writeSSHConfiguration(_ text: String) async throws
}

public typealias ImageProgress = @Sendable (CreationStep) -> Void

public protocol ImageProvider: Sendable {
    var directory: URL { get }
    // Reports downloading, verifying and unpacking; a cancelled download keeps what it fetched for the next attempt.
    // The download and the unpacked disk take at most `limit` bytes of the volume.
    func baseImage(of image: GuestImage, limit: UInt64, progress: @escaping ImageProgress) async throws -> BaseImage
    // A disk image the person hands over or names by URL, unpacked into the cache under its digest (ADR-0090): a
    // handed file is hashed through its descriptor, a download checked against `digest`. With `digest` a handed
    // file's entry is found without the file.
    func diskImage(
        _ source: DiskImageSource, file: HandedFile?, digest: FileDigest?, limit: UInt64,
        progress: @escaping ImageProgress
    ) async throws -> BaseImage
    // The digest a checksum gives for the image, from the checksum file at most 1 MiB long; offline, the newest
    // cache entry of the same URL.
    func resolveDigest(_ checksum: ImageChecksum, image: URL) async throws -> FileDigest
    // What the unpacker reads of a handed disk image without writing it.
    func inspect(_ file: HandedFile) async throws -> DiskImageInfo
    // What a handed Windows ISO holds, read through its descriptor in a process of its own before anything is copied
    // (ADR-0115).
    func windowsMedia(of file: HandedFile) async throws -> WindowsMediaReading
    // Where the firmware finds an arm64 loader on a handed ISO, read as the disk Virtualization.framework shows it
    // through its descriptor in the unpacker's process (ADR-0204).
    func installerDisc(of file: HandedFile) async throws -> DiskImageInfo
    // The first checksum file beside the image that lists it.
    func offeredChecksum(for url: URL) async -> URL?
    func isCached(_ digest: FileDigest) async -> Bool
    func downloadedPart(of digest: FileDigest) async -> UInt64
    // A disk image download's partial file goes with its creation, unless a fetch still writes it.
    func removePartial(_ digest: FileDigest) async
    // A local file for the restore image, downloaded the first time.
    func restoreImage(_ image: RestoreImage, progress: @escaping ImageProgress) async throws -> URL
    func firmware(_ package: FirmwarePackage) async throws -> UEFIFirmware
    // The newest build the image cache holds, from a listing of its folder; nil when it has none (ADR-0124).
    func cachedFirmware(_ package: FirmwarePackage) async -> UEFIFirmware?
    func isCached(_ image: GuestImage) async -> Bool
    func isCached(_ image: RestoreImage) async -> Bool
    // The bytes an earlier download kept for the next one, which it does not fetch again.
    func downloadedPart(of image: GuestImage) async -> UInt64
    func downloadedPart(of image: RestoreImage) async -> UInt64
    // The size the server gives, without downloading.
    func downloadSize(of url: URL) async -> UInt64?
    // Holds the cache against every use while its images move to another folder; refused while a download, an
    // unpack or a read of it runs (ADR-0068).
    func beginMove() async throws
    // The cache finds its folder again at its next use.
    func endMove() async
}

public struct FirmwareFile: Hashable, Sendable {
    public var size: UInt64
    public var sha256: String

    public init(size: UInt64, sha256: String) {
        self.size = size
        self.sha256 = sha256.lowercased()
    }
}

// A handed disk image the cache lost, with no file to unpack again; the library words it with the creation (ADR-0104).
public struct DiskImageFileNeeded: Error, Hashable, Sendable {
    public var file: String

    public init(file: String) {
        self.file = file
    }
}

public protocol RestoreImageCatalog: Sendable {
    // The newest macOS this Mac can run, from Apple.
    func latest() async throws -> RestoreImage
    func image(at file: URL) async throws -> RestoreImage
    // Whether this Mac runs the hardware model the file holds; nil when the file cannot be read as one (ADR-0132).
    func runs(hardwareModelAt file: URL) async -> Bool?
}

public protocol SecretStore: Sendable {
    func store(_ secret: String, for key: String) throws
    func secret(for key: String) throws -> String?
    func removeSecret(for key: String) throws
}

public struct LibraryVolume: Hashable, Sendable {
    public var name: String
    // Space for data a person asked to store, which counts what macOS expects to purge.
    public var available: UInt64
    // Space free now, without what macOS may purge, which a write takes (ADR-0073).
    public var free: UInt64

    public init(name: String, available: UInt64, free: UInt64) {
        self.name = name
        self.available = available
        self.free = free
    }
}

// A move's copy, then its reading back (ADR-0159).
public struct MoveProgress: Hashable, Sendable {
    public var copied: UInt64
    public var checked: UInt64
    public var total: UInt64

    public init(copied: UInt64 = 0, checked: UInt64 = 0, total: UInt64) {
        self.copied = copied
        self.checked = checked
        self.total = total
    }

    public var fraction: Double {
        total == 0 ? 1 : min(1, Double(copied + checked) / Double(2 * total))
    }
}

public struct VolumeSpace: Hashable, Sendable {
    public var name: String
    public var free: UInt64

    public init(name: String, free: UInt64) {
        self.name = name
        self.free = free
    }
}

public struct BaseImage: Hashable, Sendable {
    public var url: URL
    public var digest: FileDigest
    public var info: DiskImageInfo

    public init(url: URL, digest: FileDigest, info: DiskImageInfo) {
        self.url = url
        self.digest = digest
        self.info = info
    }
}

// What the Mac's own network looks like, for a guest's seed and its readiness, and why a network did not start
// (ADR-0078).
public protocol HostNetwork: Sendable {
    func nameservers() -> [IPv4Address]
    // The Mac's search domains now, which a Linux guest's resolver applies while its agent forwards its DNS
    // (ADR-0015, amended).
    func searchDomains() -> [String]
    // A routing-table lookup; nothing is sent.
    func route(toward destination: IPv4Address) -> HostRoute?
    // The interface of a route of the Mac's own into the subnet, a /8 or narrower, as its local network's, a VPN's or a
    // running network's; nil when only wider routes, as the default and a full tunnel's halves, cover it (ADR-0148
    // point 8, amended).
    func interface(routing subnet: IPv4Subnet) -> String?
    // What socketfilterfw printed of the firewall's state, as printed, or nothing when it did not answer in time.
    func firewallState() async -> [String]
    // The MTU of the route toward the destination, or of its interface when the route sets none; nil when neither can
    // be read. A routing-table lookup; nothing is sent.
    func mtu(toward destination: IPv4Address) -> Int?
    // Once each time the Mac's network paths change, as a VPN comes up or goes (ADR-0078 point 12, amended).
    func pathChanges() -> AsyncStream<Void>
}

extension HostNetwork {
    // RFC 5737's documentation range, looked up only, never sent to: it follows the Mac's default or 0/1 route.
    public static var internetProbe: IPv4Address { IPv4Address(0xC633_6401) }

    public func internetRoute() -> HostRoute? {
        route(toward: Self.internetProbe)
    }

    // Where a shared network the worker or osmatesd makes now sends its guests' traffic.
    public func uplink() -> NetworkUplink {
        NetworkUplink(route: internetRoute())
    }

    // The MTU of the Mac's internet route, which a direct run's network of its own carries below 1500 (ADR-0078 point
    // 12, amended).
    public func internetMTU() -> Int? {
        mtu(toward: Self.internetProbe)
    }

    // The firewall's lines and the Mac's internet route, which a network problem names.
    public func explain(_ problem: HostNetworkProblem) async -> HostNetworkProblem {
        var problem = problem
        if problem.firewall.isEmpty {
            problem.firewall = await firewallState()
        }
        if problem.internet == nil {
            problem.internet = internetRoute().map { .through($0) } ?? .noRoute
        }
        return problem
    }
}
