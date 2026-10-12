import Darwin
import Foundation
import Synchronization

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

// A file a client handed over as a descriptor, which osmatesd has no path to (ADR-0047).
extension DiskImageFile {
    static func status(of descriptor: Int32, name: String) throws -> stat {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw StorageError.handedFileUnreadable(name, String(cString: strerror(errno)))
        }
        guard status.st_mode & S_IFMT == S_IFREG else {
            throw StorageError.handedFileUnreadable(name, "it is not a regular file")
        }
        return status
    }

    // The descriptor shares its offset with the client's, and fcopyfile copies from that offset, so the copy starts
    // from 0 and is checked against the file's size.
    static func copy(
        _ descriptor: Int32, name: String, to destination: URL,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws {
        let size = UInt64(max(try status(of: descriptor, name: name).st_size, 0))
        let copy = HandedCopy(size: size, progress: progress)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(
                        with: Result { try copy.run(from: descriptor, name: name, to: destination) })
                }
            }
        } onCancel: {
            copy.cancel()
        }
        if copy.isCancelled {
            try? FileManager.default.removeItem(at: destination)
            throw CancellationError()
        }
    }
}

// One copy's state, which fcopyfile's callback reaches through its context pointer.
private final class HandedCopy: Sendable {
    let size: UInt64
    let progress: @Sendable (UInt64, UInt64) -> Void
    private let cancelled = Atomic<Bool>(false)

    init(size: UInt64, progress: @escaping @Sendable (UInt64, UInt64) -> Void) {
        self.size = size
        self.progress = progress
    }

    var isCancelled: Bool { cancelled.load(ordering: .relaxed) }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }

    func run(from descriptor: Int32, name: String, to destination: URL) throws {
        guard lseek(descriptor, 0, SEEK_SET) == 0 else {
            throw StorageError.handedFileUnreadable(name, String(cString: strerror(errno)))
        }
        let output = open(destination.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard output >= 0 else { throw StorageError.writeFailed(destination.path, String(cString: strerror(errno))) }
        defer { close(output) }
        guard let state = copyfile_state_alloc() else {
            throw StorageError.writeFailed(destination.path, "cannot set up the copy")
        }
        defer { copyfile_state_free(state) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: copyfile_callback_t = { what, stage, state, _, _, context in
            guard let context else { return COPYFILE_CONTINUE }
            let copy = Unmanaged<HandedCopy>.fromOpaque(context).takeUnretainedValue()
            if copy.isCancelled { return COPYFILE_QUIT }
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
                var copied: off_t = 0
                copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                copy.progress(UInt64(max(copied, 0)), copy.size)
            }
            return COPYFILE_CONTINUE
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context)
        let result = withExtendedLifetime(self) {
            fcopyfile(descriptor, output, state, copyfile_flags_t(COPYFILE_DATA))
        }
        if isCancelled { return }
        guard result == 0 else {
            throw StorageError.handedFileUnreadable(name, String(cString: strerror(errno)))
        }
        var written = stat()
        guard fstat(output, &written) == 0, UInt64(max(written.st_size, 0)) == size else {
            throw StorageError.shortCopy(name, expected: size, copied: UInt64(max(written.st_size, 0)))
        }
        progress(size, size)
    }
}
