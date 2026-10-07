import Foundation

/// A snapshot of a library machine, kept in its bundle (ADR-0013): copies of its disk and EFI variable store, and
/// of its memory when the machine was running and the snapshot asked for it.
public struct SnapshotRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    /// Whether the snapshot holds the machine's memory, so that reverting resumes the machine where it was.
    public var includesMemory: Bool
    /// The macOS build that saved the memory. Restoring it on another build can fail; the disk can always be
    /// reverted.
    public var hostBuild: String?

    public init(
        id: UUID = UUID(), name: String, createdAt: Date = .now, includesMemory: Bool, hostBuild: String? = nil
    ) {
        self.id = id
        self.name = name
        // manifest.json keeps whole seconds.
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))
        self.includesMemory = includesMemory
        self.hostBuild = hostBuild
    }

    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, name.count <= 100 else {
            throw SnapshotError.invalidName(name)
        }
    }

    /// The `manifest.json` representation.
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

/// The files of one snapshot inside a machine bundle.
public struct SnapshotFiles: Hashable, Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public var manifest: URL { url.appending(path: "manifest.json") }
    public var rootDisk: URL { url.appending(path: "disk.img") }
    public var variableStore: URL { url.appending(path: "nvram.bin") }
    public var savedState: URL { url.appending(path: "state.vzvmsave") }
}

extension MachineBundle {
    public var snapshots: URL { url.appending(path: "snapshots", directoryHint: .isDirectory) }

    public func snapshot(_ id: UUID) -> SnapshotFiles {
        SnapshotFiles(url: snapshots.appending(path: id.uuidString, directoryHint: .isDirectory))
    }

    /// Where a snapshot is assembled before it is complete.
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
