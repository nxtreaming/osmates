import Foundation
import OSMatesDomain

// Files are named by their path in a recording's folder, `<machine id>/<recording id>/` (ADR-0101 point 9).
public protocol RecordingStore: Sendable {
    // Makes the folder only its owner reads, which backups leave out.
    func prepare() throws
    func folder(of id: RecordingID, machine: VirtualMachineID) -> URL
    func create(_ id: RecordingID, machine: VirtualMachineID) throws
    // One whole write of a line or an event, after a line feed when the file ends in a torn line.
    func append(_ data: Data, to file: String, of id: RecordingID, machine: VirtualMachineID) throws
    // False when the file is there already, as an unchanged screen is.
    func writeOnce(_ data: Data, named file: String, of id: RecordingID, machine: VirtualMachineID) throws -> Bool
    func sha256(of file: String, of id: RecordingID, machine: VirtualMachineID) throws -> String
    func size(of file: String, of id: RecordingID, machine: VirtualMachineID) throws -> UInt64
    func list() throws -> [StoredRecording]
    // Lines without their `\n`, up to `limit` or `maxBytes`, after the first `after`; `noSuchRecording` for none.
    func index(of id: RecordingID, after: Int, limit: Int, maxBytes: Int) throws -> RecordingIndexPage
    func remove(_ id: RecordingID, machine: VirtualMachineID) throws
    // The volume's free bytes as the library reads them, nil when it cannot be read.
    func availableRoom() -> UInt64?
}
