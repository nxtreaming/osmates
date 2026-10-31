import Foundation
import OSMatesDomain

// The app's copy of a driver set's files, which the worker hands to the guest; a missing file or one whose SHA-256
// differs from the set's is refused, by its name (ADR-0114).
public protocol WindowsDriverFiles: Sendable {
    func contents(of file: WindowsDriverFile) throws -> Data
}

public enum WindowsDriverFileError: Error, Equatable, Sendable, CustomStringConvertible {
    case missing(WindowsDriverFile, reason: String)
    case changed(WindowsDriverFile, sha256: String)

    public var description: String {
        switch self {
        case .missing(let file, let reason): "The app's \(file) cannot be read: \(reason)"
        case .changed(let file, let sha256):
            "The app's \(file) has SHA-256 \(sha256), not the set's \(file.sha256)."
        }
    }
}
