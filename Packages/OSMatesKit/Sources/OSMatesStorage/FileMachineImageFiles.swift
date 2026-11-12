import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// The library's side of pushes and pulls. A push reads clones of the template's files, made in its bundle, opened and
// unlinked at once, as an export does. A pull writes into `.pulls/<digest>` of the startup volume's library, out of
// backups, which a later pull of the same manifest goes on from and the pull of another sends to the trash; once whole
// it is renamed into the library as the template's bundle (ADR-0186).
public struct FileMachineImageFiles: MachineImageFiles {
    private let store: FileMachineStore

    public init(store: FileMachineStore) {
        self.store = store
    }

    static let fixedFiles = ["nvram.bin", "auxiliary-storage.bin", "hardware-model.bin", "firmware.fd", "clock"]
    static let filesRecord = "files.json"
    static let chunksRecord = "chunks.jsonl"

    var pulls: URL { store.library.appending(path: ".pulls", directoryHint: .isDirectory) }

    func folder(of digest: OCIDigest) -> URL {
        pulls.appending(path: digest.hex, directoryHint: .isDirectory)
    }

    // MARK: - Push

    public func open(_ machine: VirtualMachineID, job: JobID) async throws -> any OpenedTemplateFiles {
        let bundle = store.bundle(for: machine)
        var paths = [bundle.rootDisk.lastPathComponent]
        paths += FileMachineStore.dataDiskNumbers.map(MachineBundle.dataDiskName)
        paths += Self.fixedFiles
        let tpm = (try? FileManager.default.contentsOfDirectory(atPath: bundle.tpmState.path)) ?? []
        paths += tpm.sorted().map { "tpm/\($0)" }
        var files: [MachineImageFile] = []
        var handles: [String: FileHandle] = [:]
        for path in paths {
            let file = bundle.url.appending(path: path)
            var status = stat()
            guard lstat(file.path, &status) == 0 else {
                guard path != bundle.rootDisk.lastPathComponent else { throw StorageError.noBundle(machine) }
                continue
            }
            guard status.st_mode & S_IFMT == S_IFREG else { continue }
            guard let largest = MachineImageFormat.largestSize(of: path), UInt64(max(status.st_size, 0)) <= largest
            else {
                throw StorageError.readFailed(file.path, "it is not a file a template's image carries")
            }
            // Named as an export's clone, which the next start takes up if osmatesd stopped before the unlink.
            let handle = try Self.openClone(
                of: file, as: bundle.url.appending(path: ".export-\(job)-\(files.count).img"))
            var opened = stat()
            guard fstat(handle.fileDescriptor, &opened) == 0 else {
                throw StorageError.readFailed(file.path, String(cString: strerror(errno)))
            }
            files.append(MachineImageFile(path: path, size: UInt64(max(opened.st_size, 0))))
            handles[path] = handle
        }
        return OpenedFiles(files: files, handles: handles)
    }

    private static func openClone(of file: URL, as clone: URL) throws -> FileHandle {
        try? FileManager.default.removeItem(at: clone)
        try DiskImageFile.copy(file, to: clone)
        let descriptor = Darwin.open(clone.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        let code = errno
        unlink(clone.path)
        guard descriptor >= 0 else { throw StorageError.readFailed(clone.path, String(cString: strerror(code))) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    // Unchecked: the handles are only read with pread, which takes its own offset.
    private struct OpenedFiles: OpenedTemplateFiles, @unchecked Sendable {
        let files: [MachineImageFile]
        let handles: [String: FileHandle]

        func read(_ path: String, at offset: UInt64, length: UInt64) async throws -> Data? {
            guard let handle = handles[path] else { throw StorageError.readFailed(path, "it is not opened") }
            let descriptor = handle.fileDescriptor
            // SEEK_DATA finds the range's first data, ENXIO none to the file's end.
            let data = lseek(descriptor, off_t(offset), SEEK_DATA)
            if data < 0, errno == ENXIO { return nil }
            if data >= 0, UInt64(data) >= offset + length { return nil }
            let bytes = try FileMachineImageFiles.read(descriptor, at: offset, length: Int(length), name: path)
            return FileMachineImageFiles.isZero(bytes) ? nil : bytes
        }
    }

    static func read(_ descriptor: Int32, at offset: UInt64, length: Int, name: String) throws -> Data {
        var data = Data(count: length)
        let read = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            var done = 0
            while done < length {
                let count = pread(descriptor, base + done, length - done, off_t(offset) + off_t(done))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return count < 0 ? -1 : done }
                done += count
            }
            return done
        }
        guard read == length else {
            throw StorageError.readFailed(name, read < 0 ? String(cString: strerror(errno)) : "it ended early")
        }
        return data
    }

    private static let zeros = Data(count: 64 << 10)

    static func isZero(_ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            zeros.withUnsafeBytes { zero in
                guard let base = bytes.baseAddress, let empty = zero.baseAddress else { return true }
                var offset = 0
                while offset < bytes.count {
                    let count = min(zero.count, bytes.count - offset)
                    guard memcmp(base + offset, empty, count) == 0 else { return false }
                    offset += count
                }
                return true
            }
        }
    }

    // MARK: - Pull

    public func beginPull(_ digest: OCIDigest, files: [MachineImageFile]) async throws -> PartialPull {
        let folder = folder(of: digest)
        do {
            try FileManager.default.createDirectory(at: pulls, withIntermediateDirectories: true)
            try FileMachineStore.setExcludedFromBackup(true, pulls)
            for other in try FileManager.default.contentsOfDirectory(at: pulls, includingPropertiesForKeys: nil)
            where other.lastPathComponent != digest.hex {
                try store.trash.discard(other)
            }
        } catch let error as StorageError {
            throw error
        } catch {
            throw StorageError.writeFailed(pulls.path, error.localizedDescription)
        }
        let record = folder.appending(path: Self.filesRecord)
        if let kept = try? Data(contentsOf: record),
            (try? JSONDecoder().decode([MachineImageFile].self, from: kept)) == files
        {
            return PartialPull(digest: digest, written: Self.written(in: folder, files: files))
        }
        do {
            try store.trash.discard(folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for file in files {
                let url = folder.appending(path: file.path)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try DiskImageFile.create(url, size: file.size)
            }
            try JSONEncoder().encode(files).write(to: record, options: .atomic)
        } catch {
            if let filled = Self.filled(error, at: folder) { throw filled }
            if let error = error as? StorageError { throw error }
            throw StorageError.writeFailed(folder.path, error.localizedDescription)
        }
        return PartialPull(digest: digest)
    }

    // The chunks recorded, each line one; a line cut short by a stop is left out.
    private static func written(in folder: URL, files: [MachineImageFile]) -> Set<MachineImageChunk> {
        guard let text = try? String(contentsOf: folder.appending(path: chunksRecord), encoding: .utf8) else {
            return []
        }
        let paths = Set(files.map(\.path))
        return Set(
            text.split(separator: "\n").compactMap { line in
                try? JSONDecoder().decode(MachineImageChunk.self, from: Data(line.utf8))
            }.filter { paths.contains($0.path) })
    }

    public func holds(_ chunk: MachineImageChunk, in pull: PartialPull) async throws -> Bool {
        let file = folder(of: pull.digest).appending(path: chunk.path)
        let descriptor = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard let data = try? Self.read(descriptor, at: chunk.offset, length: Int(chunk.length), name: chunk.path)
        else { return false }
        return OCIDigest.of(data) == chunk.digest
    }

    public func write(_ data: Data, as chunk: MachineImageChunk, in pull: PartialPull) async throws {
        let folder = folder(of: pull.digest)
        let file = folder.appending(path: chunk.path)
        let descriptor = Darwin.open(file.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw StorageError.writeFailed(file.path, String(cString: strerror(errno))) }
        defer { close(descriptor) }
        let failure = data.withUnsafeBytes { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return 0 }
            var done = 0
            while done < buffer.count {
                let count = pwrite(descriptor, base + done, buffer.count - done, off_t(chunk.offset) + off_t(done))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return errno }
                done += count
            }
            return 0
        }
        guard failure == 0 else {
            if failure == ENOSPC || failure == EDQUOT { throw VolumeFilled(volume: Self.volumeName(of: folder)) }
            throw StorageError.writeFailed(file.path, String(cString: strerror(failure)))
        }
        var line = try JSONEncoder().encode(chunk)
        line.append(UInt8(ascii: "\n"))
        let record = folder.appending(path: Self.chunksRecord)
        let log = Darwin.open(record.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard log >= 0 else { throw StorageError.writeFailed(record.path, String(cString: strerror(errno))) }
        defer { close(log) }
        let written = line.withUnsafeBytes { Darwin.write(log, $0.baseAddress, $0.count) }
        guard written == line.count else {
            throw StorageError.writeFailed(record.path, String(cString: strerror(errno)))
        }
    }

    public func commit(_ pull: PartialPull, as template: MachineConfiguration) async throws {
        let folder = folder(of: pull.digest)
        let bundle = MachineBundle(url: folder)
        do {
            try template.encoded().write(to: bundle.configuration, options: .atomic)
            for record in [Self.filesRecord, Self.chunksRecord] {
                try? FileManager.default.removeItem(at: folder.appending(path: record))
            }
            try FileMachineStore.setExcludedFromBackup(!store.backsUpMachines(), folder)
            store.folders.place(template.id, in: store.library)
            let destination = store.bundle(for: template.id).url
            guard !DiskImageFile.exists(destination) else { throw StorageError.bundleExists(destination.path) }
            try FileManager.default.moveItem(at: folder, to: destination)
        } catch let error as StorageError {
            throw error
        } catch {
            throw StorageError.writeFailed(folder.path, error.localizedDescription)
        }
    }

    private static func filled(_ error: any Error, at folder: URL) -> VolumeFilled? {
        let error = error as NSError
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        let posix = [error, underlying].compactMap { $0 }.filter { $0.domain == NSPOSIXErrorDomain }.map(\.code)
        guard posix.contains(Int(ENOSPC)) || posix.contains(Int(EDQUOT)) || error.code == NSFileWriteOutOfSpaceError
        else { return nil }
        return VolumeFilled(volume: volumeName(of: folder))
    }

    private static func volumeName(of folder: URL) -> String {
        (try? FileMachineStore.freeSpace(holding: folder).name) ?? folder.path
    }
}
