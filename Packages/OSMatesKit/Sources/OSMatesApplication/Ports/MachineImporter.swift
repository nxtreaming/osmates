import Foundation
import OSMatesDomain

// Reads another app's Windows machine from the handed files in a process of its own, and writes its disk's current
// state as a sparse RAW `disk.img` in `folder` (ADR-0117). A refusal throws ImportProblem; a write the volume had no
// room for, VolumeFilled; a file that changed while it was read, ImportProblem.changedWhileRead.
public protocol MachineImporter: Sendable {
    func survey(_ source: HandedSource) async throws -> ImportSurvey
    // `limit` is what the disk may take of the volume; `progress` gets the bytes written so far.
    func convert(
        _ source: HandedSource, into folder: URL, limit: UInt64, progress: @escaping @Sendable (UInt64) -> Void
    ) async throws -> ImportSurvey
}

// A source of sparse extents that holds more than the copy may write (ADR-0104).
public struct ImportRoomExceeded: Error, Hashable, Sendable {
    public var needed: UInt64
    public var available: UInt64

    public init(needed: UInt64, available: UInt64) {
        self.needed = needed
        self.available = available
    }
}
