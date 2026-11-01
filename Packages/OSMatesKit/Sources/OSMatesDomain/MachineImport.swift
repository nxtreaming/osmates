import Foundation

// A Windows 11 for Arm machine another Mac app made, as osmatesd's import child reads it from the files a client hands
// over: its boot disk's current state, the system UUID Windows saw, and what stays behind (ADR-0117).

// Which system UUID the imported machine gets.
public enum ImportIdentity: Codable, Hashable, Sendable {
    // The one its settings give.
    case keep
    // The one the person pasted, which the preparation printed.
    case systemUUID(UUID)
    // A random one: Windows sees another PC.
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
    // Disk files without settings.
    case disk
}

public enum ImportFormat: String, Codable, Hashable, Sendable, CaseIterable {
    case vmdkSparse, vmdkFlat, vmdkSplitSparse, vmdkSplitFlat, vmdkStream, vmdkVMFS
    case hddExpanding, hddPlain
    case qcow2, raw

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
        }
    }

    // A disk Linux runs from without conversion: the format notWindows suggests making a Linux machine from.
    public var isLinuxImage: Bool {
        self == .qcow2 || self == .raw
    }
}

public enum ImportController: String, Codable, Hashable, Sendable, CaseIterable {
    case nvme, sata, scsi, ide, virtio

    // A Windows that started from it needs stornvme set to start at boot before it starts from NVMe.
    public var needsPreparation: Bool {
        self != .nvme
    }
}

public enum UUIDOrigin: String, Codable, Hashable, Sendable, CaseIterable {
    // uuid.bios of a VMX file.
    case vmx
    // Information.UUID of config.plist.
    case settingsPlist
}

// The disk the import converts: its current state's top file, how many states lie below it, and its sizes.
public struct ImportedDisk: Codable, Hashable, Sendable {
    public var format: ImportFormat
    // The handed entry of its top file, as the client listed it.
    public var file: String
    public var snapshotsBelow: Int
    public var virtualSize: UInt64
    // The bytes the copy takes at most: allocated grains and clusters, and the data of flat, plain and RAW files.
    public var estimate: UInt64
    // Every extent is sparse, so the estimate is exact and a source that does not fit is refused up front.
    public var sparseOnly: Bool
    public var controller: ImportController?

    public init(
        format: ImportFormat, file: String, snapshotsBelow: Int, virtualSize: UInt64, estimate: UInt64,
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
}

// What the other app had that does not come along.
public enum LeftBehind: Codable, Hashable, Sendable {
    // Its TPM, with Windows Hello's PIN and keys, passkeys and work or school keys; `known` when the settings name one.
    case tpm(known: Bool)
    case firmwareVariables
    case snapshots(Int)
    case savedStates(Int)
    // Other disks the settings name, by their handed entries.
    case otherDisks([String])
    case guestTools
    case appSettings

    // What the person reads before and after: each item that stays behind, and BitLocker's key when the disk has it.
    public static func lines(_ items: [LeftBehind], bitLocker: Bool) -> [String] {
        var lines: [String] = []
        for item in items {
            switch item {
            case .tpm:
                lines.append(
                    "The TPM, with Windows Hello's PIN, face and fingerprint, passkeys and the keys in it, and work or "
                        + "school sign-in keys.")
            case .firmwareVariables:
                lines.append("The firmware's settings and keys.")
            case .snapshots(let count):
                lines.append(count == 1 ? "1 snapshot." : "\(count) snapshots.")
            case .savedStates(let count):
                lines.append(count == 1 ? "1 saved state." : "\(count) saved states.")
            case .otherDisks(let names):
                lines.append("Other disks: \(names.map(ImportProblem.shown).joined(separator: ", ")).")
            case .guestTools:
                lines.append("The other app's tools in Windows, until you uninstall them there.")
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

public struct ImportSurvey: Codable, Hashable, Sendable {
    public var layout: ImportLayout
    // The chosen folder's or file's name, as the client handed it.
    public var sourceName: String
    // A machine name from the settings' name or the source's, by the name rule.
    public var suggestedName: String
    public var disk: ImportedDisk
    public var systemUUID: UUID?
    public var uuidOrigin: UUIDOrigin?
    public var cpuCount: Int?
    public var memorySize: UInt64?
    // The VMX file is partly encrypted: what the encrypted part holds was not read.
    public var settingsEncrypted: Bool
    public var boot: WindowsBoot
    public var savedStates: Int
    public var leftBehind: [LeftBehind]

    public init(
        layout: ImportLayout, sourceName: String, suggestedName: String, disk: ImportedDisk, systemUUID: UUID?,
        uuidOrigin: UUIDOrigin?, cpuCount: Int?, memorySize: UInt64?, settingsEncrypted: Bool, boot: WindowsBoot,
        savedStates: Int, leftBehind: [LeftBehind]
    ) {
        self.layout = layout
        self.sourceName = sourceName
        self.suggestedName = suggestedName
        self.disk = disk
        self.systemUUID = systemUUID
        self.uuidOrigin = uuidOrigin
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.settingsEncrypted = settingsEncrypted
        self.boot = boot
        self.savedStates = savedStates
        self.leftBehind = leftBehind
    }

    public var bitLocker: Bool { !boot.bitLockerPartitions.isEmpty }

    // Bounds a decoder repeats on a child's line: names, counts and sizes.
    public static let maximumName = 255
    public static let maximumOtherDisks = 64
    public static let maximumSnapshots = 1024

    public func checked() throws(ImportProblem) -> ImportSurvey {
        func fits(_ text: String) -> Bool { !text.isEmpty && text.utf8.count <= Self.maximumName }
        guard fits(sourceName), fits(disk.file), (try? MachineName.validate(suggestedName)) != nil,
            (0...Self.maximumSnapshots).contains(disk.snapshotsBelow),
            (0...Self.maximumSnapshots).contains(savedStates),
            disk.virtualSize % 512 == 0, (512...MachineConfiguration.maximumDiskSize).contains(disk.virtualSize),
            disk.estimate <= disk.virtualSize, cpuCount.map({ (1...1024).contains($0) }) ?? true,
            memorySize.map({ $0 <= 64 << 40 }) ?? true, systemUUID.map(\.isUsableSystemUUID) ?? true,
            boot.partition >= 1, boot.bitLockerPartitions.count <= 128, leftBehind.count <= 16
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

    // Such as "Windows 11 for Arm, VMDK in 2 GB pieces, 2 snapshots below the current state; 64 GB disk, 13 GB used".
    public var sourceLine: String {
        var line = "Windows 11 for Arm, \(disk.format.spoken)"
        switch disk.snapshotsBelow {
        case 0: break
        case 1: line += ", 1 snapshot below the current state"
        default: line += ", \(disk.snapshotsBelow) snapshots below the current state"
        }
        return line + "; \(DiskGrowth.spoken(disk.virtualSize)) disk, \(DiskGrowth.spoken(disk.estimate)) used"
    }

    public var identityLine: String {
        if let systemUUID {
            let from = uuidOrigin == .vmx ? "its settings' uuid.bios" : "its settings' UUID"
            return "System UUID \(systemUUID.uuidString), from \(from)."
        }
        if settingsEncrypted {
            return "Its settings file is partly encrypted: its system UUID and resources are not read."
        }
        return "Its settings do not give its system UUID: paste the one Prepare for OSMates printed."
    }

    public var leftBehindLines: [String] {
        LeftBehind.lines(leftBehind, bitLocker: bitLocker)
    }

    public static let bitLockerText =
        "Windows encrypts this disk with BitLocker. Its key is sealed to the other app's TPM, which does not come "
        + "along. Unless BitLocker was suspended there, as the preparation does, Windows asks for the 48-digit recovery "
        + "key at the first start. A Microsoft account keeps it at aka.ms/myrecoverykey."

    // The preparation's steps, which the form, the check and vm_import's check give.
    public static let preparationSteps = [
        "Uninstall the other app's tools in Windows.",
        "Save the OSMates preparation disc, attach it to the machine in its app and start Windows.",
        "Open the OSMATES drive and run Prepare for OSMates. It installs OSMates' agent, has the NVMe driver start at "
            + "boot, turns hibernation off, suspends BitLocker for one start, prints the system UUID and shuts Windows "
            + "down.",
        "Do not start the machine in its app again, then import it.",
    ]

    public static let helloOnlyText =
        "A Microsoft account set to Windows Hello sign-in only cannot sign in without the preparation."

    // What the preparation does for this machine beyond its steps, which every surface words the same.
    public enum PreparationNote: Hashable, Sendable {
        // Its disk is on another controller, so the preparation has the NVMe driver start at boot.
        case controller
        case bitLocker

        public var text: String {
            switch self {
            case .controller: "Its disk is not on NVMe in its app: Windows starts here only after the preparation."
            case .bitLocker: ImportSurvey.bitLockerText
            }
        }
    }

    public var preparationNotes: [PreparationNote] {
        (disk.controller?.needsPreparation == true ? [.controller] : []) + (bitLocker ? [.bitLocker] : [])
    }
}

// What the import's result, `vm info` and the library say of an imported machine, kept from its survey.
public struct ImportRecord: Codable, Hashable, Sendable {
    public enum Identity: String, Codable, Hashable, Sendable, CaseIterable {
        // Windows sees the same PC.
        case kept
        case new
    }

    public var from: String
    public var format: ImportFormat
    public var identity: Identity
    // The survey's, within its bounds.
    public var leftBehind: [LeftBehind]
    public var bitLocker: Bool

    public init(from: String, format: ImportFormat, identity: Identity, leftBehind: [LeftBehind], bitLocker: Bool) {
        self.from = from
        self.format = format
        self.identity = identity
        self.leftBehind = leftBehind
        self.bitLocker = bitLocker
    }

    public init(_ survey: ImportSurvey, identity: Identity) {
        self.init(
            from: survey.sourceName, format: survey.disk.format, identity: identity, leftBehind: survey.leftBehind,
            bitLocker: survey.bitLocker)
    }

    public var line: String {
        "Imported from \(ImportProblem.shown(from)) (\(format.spoken)); Windows sees \(pc)."
    }

    // The import's result.
    public var convertedLine: String {
        "Its disk was converted from \(ImportProblem.shown(from)) (\(format.spoken)); Windows sees \(pc)."
    }

    public var leftBehindLines: [String] {
        LeftBehind.lines(leftBehind, bitLocker: bitLocker)
    }

    private var pc: String {
        identity == .kept ? "the same PC" : "a new PC"
    }
}

// What the import reads only by fixed words: the child's own text never reaches a surface (ADR-0117).
public enum ImportDetail: String, Codable, Hashable, Sendable {
    // Unsupported.
    case seSparse, vmfsSparse, rawDeviceMap, noAccessExtent, customDevice, vmdkVersion, vmdkCompression
    case splitStorage, paddedImage, vhd, vhdx, vdi, asif, xz, gzip
    case qcow2Version, qcow2BackingFile, qcow2ExternalDataFile, qcow2Zstd, qcow2Features
    // Malformed.
    case vmdkDescriptor, vmdkHeader, grainTable, compressedGrain, extentSizes, chain, expandingHeader, bat
    case diskDescriptor, vmxFile, settingsPlist, partitionTable, qcow2Image, diskSize, survey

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
        case .asif: "An ASIF disk"
        case .xz: "An xz-compressed disk"
        case .gzip: "A compressed disk"
        case .qcow2Version: "A qcow2 version other than 2 or 3"
        case .qcow2BackingFile: "A qcow2 disk with a backing file"
        case .qcow2ExternalDataFile: "A qcow2 disk with an external data file"
        case .qcow2Zstd: "A qcow2 disk compressed with zstd"
        case .qcow2Features: "A qcow2 feature"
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
        }
    }
}

// Why another app's machine cannot come in, with what to do (ADR-0104, ADR-0117). Names come only from the entries the
// client handed, escaped and cut.
public enum ImportProblem: Error, Codable, Hashable, Sendable, CustomStringConvertible {
    public enum NotWindowsHint: String, Codable, Hashable, Sendable {
        // An arm64 loader on a VMDK or .hdd disk: convert it, then make a Linux machine from it.
        case convertThenLinux
        // An arm64 loader on qcow2 or RAW: make a Linux machine from it.
        case linux
    }

    case stillOpen(file: String)
    case suspended
    case encrypted
    case outsideFolder(file: String)
    case missingFile(String)
    case branchingSnapshots
    case severalMachines
    case severalWindowsDisks
    case notWindows(NotWindowsHint?, file: String?)
    case x64Windows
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
                problem: "The machine is suspended in its app, so its disk holds a Windows that is still running.",
                suggestion: "Start it in its app, shut Windows down, then import it again.", kind: .wrongInput)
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
        case .severalWindowsDisks:
            Explanation(
                problem: "More than one of its disks starts Windows, and nothing says which one is the machine's.",
                suggestion: "Choose the disk file of the one you want.", kind: .wrongInput)
        case .notWindows(let hint, let file):
            Explanation(
                problem: "No disk of it starts Windows for Arm.",
                suggestion: Self.suggestion(hint, file: file), kind: .wrongInput)
        case .x64Windows:
            Explanation(
                problem: "It is Windows for x64 PCs, which does not run on a Mac with Apple silicon.",
                suggestion: "Download Windows 11 (multi-edition ISO for Arm64) from Microsoft.",
                actions: [.openPage(.windowsArm64Download)], kind: .wrongInput)
        case .unsupported(let detail):
            Explanation(
                problem: "\(detail.words), which OSMates does not read.",
                suggestion: "Convert it with qemu-img convert -O raw <file> disk.raw, or to VMDK or qcow2 in its app.",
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

    private static func suggestion(_ hint: NotWindowsHint?, file: String?) -> String {
        let name = file.map(shown) ?? "<file>"
        return switch hint {
        case .convertThenLinux?:
            "It starts arm64 Linux: convert it with qemu-img convert -O qcow2 \(name) disk.qcow2, then make a Linux "
                + "machine from that image."
        case .linux?:
            "It starts arm64 Linux: make a Linux machine from the disk image."
        case nil:
            "Choose the folder or disk of a Windows 11 for Arm machine."
        }
    }

    public var description: String {
        explanation.description
    }
}

// A machine name from another app's name for the machine, or its folder's, by the name rule.
public enum MachineImportName {
    public static let fallback = "windows"

    public static func from(_ name: String) -> String {
        var result = ""
        for character in name.lowercased() {
            if character.isASCII, character.isLetter || character.isNumber {
                result.append(character)
            } else if !result.isEmpty, result.last != "-" {
                result.append("-")
            }
        }
        // Room for "-NN" on a clash.
        result = String(result.prefix(59))
        while result.last == "-" { result.removeLast() }
        return result.isEmpty ? fallback : result
    }

    // `name`, or with -2, -3 and on, the first that none of `taken` has.
    public static func unique(_ name: String, taken: Set<String>) -> String {
        var candidate = name
        var number = 1
        while taken.contains(candidate), number < 10_000 {
            number += 1
            candidate = "\(name)-\(number)"
        }
        return candidate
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
