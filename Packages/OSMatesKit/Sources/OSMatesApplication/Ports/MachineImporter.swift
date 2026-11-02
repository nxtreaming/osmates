import Foundation
import OSMatesDomain

// Reads another app's machine from the handed files in a process of its own, and writes its disks' current state as
// sparse RAW files in `folder`, `disk.img` and, for other disks, `disk-2.img` and on, with a macOS machine's platform
// files beside them (ADR-0117, ADR-0147). A refusal throws ImportProblem; a write the volume had no room for,
// VolumeFilled; a file that changed while it was read, ImportProblem.changedWhileRead. A survey of an ASIF disk comes
// back from the conversion with its size and boot.
public protocol MachineImporter: Sendable {
    func survey(_ source: HandedSource) async throws -> ImportSurvey
    // `limit` is what the disks may take of the volume; `progress` gets the bytes written so far.
    func convert(
        _ source: HandedSource, into folder: URL, limit: UInt64, options: ImportConversion,
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws -> ImportSurvey
}

// What a conversion writes beside the machine's disk.
public struct ImportConversion: Hashable, Sendable {
    // The other disks, as disk-2.img and on.
    public var otherDisks: Bool
    // A macOS machine's identifier, which a new identity leaves for the first start to make.
    public var macIdentifier: Bool

    public init(otherDisks: Bool = true, macIdentifier: Bool = true) {
        self.otherDisks = otherDisks
        self.macIdentifier = macIdentifier
    }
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
