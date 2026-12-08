import Foundation

// A machine another Mac app made, as osmatesd's import child reads it from the files a client hands over: its system,
// its boot disk's current state and its other disks, its identity, and what stays behind (ADR-0117, ADR-0147).

// Which identity the imported machine gets: Windows' system UUID, Linux's MAC address, macOS' machine identifier.
public enum ImportIdentity: Codable, Hashable, Sendable {
    // The one its settings give.
    case keep
    // Windows only: the one the person pasted, which the preparation printed.
    case systemUUID(UUID)
    // A new one: Windows sees another PC, Linux another network card, macOS another Mac.
    case new
}

// Where the identity and resources come from.
public enum ImportLayout: String, Codable, Hashable, Sendable, CaseIterable {
    // A folder with one VMX file beside its VMDK disks.
    case vmx
    // A folder with config.plist and its disks in Data/.
    case machinePlist
    // A .hdd folder, whose DiskDescriptor.xml names its images.
    case hddFolder
    // A folder with HardwareModel, MachineIdentifier and AuxiliaryStorage at its top, as Apple's VM.bundle.
    case vmBundle
    // Disk files without settings.
    case disk
}

public enum ImportFormat: String, Codable, Hashable, Sendable, CaseIterable {
    case vmdkSparse, vmdkFlat, vmdkSplitSparse, vmdkSplitFlat, vmdkStream, vmdkVMFS
    case hddExpanding, hddPlain
    case qcow2, raw, asif

    public var spoken: String {
        switch self {
        case .vmdkSparse: "VMDK in one file"
        case .vmdkFlat: "VMDK in one flat file"
        case .vmdkSplitSparse: "VMDK in 2 GB pieces"
        case .vmdkSplitFlat: "VMDK in 2 GB flat pieces"
        case .vmdkStream: "stream-optimized VMDK"
        case .vmdkVMFS: "VMDK of a VMFS disk"
        case .hddExpanding: "a .hdd folder of expanding images"
        case .hddPlain: "a .hdd folder of a plain image"
        case .qcow2: "qcow2"
        case .raw: "RAW"
        case .asif: "ASIF"
        }
    }
}

public enum ImportController: String, Codable, Hashable, Sendable, CaseIterable {
    case nvme, sata, scsi, ide, virtio

    // A Windows that started from it needs stornvme set to start at boot before it starts from NVMe.
    public var needsPreparation: Bool {
        self != .nvme
    }

    // Linux on it may have an initramfs without virtio's driver (ADR-0147 point 2).
    public var needsInitramfsNote: Bool {
        self == .sata || self == .scsi || self == .ide
    }

    public var spoken: String {
        switch self {
        case .nvme: "NVMe"
        case .sata: "SATA"
        case .scsi: "SCSI"
        case .ide: "IDE"
        case .virtio: "virtio"
        }
    }

    // The bus a Linux machine's disks take on Virtualization.framework.
    public var bus: DiskBus? {
        self == .nvme ? .nvme : nil
    }
}

public enum UUIDOrigin: String, Codable, Hashable, Sendable, CaseIterable {
    // uuid.bios of a VMX file.
    case vmx
    // Information.UUID of config.plist.
    case settingsPlist
}

// A disk the import converts: its current state's top file, how many states lie below it, and its sizes.
public struct ImportedDisk: Codable, Hashable, Sendable {
    public var format: ImportFormat
    // The handed entry of its top file, as the client listed it.
    public var file: String
    public var snapshotsBelow: Int
    // Nil only for an ASIF disk before its conversion, which reads no ASIF block (ADR-0147 point 1).
    public var virtualSize: UInt64?
    // The bytes the copy takes at most: allocated grains and clusters, the data of flat, plain and RAW files, or an
    // ASIF file's size.
    public var estimate: UInt64
    // Every extent is sparse, so the estimate is exact and a source that does not fit is refused up front.
    public var sparseOnly: Bool
    public var controller: ImportController?

    public init(
        format: ImportFormat, file: String, snapshotsBelow: Int, virtualSize: UInt64?, estimate: UInt64,
        sparseOnly: Bool, controller: ImportController?
    ) {
        self.format = format
        self.file = file
        self.snapshotsBelow = snapshotsBelow
        self.virtualSize = virtualSize
        self.estimate = estimate
        self.sparseOnly = sparseOnly
        self.controller = controller
    }

    // What the copy writes: an ASIF file's RAW is written beside its copy, so it counts twice (ADR-0090 point 6).
    public var room: UInt64 {
        format == .asif ? [estimate, estimate].saturatingSum : estimate
    }

    // As a source line names it: "32 GB disk, 6 GB used", or an ASIF file before its conversion.
    public var spokenSize: String {
        guard let virtualSize else {
            return "a \(DiskGrowth.spoken(estimate)) file: its disk's size shows once converted"
        }
        return "\(DiskGrowth.spoken(virtualSize)) disk, \(DiskGrowth.spoken(estimate)) used"
    }
}

// What the other app had that does not come along.
public enum LeftBehind: Codable, Hashable, Sendable {
    // Its TPM, with Windows Hello's PIN and keys, passkeys and work or school keys; `known` when the settings name one.
    case tpm(known: Bool)
    case firmwareVariables
    case snapshots(Int)
    case savedStates(Int)
    // Other disks that stay behind, by their handed entries: unread, past the 15 that come along, or left out.
    case otherDisks([String])
    case guestTools
    case appSettings

    // What the person reads before and after: each item that stays behind, and BitLocker's key when the disk has it.
    public static func lines(_ items: [LeftBehind], system: GuestOperatingSystem, bitLocker: Bool) -> [String] {
        var lines: [String] = []
        for item in items {
            switch item {
            case .tpm(let known):
                switch system {
                case .windows:
                    lines.append(
                        "The TPM, with Windows Hello's PIN, face and fingerprint, passkeys and the keys in it, and work "
                            + "or school sign-in keys.")
                case .linux, .macOS, .freeBSD:
                    if known { lines.append("The TPM and the keys in it.") }
                }
            case .firmwareVariables:
                lines.append(
                    system == .linux ? "The firmware's boot entries and settings." : "The firmware's settings and keys."
                )
            case .snapshots(let count):
                lines.append(count == 1 ? "1 snapshot." : "\(count) snapshots.")
            case .savedStates(let count):
                lines.append(count == 1 ? "1 saved state." : "\(count) saved states.")
            case .otherDisks(let names):
                lines.append("Other disks: \(names.map(ImportProblem.shown).joined(separator: ", ")).")
            case .guestTools:
                lines.append("The other app's tools in \(system.spoken), until you uninstall them there.")
            case .appSettings:
                lines.append("Its shares, network and USB settings.")
            }
        }
        if bitLocker {
            lines.append(ImportSurvey.bitLockerText)
        }
        return lines
    }

    // As the CLI and MCP print them.
    public static func listed(_ lines: [String]) -> [String] {
        lines.isEmpty ? [] : ["Stays behind:"] + lines.map { "- " + $0 }
    }
}

// Where the firmware finds Windows Boot Manager, which the imported machine's variables name (ADR-0117).
public struct WindowsBoot: Codable, Hashable, Sendable {
    // The PE machine of \EFI\Microsoft\Boot\bootmgfw.efi.
    public var machine: UInt16
    // The EFI system partition's number, counted from 1, its first block and length in blocks, and unique GUID.
    public var partition: UInt32
    public var firstLBA: UInt64
    public var sectors: UInt64
    public var partitionGUID: UUID
    // \EFI\BOOT\BOOTAA64.EFI is on that partition too, the firmware's fallback.
    public var hasRemovableLoader: Bool
    // Basic data partitions whose first sector says BitLocker, by number.
    public var bitLockerPartitions: [UInt32]

    public init(
        machine: UInt16, partition: UInt32, firstLBA: UInt64, sectors: UInt64, partitionGUID: UUID,
        hasRemovableLoader: Bool, bitLockerPartitions: [UInt32]
    ) {
        self.machine = machine
        self.partition = partition
        self.firstLBA = firstLBA
        self.sectors = sectors
        self.partitionGUID = partitionGUID
        self.hasRemovableLoader = hasRemovableLoader
        self.bitLockerPartitions = bitLockerPartitions
    }
}

// Where a new machine's firmware finds \EFI\BOOT\BOOTAA64.EFI (ADR-0090 point 8): the volume's first block and length,
// and, under a GPT, its partition's number, counted from 1, and unique GUID.
public struct LinuxBoot: Codable, Hashable, Sendable {
    public var partition: UInt32?
    public var firstLBA: UInt64
    public var sectors: UInt64
    public var partitionGUID: UUID?
    // Such as "\EFI\BOOT\BOOTAA64.EFI on partition 1 (EFI system)".
    public var description: String

    public init(partition: UInt32?, firstLBA: UInt64, sectors: UInt64, partitionGUID: UUID?, description: String) {
        self.partition = partition
        self.firstLBA = firstLBA
        self.sectors = sectors
        self.partitionGUID = partitionGUID
        self.description = description
    }
}

// A macOS disk's APFS container, which the GPT beside Apple_APFS_ISC names (ADR-0147 point 1).
public struct MacBoot: Codable, Hashable, Sendable {
    // The container's partition number, counted from 1, its first block, length in blocks and unique GUID.
    public var container: UInt32
    public var firstLBA: UInt64
    public var blocks: UInt64
    public var partitionGUID: UUID
    public var hasRecovery: Bool

    public init(container: UInt32, firstLBA: UInt64, blocks: UInt64, partitionGUID: UUID, hasRecovery: Bool) {
        self.container = container
        self.firstLBA = firstLBA
        self.blocks = blocks
        self.partitionGUID = partitionGUID
        self.hasRecovery = hasRecovery
    }
}

// What the boot disk starts, as its system's check found it.
public enum ImportedBoot: Codable, Hashable, Sendable {
    case windows(WindowsBoot)
    case linux(LinuxBoot)
    case macOS(MacBoot)

    enum WindowsCodingKeys: String, CodingKey { case _0 = "boot" }
    enum LinuxCodingKeys: String, CodingKey { case _0 = "boot" }
    enum MacOSCodingKeys: String, CodingKey { case _0 = "boot" }

    public var system: GuestOperatingSystem {
        switch self {
        case .windows: .windows
        case .linux: .linux
        case .macOS: .macOS
        }
    }
}

public struct ImportSurvey: Codable, Hashable, Sendable {
    public var layout: ImportLayout
    public var system: GuestOperatingSystem
    // The chosen folder's or file's name, as the client handed it.
    public var sourceName: String
    // The machine's name from the settings' name or the source's, normalized; its system's family name when that is
    // no name (ADR-0235).
    public var suggestedName: String
    public var disk: ImportedDisk
    // The disks that come along besides, which become disk-2.img and on, in the settings' order.
    public var otherDisks: [ImportedDisk]
    public var systemUUID: UUID?
    public var uuidOrigin: UUIDOrigin?
    // A Linux machine's first network card's address in its settings.
    public var macAddress: MACAddress?
    // The SHA-256 of a macOS machine's hardware model and machine identifier files, which a resume compares; their
    // bytes stay in the child (ADR-0147 point 4).
    public var platformDigest: String?
    public var cpuCount: Int?
    public var memorySize: UInt64?
    // The VMX file is partly encrypted: what the encrypted part holds was not read.
    public var settingsEncrypted: Bool
    // Nil only for an ASIF disk before its conversion, whose system then comes from its settings.
    public var boot: ImportedBoot?
    public var savedStates: Int
    public var leftBehind: [LeftBehind]

    public init(
        layout: ImportLayout, system: GuestOperatingSystem = .windows, sourceName: String, suggestedName: String,
        disk: ImportedDisk, otherDisks: [ImportedDisk] = [], systemUUID: UUID?, uuidOrigin: UUIDOrigin?,
        macAddress: MACAddress? = nil, platformDigest: String? = nil, cpuCount: Int?, memorySize: UInt64?,
        settingsEncrypted: Bool, boot: ImportedBoot?, savedStates: Int, leftBehind: [LeftBehind]
    ) {
        self.layout = layout
        self.system = system
        self.sourceName = sourceName
        self.suggestedName = suggestedName
        self.disk = disk
        self.otherDisks = otherDisks
        self.systemUUID = systemUUID
        self.uuidOrigin = uuidOrigin
        self.macAddress = macAddress
        self.platformDigest = platformDigest
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.settingsEncrypted = settingsEncrypted
        self.boot = boot
        self.savedStates = savedStates
        self.leftBehind = leftBehind
    }

    public var windowsBoot: WindowsBoot? {
        if case .windows(let boot) = boot { boot } else { nil }
    }

    public var bitLocker: Bool { !(windowsBoot?.bitLockerPartitions.isEmpty ?? true) }

    // Every disk the import writes, the machine's first.
    public var disks: [ImportedDisk] { [disk] + otherDisks }

    // What the copy takes at most, over every disk.
    public var room: UInt64 {
        disks.map(\.room).saturatingSum
    }

    public var sparseOnly: Bool { disks.allSatisfy(\.sparseOnly) }

    // Bounds a decoder repeats on a child's line: names, counts and sizes.
    public static let maximumName = 255
    // Names of disks that stay behind.
    public static let maximumOtherDisks = 64
    // Disks that come along besides the machine's (ADR-0147 point 7).
    public static let mostOtherDisks = 15
    public static let maximumSnapshots = 1024

    public func checked() throws(ImportProblem) -> ImportSurvey {
        func fits(_ text: String) -> Bool { !text.isEmpty && text.utf8.count <= Self.maximumName }
        func valid(_ disk: ImportedDisk) -> Bool {
            guard fits(disk.file), (0...Self.maximumSnapshots).contains(disk.snapshotsBelow) else { return false }
            // The child opens no ASIF file larger than a disk.
            guard let size = disk.virtualSize else {
                return disk.format == .asif && disk.estimate <= MachineConfiguration.maximumDiskSize
            }
            return size % 512 == 0 && (512...MachineConfiguration.maximumDiskSize).contains(size)
                && disk.estimate <= size
        }
        let bootFits =
            switch boot {
            case .windows(let windows)?:
                windows.partition >= 1 && windows.bitLockerPartitions.count <= 128
            case .linux(let linux)?:
                linux.partition.map { $0 >= 1 } ?? true && fits(linux.description)
            case .macOS(let mac)?:
                mac.container >= 1
            case nil:
                disk.format == .asif && disk.virtualSize == nil
            }
        guard fits(sourceName), valid(disk), otherDisks.count <= Self.mostOtherDisks, otherDisks.allSatisfy(valid),
            MachineName.problem(of: suggestedName) == nil, bootFits, boot.map({ $0.system == system }) ?? true,
            (boot == nil) == (disk.virtualSize == nil), (0...Self.maximumSnapshots).contains(savedStates),
            cpuCount.map({ (1...1024).contains($0) }) ?? true, memorySize.map({ $0 <= 64 << 40 }) ?? true,
            system != .freeBSD, systemUUID.map(\.isUsableSystemUUID) ?? true, systemUUID == nil || system == .windows,
            macAddress == nil || system == .linux, macAddress?.isMulticast != true,
            (platformDigest != nil) == (system == .macOS), platformDigest.map(Self.isDigest) ?? true,
            leftBehind.count <= 16
        else { throw .malformed(.survey) }
        for item in leftBehind {
            switch item {
            case .otherDisks(let names):
                guard names.count <= Self.maximumOtherDisks, names.allSatisfy(fits) else {
                    throw .malformed(.survey)
                }
            case .snapshots(let count), .savedStates(let count):
                guard (0...Self.maximumSnapshots).contains(count) else { throw .malformed(.survey) }
            case .tpm, .firmwareVariables, .guestTools, .appSettings:
                break
            }
        }
        return self
    }

    // 64 lowercase hex digits.
    static func isDigest(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    // Such as "Windows 11 for Arm, VMDK in 2 GB pieces, 2 snapshots below the current state; 64 GB disk, 13 GB used;
    // 1 other disk, 64 GB".
    public var sourceLine: String {
        var line = "\(Self.systemName(system)), \(disk.format.spoken)"
        switch disk.snapshotsBelow {
        case 0: break
        case 1: line += ", 1 snapshot below the current state"
        default: line += ", \(disk.snapshotsBelow) snapshots below the current state"
        }
        line += "; " + disk.spokenSize
        if !otherDisks.isEmpty {
            let sizes = otherDisks.map { $0.virtualSize.map(DiskGrowth.spoken) ?? "ASIF" }.joined(separator: ", ")
            line += otherDisks.count == 1 ? "; 1 other disk, \(sizes)" : "; \(otherDisks.count) other disks, \(sizes)"
        }
        return line
    }

    static func systemName(_ system: GuestOperatingSystem) -> String {
        switch system {
        case .windows: "Windows 11 for Arm"
        case .linux: "Linux for Arm"
        case .macOS: "macOS"
        case .freeBSD: "FreeBSD for Arm"
        }
    }

    public var identityLine: String {
        switch system {
        case .windows:
            if let systemUUID {
                let from = uuidOrigin == .vmx ? "its settings' uuid.bios" : "its settings' UUID"
                return "System UUID \(systemUUID.uuidString), from \(from)."
            }
            if settingsEncrypted {
                return "Its settings file is partly encrypted: its system UUID and resources are not read."
            }
            return "Its settings do not give its system UUID: paste the one Prepare for OSMates printed."
        case .linux, .freeBSD:
            guard let macAddress else {
                return "Its settings give no MAC address: it gets a new one, and a network set up for the old one "
                    + "stays down."
            }
            return "MAC address \(macAddress), from its settings."
        case .macOS:
            return Self.macIdentityText(kept: true)
        }
    }

    // ADR-0132 point 7's warning, which the survey, the form and vm info give (ADR-0147 point 5).
    public static func macIdentityText(kept: Bool) -> String {
        kept
            ? "Its machine identifier comes along. Don't run it in its app, or another copy of it here, while it runs: "
                + "the one that starts second gets a new identity, and iCloud in it asks you to sign in again."
            : "It gets a new machine identifier, and iCloud in it asks for your Apple Account again."
    }

    public var leftBehindLines: [String] {
        LeftBehind.lines(leftBehind, system: system, bitLocker: bitLocker)
    }

    public static let bitLockerText =
        "Windows encrypts this disk with BitLocker. Its key is sealed to the other app's TPM, which does not come "
        + "along. Unless BitLocker was suspended there, as the preparation does, Windows asks for the 48-digit recovery "
        + "key at the first start. A Microsoft account keeps it at aka.ms/myrecoverykey."

    public var preparationSteps: [String] {
        Self.preparationSteps(for: system)
    }

    // The preparation's steps, which the form, the check and vm_import's check give; macOS needs none, since its agent
    // installs from the share once it runs.
    public static func preparationSteps(for system: GuestOperatingSystem) -> [String] {
        switch system {
        case .windows:
            [
                "Uninstall the other app's tools in Windows.",
                "Save the OSMates preparation disc, attach it to the machine in its app and start Windows.",
                "Open the OSMATES drive and run Prepare for OSMates. It installs OSMates' agent, has the NVMe driver "
                    + "start at boot, turns hibernation off, suspends BitLocker for one start, prints the system UUID "
                    + "and shuts Windows down.",
                "Do not start the machine in its app again, then import it.",
            ]
        case .linux:
            [
                "Save the OSMates preparation disc, attach it to the machine in its app and start Linux.",
                "As root in the guest, run: \(AgentDisc.linuxInstallCommand)",
                "Shut Linux down, do not start the machine in its app again, then import it.",
            ]
        case .macOS, .freeBSD:
            []
        }
    }

    public static let helloOnlyText =
        "A Microsoft account set to Windows Hello sign-in only cannot sign in without the preparation."

    // What the preparation does for this machine beyond its steps, which every surface words the same.
    public enum PreparationNote: Hashable, Sendable {
        // Its disk is on another controller, so the preparation has the NVMe driver start at boot.
        case controller
        case bitLocker
        // A Linux disk on SATA, SCSI or IDE moves to virtio (ADR-0147 point 2).
        case initramfs(ImportController)

        public var text: String {
            switch self {
            case .controller: "Its disk is not on NVMe in its app: Windows starts here only after the preparation."
            case .bitLocker: ImportSurvey.bitLockerText
            case .initramfs(let controller):
                "Its disk is on \(controller.spoken) in its app and on virtio here: an initramfs built for its own "
                    + "hardware only, as dracut's hostonly mode builds it, may not find the disk. In its app, run sudo "
                    + "dracut -f --regenerate-all --no-hostonly first."
            }
        }
    }

    public var preparationNotes: [PreparationNote] {
        switch system {
        case .windows:
            (disk.controller?.needsPreparation == true ? [.controller] : []) + (bitLocker ? [.bitLocker] : [])
        case .linux:
            disk.controller.flatMap { $0.needsInitramfsNote ? [.initramfs($0)] : nil } ?? []
        case .macOS, .freeBSD:
            []
        }
    }

    // A suspended machine's memory as its app saves it, wherever it lies in the folder (ADR-0147 point 6).
    public static func isSavedState(_ entry: String) -> Bool {
        let lower = entry.lowercased()
        return lower.hasSuffix(".vmss") || lower.hasSuffix(".vzvmsave")
    }

    // Web pages stay blank in macOS 27 with fewer (WebKit bug 323881); the survey can't tell the macOS version.
    public static let leastMacOSCPUCount = 4

    public var raisesCPUCount: Bool {
        system == .macOS && cpuCount.map { $0 < Self.leastMacOSCPUCount } == true
    }

    public func importedCPUCount(default count: Int, within limits: ClosedRange<Int>) -> Int {
        let wanted = raisesCPUCount ? Self.leastMacOSCPUCount : cpuCount ?? count
        return min(max(wanted, limits.lowerBound), limits.upperBound)
    }

    public var raisedCPUCountLine: String? {
        guard raisesCPUCount, let cpuCount else { return nil }
        return Self.raisedCPUCountText(from: cpuCount)
    }

    static func raisedCPUCountText(from count: Int) -> String {
        "Its app gave it \(count) \(count == 1 ? "CPU" : "CPUs") and OSMates gives it \(leastMacOSCPUCount): web pages "
            + "stay blank in macOS 27 with fewer."
    }
}

// What the import's result, `vm info` and the library say of an imported machine, kept from its survey.
public struct ImportRecord: Codable, Hashable, Sendable {
    public enum Identity: String, Codable, Hashable, Sendable, CaseIterable {
        // Windows sees the same PC, Linux keeps its MAC address, macOS its machine identifier.
        case kept
        case new
    }

    public var from: String
    public var system: GuestOperatingSystem
    public var format: ImportFormat
    public var identity: Identity
    // The survey's, within its bounds.
    public var leftBehind: [LeftBehind]
    public var bitLocker: Bool
    // The CPUs its app gave a macOS machine whose import raised them (ADR-0147 point 5).
    public var cpuCountInApp: Int?

    public init(
        from: String, system: GuestOperatingSystem = .windows, format: ImportFormat, identity: Identity,
        leftBehind: [LeftBehind], bitLocker: Bool
    ) {
        self.from = from
        self.system = system
        self.format = format
        self.identity = identity
        self.leftBehind = leftBehind
        self.bitLocker = bitLocker
    }

    public init(_ survey: ImportSurvey, identity: Identity) {
        self.init(
            from: survey.sourceName, system: survey.system, format: survey.disk.format, identity: identity,
            leftBehind: survey.leftBehind, bitLocker: survey.bitLocker)
    }

    public var line: String {
        "Imported from \(ImportProblem.shown(from)) (\(format.spoken)); \(kept)."
    }

    // The import's result.
    public var convertedLine: String {
        "Its disk was converted from \(ImportProblem.shown(from)) (\(format.spoken)); \(kept)."
    }

    // The import's result, not `vm info`.
    public var raisedCPUCountLine: String? {
        cpuCountInApp.map(ImportSurvey.raisedCPUCountText(from:))
    }

    // OSMates never edits the guest's network settings, so it links each distribution's commands (ADR-0147 point 3).
    public static let networkGuide = "https://osmates.com/docs/known-issues#imported-linux-machine-has-no-network"

    public func networkHint(for network: GuestNetwork?) -> String? {
        guard system == .linux, network == .noAddress else { return nil }
        return "Its network settings may still name the network card it had in its old app. Commands for each "
            + "distribution that set them up for the new card: \(Self.networkGuide)"
    }

    public var leftBehindLines: [String] {
        LeftBehind.lines(leftBehind, system: system, bitLocker: bitLocker)
    }

    // A macOS machine that kept its identifier is a copy (ADR-0132 point 7).
    public var identityWarning: String? {
        system == .macOS ? ImportSurvey.macIdentityText(kept: identity == .kept) : nil
    }

    private var kept: String {
        switch (system, identity) {
        case (.windows, .kept): "Windows sees the same PC"
        case (.windows, .new): "Windows sees a new PC"
        case (.linux, .kept), (.freeBSD, .kept): "it keeps its MAC address"
        case (.linux, .new), (.freeBSD, .new): "it has a new MAC address"
        case (.macOS, .kept): "it keeps its machine identifier"
        case (.macOS, .new): "it has a new machine identifier"
        }
    }
}

// What the import reads only by fixed words: the child's own text never reaches a surface (ADR-0117).
public enum ImportDetail: String, Codable, Hashable, Sendable {
    // Unsupported.
    case seSparse, vmfsSparse, rawDeviceMap, noAccessExtent, customDevice, vmdkVersion, vmdkCompression
    case splitStorage, paddedImage, vhd, vhdx, vdi, xz, gzip
    case qcow2Version, qcow2BackingFile, qcow2ExternalDataFile, qcow2Zstd, qcow2Features
    case layeredImage, kernelBoot, asifAlone
    // Malformed.
    case vmdkDescriptor, vmdkHeader, grainTable, compressedGrain, extentSizes, chain, expandingHeader, bat
    case diskDescriptor, vmxFile, settingsPlist, partitionTable, qcow2Image, diskSize, survey
    case macPlatform, auxiliaryStorage

    public var words: String {
        switch self {
        case .seSparse: "A space-efficient sparse VMDK extent"
        case .vmfsSparse: "A VMFS sparse VMDK extent"
        case .rawDeviceMap: "A VMDK that maps a raw device"
        case .noAccessExtent: "A VMDK extent marked as not accessible"
        case .customDevice: "A disk on a custom or partitioned device"
        case .vmdkVersion: "A VMDK version above 3"
        case .vmdkCompression: "A VMDK compressed other than with deflate"
        case .splitStorage: "A .hdd disk split into several storages"
        case .paddedImage: "A .hdd disk with padding"
        case .vhd: "A VHD disk"
        case .vhdx: "A VHDX disk"
        case .vdi: "A VDI disk"
        case .xz: "An xz-compressed disk"
        case .gzip: "A compressed disk"
        case .qcow2Version: "A qcow2 version other than 2 or 3"
        case .qcow2BackingFile: "A qcow2 disk with a backing file"
        case .qcow2ExternalDataFile: "A qcow2 disk with an external data file"
        case .qcow2Zstd: "A qcow2 disk compressed with zstd"
        case .qcow2Features: "A qcow2 feature"
        case .layeredImage: "A disk with snapshot layers beside it, which hold its current state"
        case .kernelBoot: "A machine its app starts from a kernel file"
        case .asifAlone: "An ASIF disk without the settings that say which system it holds"
        case .vmdkDescriptor: "a VMDK descriptor does not read as one"
        case .vmdkHeader: "a sparse VMDK extent's header does not read as one"
        case .grainTable: "a VMDK grain table lies outside its file"
        case .compressedGrain: "a compressed VMDK grain does not decompress to its grain"
        case .extentSizes: "the VMDK's extents do not add up to its disk"
        case .chain: "its snapshots' chain loops, is too deep or does not match"
        case .expandingHeader: "an expanding image's header does not read as one"
        case .bat: "an expanding image's block table lies outside its file"
        case .diskDescriptor: "its DiskDescriptor.xml does not read as one"
        case .vmxFile: "its VMX file does not read as one"
        case .settingsPlist: "its config.plist does not read as one"
        case .partitionTable: "its partition table does not read as one"
        case .qcow2Image: "a qcow2 table lies outside its file"
        case .diskSize: "its disk is not a whole number of 512-byte blocks"
        case .survey: "the import read it into something OSMates does not take"
        case .macPlatform: "its hardware model or machine identifier does not read as one"
        case .auxiliaryStorage: "its auxiliary storage is not a file of 1 to 256 MiB"
        }
    }

    // What to do about an unsupported disk.
    var suggestion: String {
        switch self {
        case .layeredImage: "Delete its snapshots in its app so that its disk is one file, then import it again."
        case .kernelBoot: "Have its app start it through UEFI, which needs a boot loader in it, then import it again."
        case .asifAlone:
            "Choose the machine's whole folder, or make a Linux machine from it with Linux from a Disk Image."
        default: "Convert it with qemu-img convert -O raw <file> disk.raw, or to VMDK or qcow2 in its app."
        }
    }
}

// Why another app's machine cannot come in, with what to do (ADR-0104, ADR-0117, ADR-0147). Names come only from the
// entries the client handed, escaped and cut.
public enum ImportProblem: Error, Codable, Hashable, Sendable, CustomStringConvertible {
    case stillOpen(file: String)
    case suspended
    case encrypted
    case outsideFolder(file: String)
    case missingFile(String)
    case branchingSnapshots
    case severalMachines
    case severalSystemDisks
    case nothingStarts(file: String?)
    case x86System(GuestOperatingSystem)
    case linuxBootEntryOnly
    case macOSFilesMissing
    case hardwareModelUnsupported
    case unsupported(ImportDetail)
    case malformed(ImportDetail)
    case tooLarge(UInt64)
    case changedWhileRead(file: String)
    case librarySource
    case identityInUse(machine: String)
    case systemUUIDUnknown
    case tooManyFiles(Int)
    // A resume's files read as another machine than the import began with.
    case otherMachine

    public static let maximumFiles = 1024
    public static let maximumEntries = 4096

    // A handed name as a message shows it.
    public static func shown(_ name: String) -> String {
        let (text, isCut) = GuestText.cut(GuestText.escaped(name), maximumBytes: ImportSurvey.maximumName)
        return isCut ? text + "…" : text
    }

    public var explanation: Explanation {
        switch self {
        case .stillOpen(let file):
            Explanation(
                problem: "\(Self.shown(file)) is still open in its app.",
                suggestion: "Shut the machine down in its app and quit the app, then import it again.",
                kind: .wrongInput)
        case .suspended:
            Explanation(
                problem: "The machine is suspended in its app, so its disk holds a system that is still running.",
                suggestion: "Start it in its app, shut it down, then import it again.", kind: .wrongInput)
        case .encrypted:
            Explanation(
                problem: "Its app encrypts the machine's disk.",
                suggestion:
                    "In its app, turn off the encryption of its disk, or limit it to the TPM's files, then import it "
                    + "again.",
                kind: .wrongInput)
        case .outsideFolder(let file):
            Explanation(
                problem: "Its disk depends on \(Self.shown(file)), outside the folder you chose.",
                suggestion: "Make a full clone in its app, or choose the folder that holds every disk.",
                kind: .wrongInput)
        case .missingFile(let name):
            Explanation(
                problem: "\(Self.shown(name)), which its disk needs, is not in the folder.",
                suggestion: "Choose the folder that holds every file of the machine.", kind: .wrongInput)
        case .branchingSnapshots:
            Explanation(
                problem: "Its disk's snapshots branch, and nothing says which state is current.",
                suggestion: "Choose the disk file of the state you want.", kind: .wrongInput)
        case .severalMachines:
            Explanation(
                problem: "The folder holds the settings of more than one machine.",
                suggestion: "Choose the folder of one machine, or its disk file.", kind: .wrongInput)
        case .severalSystemDisks:
            Explanation(
                problem: "More than one of its disks starts a system, and nothing says which one is the machine's.",
                suggestion: "Choose the disk file of the one you want.", kind: .wrongInput)
        case .nothingStarts:
            Explanation(
                problem: "No disk of it starts Windows, macOS or Linux for Arm.",
                suggestion: "Choose the folder or disk of a machine made for a Mac with Apple silicon.",
                kind: .wrongInput)
        case .x86System(.windows):
            Explanation(
                problem: "It is Windows for x64 PCs, which does not run on a Mac with Apple silicon.",
                suggestion: "Download Windows 11 (multi-edition ISO for Arm64) from Microsoft.",
                actions: [.openPage(.windowsArm64Download)], kind: .wrongInput)
        case .x86System:
            Explanation(
                problem: "It is Linux for x86_64 PCs: its disk has \\EFI\\BOOT\\BOOTX64.EFI and no BOOTAA64.EFI.",
                suggestion: "Install the arm64 edition of its distribution in a new machine.", kind: .wrongInput)
        case .linuxBootEntryOnly:
            Explanation(
                problem: "Its disk starts Linux only from a boot entry in its app's firmware, which does not come "
                    + "along: it has no \\EFI\\BOOT\\BOOTAA64.EFI.",
                suggestion: "In the machine, in its app, install the boot loader at the removable-media path too, as "
                    + "sudo grub-install --force-extra-removable does on Debian and Ubuntu, then import it again.",
                kind: .wrongInput)
        case .macOSFilesMissing:
            Explanation(
                problem: "Its folder does not hold the hardware model, machine identifier and auxiliary storage a "
                    + "macOS machine starts from, in a layout OSMates reads.",
                suggestion: "Choose the machine's whole folder: OSMates reads HardwareModel, MachineIdentifier and "
                    + "AuxiliaryStorage beside its disk, or a config.plist that names them.",
                kind: .wrongInput)
        case .hardwareModelUnsupported:
            Explanation(
                problem: "This Mac doesn't run the Mac hardware model the machine was installed with.",
                suggestion: "Update this Mac in System Settings > General > Software Update.", kind: .failed)
        case .unsupported(let detail):
            Explanation(
                problem: "\(detail.words), which OSMates does not read.", suggestion: detail.suggestion,
                kind: .wrongInput)
        case .malformed(let detail):
            Explanation(
                problem: "It cannot be read: \(detail.words).",
                suggestion: "Check the machine in its app, then import it again.", kind: .wrongInput)
        case .tooLarge(let size):
            Explanation(
                problem: "Its disk is \(DiskGrowth.spoken(size)), larger than the "
                    + "\(DiskGrowth.spoken(MachineConfiguration.maximumDiskSize)) a machine's disk can have.",
                kind: .wrongInput)
        case .changedWhileRead(let file):
            Explanation(
                problem: "\(Self.shown(file)) changed while OSMates read it.",
                suggestion: "Quit its app, then import it again.", kind: .temporary)
        case .librarySource:
            Explanation(problem: "It is a machine of this library.", suggestion: "Clone it instead.", kind: .wrongInput)
        case .identityInUse(let machine):
            Explanation(
                problem: "\(machine) is already this PC: it has the same system UUID.",
                suggestion: "Delete \(machine) first, or import with a new identity, which Windows may ask to activate "
                    + "again.",
                kind: .failed)
        case .systemUUIDUnknown:
            Explanation(
                problem: "Its settings do not give the system UUID Windows saw.",
                suggestion: "Paste the UUID Prepare for OSMates printed, or import with a new identity, which Windows "
                    + "may ask to activate again.",
                kind: .wrongInput)
        case .tooManyFiles(let count):
            Explanation(
                problem: "It has \(count) files to read, more than the \(Self.maximumFiles) OSMates takes.",
                suggestion: "Make a full clone in its app, which merges its snapshots, then import the clone.",
                kind: .wrongInput)
        case .otherMachine:
            Explanation(
                problem: "These files are another machine than the one this import began with.",
                suggestion: "Choose the machine you chose when the import began, or delete this import and import "
                    + "the other machine.",
                kind: .wrongInput)
        }
    }

    public var description: String {
        explanation.description
    }
}

extension ImportSurvey {
    // Another app's name for the machine, or its folder's, as a name; the system's family name when it is none
    // (ADR-0235).
    public static func name(from text: String, system: GuestOperatingSystem) -> String {
        let name = MachineName.normalized(text)
        guard MachineName.problem(of: name) != nil else { return name }
        return MachineTemplate.imported(for: system)?.machineName ?? system.spoken
    }
}

// Microsoft's rule for a local user name: 1 to 20 characters, none of "/\[]:;|=,+*?<>@ or a control character, and not
// only dots and spaces.
public enum WindowsAccountName {
    static let forbidden = Set("\"/\\[]:;|=,+*?<>@")

    public static func isValid(_ name: String) -> Bool {
        (1...20).contains(name.count) && !name.contains(where: forbidden.contains)
            && !GuestText.hasControlCharacters(name) && !name.allSatisfy({ $0 == "." || $0 == " " })
    }
}

// POSIX's portable user name, for an imported Linux or macOS account: 1 to 32 of the portable filename characters,
// not starting with a hyphen.
public enum PosixAccountName {
    public static func isValid(_ name: String) -> Bool {
        (1...32).contains(name.utf8.count) && name.first != "-"
            && name.utf8.allSatisfy { byte in
                (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte)
                    || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-")
            }
    }
}

extension GuestOperatingSystem {
    // An imported machine's account name by its system's rule: Windows' for Windows, POSIX's for Linux and macOS.
    public func acceptsImportedAccount(_ name: String) -> Bool {
        self == .windows ? WindowsAccountName.isValid(name) : PosixAccountName.isValid(name)
    }
}

extension ImportIdentity: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case keep, systemUUID, new
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .keep: .keep
        case .systemUUID: .systemUUID
        case .new: .new
        }
    }
}

extension ImportIdentity {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .keep: self = .keep
        case .systemUUID: self = .systemUUID(try coded.value("uuid"))
        case .new: self = .new
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .keep, .new: try CaseEncoder.name(encodedCase, to: encoder)
        case .systemUUID(let uuid):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(uuid, "uuid")
        }
    }
}

extension LeftBehind: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case tpm, firmwareVariables, snapshots, savedStates, otherDisks, guestTools, appSettings
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .tpm: .tpm
        case .firmwareVariables: .firmwareVariables
        case .snapshots: .snapshots
        case .savedStates: .savedStates
        case .otherDisks: .otherDisks
        case .guestTools: .guestTools
        case .appSettings: .appSettings
        }
    }
}

extension LeftBehind {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .tpm: self = .tpm(known: try coded.value("known"))
        case .firmwareVariables: self = .firmwareVariables
        case .snapshots: self = .snapshots(try coded.value("count"))
        case .savedStates: self = .savedStates(try coded.value("count"))
        case .otherDisks: self = .otherDisks(try coded.value("names"))
        case .guestTools: self = .guestTools
        case .appSettings: self = .appSettings
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .firmwareVariables, .guestTools, .appSettings: try CaseEncoder.name(encodedCase, to: encoder)
        case .tpm(let known):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(known, "known")
        case .snapshots(let count):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(count, "count")
        case .savedStates(let count):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(count, "count")
        case .otherDisks(let names):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(names, "names")
        }
    }
}

extension ImportedBoot: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case windows, linux, macOS
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .windows: .windows
        case .linux: .linux
        case .macOS: .macOS
        }
    }
}

extension Sequence<UInt64> {
    // A sum of sizes a child or a guest gave, held at UInt64.max instead of wrapping or trapping.
    public var saturatingSum: UInt64 {
        reduce(0) { sum, value in
            let (total, overflow) = sum.addingReportingOverflow(value)
            return overflow ? .max : total
        }
    }
}
