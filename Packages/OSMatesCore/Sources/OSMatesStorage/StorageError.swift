import Foundation
import OSMatesDomain

public enum StorageError: Error, Equatable, Sendable {
    case bundleExists(String)
    case noBundle(VirtualMachineID)
    case noSnapshot(UUID)
    case diskCopyFailed(String, String)
    // The requested disk is smaller than the image it is made from.
    case diskTooSmall(requested: UInt64, image: UInt64)
    case seedFailed(String)
    case writeFailed(String, String)
    case readFailed(String, String)
    // A handed file that cannot be read through its descriptor, and why.
    case handedFileUnreadable(String, String)
    case shortCopy(String, expected: UInt64, copied: UInt64)
    // Disk images are copied only as clones (ADR-0053).
    case cannotClone(String)
}

extension StorageError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .bundleExists(let path):
            "A machine bundle already exists at \(path)."
        case .noBundle(let id):
            "There is no bundle for machine \(id)."
        case .noSnapshot(let id):
            "There is no snapshot \(id)."
        case .diskCopyFailed(let path, let reason):
            "The disk image \(path) could not be copied: \(reason)"
        case .diskTooSmall(let requested, let image):
            "The disk must be at least as large as its image: \(requested) bytes requested, \(image) bytes in the image."
        case .seedFailed(let reason):
            "The cloud-init seed could not be written: \(reason)"
        case .writeFailed(let path, let reason):
            "\(path) could not be written: \(reason)"
        case .readFailed(let path, let reason):
            "\(path) could not be read: \(reason)"
        case .handedFileUnreadable(let name, let reason):
            "\(name) could not be read: \(reason)"
        case .shortCopy(let name, let expected, let copied):
            "The copy of \(name) has \(copied) of its \(expected) bytes."
        case .cannotClone(let path):
            "The volume holding \(path) cannot clone files."
        }
    }
}
