import Foundation
import OSMatesDomain

// The folder exports go to: a file is written beside the name it takes, under a hidden name, and takes that name only
// once it is complete, so a collector never reads half of one (ADR-0196).
public protocol AuditExportFiles: Sendable {
    // Makes the folder when it is missing. With `unique`, a name another file has takes `-2`, `-3`, and so on;
    // without, it is refused.
    func create(_ name: String, in folder: String, unique: Bool) throws -> any AuditExportWriter
    // The exports the folder holds, by name.
    func exports(in folder: String) throws -> [String]
    func remove(_ name: String, in folder: String) throws
}

public protocol AuditExportWriter: AnyObject, Sendable {
    // Where it goes, as the person reads it: a path, or `-` for standard output.
    var path: String { get }
    func write(_ data: Data) throws
    // Synced to the drive and under its name.
    func finish() throws
    // Nothing of it is left.
    func discard()
}

public enum AuditExportFileError: Error, Hashable, Sendable, CustomStringConvertible {
    case exists(String)
    case notAFolder(String)
    case failed(String)

    public var description: String {
        switch self {
        case .exists(let path): "\(path) exists; name another file"
        case .notAFolder(let path): "\(path) is not a folder"
        case .failed(let reason): reason
        }
    }
}
