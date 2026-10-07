import Darwin
import Foundation

enum DiskImageFile {
    static func copy(_ source: URL, to destination: URL) throws {
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
            throw StorageError.diskCopyFailed(source.path, String(cString: strerror(errno)))
        }
    }

    // The copy is renamed over `file`, so that `file` is never half replaced.
    static func replace(_ file: URL, withCopyOf source: URL) throws {
        let incoming = file.deletingLastPathComponent().appending(path: ".\(file.lastPathComponent).incoming")
        try? FileManager.default.removeItem(at: incoming)
        try copy(source, to: incoming)
        guard rename(incoming.path, file.path) == 0 else {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: incoming)
            throw StorageError.diskCopyFailed(file.path, reason)
        }
    }

    // An empty disk: a sparse file, which takes no room until the guest writes to it.
    static func create(_ url: URL, size: UInt64) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil), truncate(url.path, off_t(size)) == 0
        else {
            throw StorageError.writeFailed(url.path, String(cString: strerror(errno)))
        }
    }

    static func clone(_ source: URL, to destination: URL, size: UInt64) throws {
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
            throw StorageError.diskCopyFailed(source.path, String(cString: strerror(errno)))
        }
        // The source in the image cache is read-only.
        guard chmod(destination.path, 0o644) == 0 else {
            throw StorageError.diskCopyFailed(destination.path, String(cString: strerror(errno)))
        }
        let current = try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? UInt64 ?? 0
        guard size >= current else { throw StorageError.diskTooSmall(requested: size, image: current) }
        // Growing a file leaves a hole: the new space takes no room until the guest writes to it.
        guard truncate(destination.path, off_t(size)) == 0 else {
            throw StorageError.diskCopyFailed(destination.path, String(cString: strerror(errno)))
        }
    }
}
