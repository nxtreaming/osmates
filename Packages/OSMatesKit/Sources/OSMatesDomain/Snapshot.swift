import Foundation

public struct SnapshotRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var includesMemory: Bool
    // Restoring memory saved on another macOS build can fail; the disk can always be reverted.
    public var hostBuild: String?
    // Taken of a running machine, without its memory, whose guest agent did not write the guest's cached data to its
    // disks first: it holds what was on the disks, as after a power cut.
    public var isCrashConsistent: Bool

    public init(
        id: UUID = UUID(), name: String, createdAt: Date = .now, includesMemory: Bool, hostBuild: String? = nil,
        isCrashConsistent: Bool = false
    ) {
        self.id = id
        self.name = name
        // manifest.json keeps whole seconds.
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))
        self.includesMemory = includesMemory
        self.hostBuild = hostBuild
        self.isCrashConsistent = isCrashConsistent
    }

    // What it holds, in a few words.
    public var contents: String {
        includesMemory ? "memory and disk" : isCrashConsistent ? "disk, as after a power cut" : "disk"
    }

    // What to know before relying on it, if anything.
    public var caveat: String? {
        isCrashConsistent
            ? "The guest agent did not write the guest's cached data out first, so it holds only what was on the "
                + "disks, as after a power cut."
            : nil
    }

    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, name.count <= 100 else {
            throw SnapshotError.invalidName(name)
        }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> SnapshotRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SnapshotRecord.self, from: data)
    }
}

public struct SnapshotFiles: Hashable, Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public var manifest: URL { url.appending(path: "manifest.json") }
    public var rootDisk: URL { url.appending(path: "disk.img") }
    public var variableStore: URL { url.appending(path: "nvram.bin") }
    public var savedState: SavedStateFiles { SavedStateFiles(url: url) }
    public var auxiliaryStorage: URL { url.appending(path: "auxiliary-storage.bin") }
    public var tpmState: URL { url.appending(path: "tpm", directoryHint: .isDirectory) }
    public var realTimeClock: URL { url.appending(path: "clock") }
}

// A running machine's saved state, in a snapshot's folder: each engine's own files (ADR-0013, ADR-0064).
public struct SavedStateFiles: Hashable, Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public var memory: URL { url.appending(path: "memory.bin") }
    public var machineState: URL { url.appending(path: "machine.plist") }
    public var virtualizationState: URL { url.appending(path: "state.vzvmsave") }

    // Of the volume's space for important use (ADR-0064 point 14).
    public static func spaceNeeded(forMemory memorySize: UInt64) -> UInt64 {
        memorySize + (1 << 30)
    }
}

extension MachineBundle {
    public var snapshots: URL { url.appending(path: "snapshots", directoryHint: .isDirectory) }

    public func snapshot(_ id: UUID) -> SnapshotFiles {
        SnapshotFiles(url: snapshots.appending(path: id.uuidString, directoryHint: .isDirectory))
    }

    public func stagedSnapshot(_ id: UUID) -> SnapshotFiles {
        SnapshotFiles(url: snapshots.appending(path: ".\(id.uuidString).creating", directoryHint: .isDirectory))
    }
}

public enum SnapshotError: Error, Equatable, Sendable {
    case invalidName(String)
}

extension SnapshotError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidName(let name): "\"\(name)\" is not a valid snapshot name: use 1 to 100 characters."
        }
    }
}
