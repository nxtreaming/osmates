import Foundation

// A machine suspended to its bundle: its memory and devices saved, which `vm start` resumes from and
// `vm stop --discard` throws away (ADR-0064).
public struct Suspension: Codable, Hashable, Sendable {
    public var savedAt: Date
    // Memory saved on another macOS build may not restore; the disks stay.
    public var hostBuild: String?
    // What the saved state takes on the volume.
    public var bytes: UInt64
    // The guest agent wrote the guest's cached data to its disks first, so the disks are whole without the memory.
    public var flushed: Bool
    // Saved from a run without the machine's network device, so it resumes without it (ADR-0078).
    public var withoutNetwork: Bool
    // Whether the run carried the first-run tools, a macOS machine's share or an imported Windows machine's disc, which
    // its resume needs to have too; nil had them (ADR-0093 point 13, ADR-0117).
    public var guestTools: Bool?
    // Whether a Linux machine's run had Rosetta's share, which its resume has too whatever the setting says; nil had
    // none (ADR-0134).
    public var rosetta: Bool?
    // What a run on Virtualization.framework played and recorded, which its resume has too whatever the settings say:
    // the framework restores no other sink or source (ADR-0144 point 8).
    public var frameworkSound: FrameworkSound?
    // The path the run's network took when it was saved, which its resume keeps (ADR-0086 decision 3).
    public var networkPath: SavedNetworkPath
    // Nil only on the engine or without drives: a resume does not guess it (ADR-0152).
    public var discController: Bool?

    public init(
        savedAt: Date, hostBuild: String?, bytes: UInt64, flushed: Bool, withoutNetwork: Bool = false,
        guestTools: Bool? = nil, rosetta: Bool? = nil, frameworkSound: FrameworkSound? = nil,
        networkPath: SavedNetworkPath, discController: Bool? = nil
    ) {
        // suspension.json keeps whole seconds.
        self.savedAt = Date(timeIntervalSince1970: savedAt.timeIntervalSince1970.rounded(.down))
        self.hostBuild = hostBuild
        self.bytes = bytes
        self.flushed = flushed
        self.withoutNetwork = withoutNetwork
        self.guestTools = guestTools
        self.rosetta = rosetta
        self.frameworkSound = frameworkSound
        self.networkPath = networkPath
        self.discController = discController
    }

    // "saved 2026-10-26T09:12:40Z, 5.2 GB, its disks flushed"
    public var summary: String {
        "saved \(savedAt.formatted(.iso8601)), \(bytes.formatted(.byteCount(style: .file))), "
            + (flushed ? "its disks flushed" : "its disks not flushed")
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> Suspension {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Suspension.self, from: data)
    }
}

// What a suspension place holds. A record that cannot be read still keeps the machine suspended: it is not booted over
// its memory, and `vm stop --discard` discards it (ADR-0064).
public enum HeldSuspension: Hashable, Sendable {
    case saved(Suspension)
    case unreadable(String)

    public var suspension: Suspension? {
        if case .saved(let suspension) = self { suspension } else { nil }
    }
}

// A suspended machine's folder: its saved state and its record. A suspend writes it under `staged` and renames it, so
// that a save cut short leaves no suspension.
public struct SuspensionFiles: Hashable, Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public var savedState: SavedStateFiles { SavedStateFiles(url: url) }
    public var record: URL { url.appending(path: "suspension.json") }
    public var staged: SuspensionFiles {
        SuspensionFiles(
            url: url.deletingLastPathComponent().appending(
                path: ".\(url.lastPathComponent).saving", directoryHint: .isDirectory))
    }
}

extension MachineBundle {
    public var suspension: SuspensionFiles {
        SuspensionFiles(url: url.appending(path: "suspended", directoryHint: .isDirectory))
    }
}

// A machine that resumed from saved memory: when the memory was saved, and on the engine how its GIC came back
// (ADR-0064).
public struct RestoredMemory: Codable, Hashable, Sendable, CustomStringConvertible {
    public enum InterruptController: String, Codable, Hashable, Sendable, CaseIterable {
        // The framework's own data of the GIC, through hv_gic_set_state.
        case frameworkState = "hv_gic_set_state"
        // Its distributor's and redistributors' registers, when the framework refused its data.
        case registers
    }

    public var savedAt: Date
    public var interruptController: InterruptController?

    public init(savedAt: Date, interruptController: InterruptController? = nil) {
        self.savedAt = savedAt
        self.interruptController = interruptController
    }

    public var description: String {
        let saved = "resumed from memory saved \(savedAt.formatted(.iso8601))"
        switch interruptController {
        case .frameworkState: return saved + ", the GIC through hv_gic_set_state"
        case .registers: return saved + ", the GIC through its registers"
        case nil: return saved
        }
    }
}
