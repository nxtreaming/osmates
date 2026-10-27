import Darwin
import Foundation

// Writes on permanent storage when they return, which a Mac that loses power still has (ADR-0064, ADR-0093).
enum DurableFile {
    static func create(_ data: Data, at file: URL) throws {
        let descriptor = open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw StorageError.writeFailed(file.path, String(cString: strerror(errno))) }
        defer { close(descriptor) }
        let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        guard written == data.count, fcntl(descriptor, F_FULLFSYNC) != -1 else {
            throw StorageError.writeFailed(file.path, String(cString: strerror(errno)))
        }
    }

    // Through a file beside it and a rename, so that a reader finds the old data or the new.
    static func replace(_ file: URL, with data: Data) throws {
        let staged = file.deletingLastPathComponent().appending(path: ".\(file.lastPathComponent).writing")
        unlink(staged.path)
        do {
            try create(data, at: staged)
            guard rename(staged.path, file.path) == 0 else {
                throw StorageError.writeFailed(file.path, String(cString: strerror(errno)))
            }
        } catch StorageError.writeFailed(_, let reason) {
            unlink(staged.path)
            throw StorageError.writeFailed(file.path, reason)
        }
        synchronize(file.deletingLastPathComponent())
    }

    static func synchronize(_ folder: URL) {
        let descriptor = open(folder.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        _ = fcntl(descriptor, F_FULLFSYNC)
        close(descriptor)
    }
}
