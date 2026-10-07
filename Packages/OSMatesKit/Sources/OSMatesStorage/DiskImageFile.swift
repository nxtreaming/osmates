import Darwin
import Foundation

/// RAW disk images in the library.
enum DiskImageFile {
    /// Copies `source` to `destination`, then grows the copy to `size` bytes. On one APFS volume the copy is a clone,
    /// which is instant and shares every block with the source until one of them changes. The source in the image
    /// cache is read-only; the copy is writable.
    static func clone(_ source: URL, to destination: URL, size: UInt64) throws {
        guard copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
            throw StorageError.diskCopyFailed(source.path, String(cString: strerror(errno)))
        }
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
