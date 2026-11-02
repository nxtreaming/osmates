import Foundation
import OSMatesDomain

// The volume of a file a client opened for an export: its name, the room it has, the largest file it takes, and whether
// it keeps holes (ADR-0147 point 8).
public struct ExportVolume: Hashable, Sendable {
    public var name: String
    public var available: UInt64
    // From _PC_FILESIZEBITS; nil when it takes any disk OSMates makes.
    public var largestFile: UInt64?
    // From _PC_MIN_HOLE_SIZE: a file there takes only the blocks written.
    public var keepsHoles: Bool

    public init(name: String, available: UInt64, largestFile: UInt64?, keepsHoles: Bool) {
        self.name = name
        self.available = available
        self.largestFile = largestFile
        self.keepsHoles = keepsHoles
    }
}

// Writes a machine's disk, read from a clone's descriptor, into a file a client opened: RAW, or qcow2 version 3 by
// OSMates' own writer. It parses nothing a guest or another app wrote, so it runs in osmatesd (ADR-0147 point 8).
public protocol DiskExporter: Sendable {
    func isRegularFile(_ destination: FileHandle) -> Bool
    func volume(of destination: FileHandle) throws -> ExportVolume
    // The disk's size, and the most the file takes, on a volume that keeps holes or not.
    func measure(_ source: FileHandle, format: DiskExportFormat, keepsHoles: Bool) throws -> (
        size: UInt64, needed: UInt64
    )
    // Once the destination was checked and has room.
    func empty(_ destination: FileHandle) throws
    // Writes from the destination's start, which osmatesd emptied; `progress` gets the source's bytes read and their
    // total. A cancel empties the destination. Returns what the file takes.
    func write(
        _ source: FileHandle, format: DiskExportFormat, into destination: FileHandle,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> UInt64
}
