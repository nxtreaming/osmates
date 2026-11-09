import Foundation

// A volume that holds, or can hold, a library of machines (ADR-0159). The Mac's startup volume holds the library in
// Application Support; any other local APFS volume holds one in its `OSMates Machines` folder.
public struct MachineVolume: Codable, Hashable, Sendable, Identifiable {
    // The volume's UUID, which stays when it is renamed or attached elsewhere.
    public var id: String
    public var name: String
    // The volume of the library in Application Support.
    public var isStartup: Bool
    public var isAttached: Bool
    // Removable, ejectable or not internal: a macOS machine on it can start on another Mac (ADR-0132 point 6).
    public var canLeaveTheMac: Bool
    // Its file system as macOS names it, such as apfs or exfat; nil while it is not attached.
    public var format: String?
    // Why no machine can go there; nil when one can.
    public var refusal: VolumeRefusal?
    // Library machines on it.
    public var machines: Int

    public init(
        id: String, name: String, isStartup: Bool = false, isAttached: Bool = true, canLeaveTheMac: Bool = false,
        format: String? = MachineVolume.apfs, refusal: VolumeRefusal? = nil, machines: Int = 0
    ) {
        self.id = id
        self.name = name
        self.isStartup = isStartup
        self.isAttached = isAttached
        self.canLeaveTheMac = canLeaveTheMac
        self.format = format
        self.refusal = refusal
        self.machines = machines
    }

    public static let apfs = "apfs"
    // The folder at the root of a volume other than the startup one.
    public static let libraryFolderName = "OSMates Machines"

    // A volume named by its UUID, or by its name when no other volume has it, else no other attached one: two drives
    // can share a name, and only the UUID tells them apart.
    public static func named(_ text: String, in volumes: [MachineVolume]) throws(VolumeProblem) -> MachineVolume {
        if let byID = volumes.first(where: { $0.id.caseInsensitiveCompare(text) == .orderedSame }) { return byID }
        let named = volumes.filter { $0.name == text }
        if named.count == 1 { return named[0] }
        let attached = named.filter(\.isAttached)
        if attached.count == 1 { return attached[0] }
        throw named.isEmpty ? .noSuchVolume(text) : .sameName(text)
    }

    // What macOS gives a volume: only a local, writable APFS volume takes machines, for clones and snapshots.
    public static func refusal(format: String?, isLocal: Bool, isReadOnly: Bool) -> VolumeRefusal? {
        if !isLocal { return .notLocal }
        guard format?.lowercased() == apfs else { return .notAPFS }
        if isReadOnly { return .readOnly }
        return nil
    }
}

public enum VolumeRefusal: String, Codable, Hashable, Sendable, CaseIterable {
    // Clones, snapshots and suspensions need APFS's clonefile(2).
    case notAPFS
    case readOnly
    // A network volume.
    case notLocal
    case notAttached
}

extension VolumeRefusal {
    public func reason(volume: String, format: String?) -> String {
        switch self {
        case .notAPFS:
            "\(volume) is \(MachineVolume.spoken(format: format)), and machines need an APFS volume for their clones "
                + "and snapshots."
        case .readOnly: "\(volume) is read-only."
        case .notLocal: "\(volume) is a network volume, and machines need a volume attached to this Mac."
        case .notAttached: "\(volume) isn't attached."
        }
    }
}

extension MachineVolume {
    public var refusalReason: String? {
        refusal?.reason(volume: name, format: format)
    }

    static func spoken(format: String?) -> String {
        switch format?.lowercased() {
        case nil: "not APFS"
        case "hfs": "Mac OS Extended"
        case "msdos": "FAT"
        case "exfat": "ExFAT"
        case "ntfs": "NTFS"
        case let other?: other
        }
    }
}

// A library machine whose bundle is on a volume that is not attached, as osmatesd last read it (ADR-0159).
public struct OfflineMachine: Codable, Hashable, Sendable {
    public var configuration: MachineConfiguration
    public var volume: String
    public var volumeID: String

    public init(configuration: MachineConfiguration, volume: String, volumeID: String) {
        self.configuration = configuration
        self.volume = volume
        self.volumeID = volumeID
    }
}

// Moves a stopped library machine's bundle to the library on another volume (ADR-0159).
public struct MachineMoveRequest: Codable, Hashable, Sendable {
    public var machine: String
    // A volume's UUID, or its name when no other attached volume has it.
    public var volume: String

    public init(machine: String, volume: String) {
        self.machine = machine
        self.volume = volume
    }
}

public struct MachineMoveResult: Codable, Hashable, Sendable {
    public var machine: String
    public var from: String
    public var to: String
    // What the copy wrote.
    public var copiedBytes: UInt64
    // ADR-0132 point 6's sentence for a macOS machine on a volume that can leave the Mac.
    public var note: String?

    public init(machine: String, from: String, to: String, copiedBytes: UInt64, note: String? = nil) {
        self.machine = machine
        self.from = from
        self.to = to
        self.copiedBytes = copiedBytes
        self.note = note
    }

    // The copy's bytes, then the reading back's.
    public static func progress(copied: UInt64, checked: UInt64, total: UInt64) -> HostText {
        let total = total.formatted(.byteCount(style: .file))
        return checked == 0
            ? HostText(host: "Copied \(copied.formatted(.byteCount(style: .file))) of \(total)")
            : HostText(host: "Checked \(checked.formatted(.byteCount(style: .file))) of \(total) of the copy")
    }
}

// Why a machine cannot go to a volume: a move or a creation is refused before anything is copied (ADR-0159).
public enum VolumeProblem: Error, Codable, Hashable, Sendable, CustomStringConvertible {
    case running(machine: String)
    case sameVolume(machine: String, volume: String)
    case volume(VolumeRefusal, volume: String, format: String?)
    case noSuchVolume(String)
    // More than one attached volume has the name.
    case sameName(String)
    case temporary(machine: String)

    public var explanation: Explanation {
        switch self {
        case .running(let machine):
            Explanation(
                problem: "\(machine) runs, and a machine moves only while it's shut down.",
                suggestion: "Shut it down first.", actions: [.shutDown(machine: machine)], kind: .wrongInput)
        case .sameVolume(let machine, let volume):
            Explanation(problem: "\(machine) is on \(volume) already.", kind: .wrongInput)
        case .volume(let refusal, let volume, let format):
            Explanation(
                problem: refusal.reason(volume: volume, format: format),
                suggestion: refusal == .notAttached
                    ? "Attach it, then try again." : "Choose an APFS volume on this Mac.",
                kind: refusal == .notAttached ? .temporary : .wrongInput)
        case .noSuchVolume(let name):
            Explanation(problem: "No volume on this Mac is named \(name).", kind: .wrongInput)
        case .sameName(let name):
            Explanation(
                problem: "More than one volume on this Mac is named \(name).",
                suggestion: "Name the volume by its UUID, which the list of volumes shows.", kind: .wrongInput)
        case .temporary(let machine):
            Explanation(problem: "\(machine) is temporary and stays where it was made.", kind: .wrongInput)
        }
    }

    public var description: String {
        explanation.description
    }
}

extension VolumeProblem: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case running, sameVolume, volume, noSuchVolume, sameName, temporary
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .running: .running
        case .sameVolume: .sameVolume
        case .volume: .volume
        case .noSuchVolume: .noSuchVolume
        case .sameName: .sameName
        case .temporary: .temporary
        }
    }
}
