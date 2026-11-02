import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// One write(2) a line or event; screens and trees renamed into place once (ADR-0101 point 9).
public final class FileRecordingStore: RecordingStore, Sendable {
    public static let defaultFolder = URL.applicationSupportDirectory.appending(
        path: "OSMates/Recordings", directoryHint: .isDirectory)
    static let subfolders = ["screens", "trees", "exec"]
    // The index's first line is its open line, and a line is far shorter than this.
    static let edge = 64 << 10

    public let folder: URL
    private let room: @Sendable (URL) -> UInt64?

    // `room` reads a folder's volume as the library does (ADR-0073).
    public init(
        folder: URL = FileRecordingStore.defaultFolder,
        room: @escaping @Sendable (URL) -> UInt64? = { try? FileMachineStore.volume(holding: $0).free }
    ) {
        self.folder = folder
        self.room = room
    }

    private static func failure(_ path: String) -> StorageError {
        .writeFailed(path, String(cString: strerror(errno)))
    }

    private static func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(url.path(percentEncoded: false), 0o700) == 0 else { throw failure(url.path(percentEncoded: false)) }
    }

    // Set at every start: a folder copied back from elsewhere would otherwise be backed up again.
    public func prepare() throws {
        try Self.makeFolder(folder)
        var url = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    public func folder(of id: RecordingID, machine: VirtualMachineID) -> URL {
        folder.appending(path: machine.description, directoryHint: .isDirectory).appending(
            path: id.description, directoryHint: .isDirectory)
    }

    public func create(_ id: RecordingID, machine: VirtualMachineID) throws {
        try Self.makeFolder(folder)
        let recording = folder(of: id, machine: machine)
        try Self.makeFolder(recording.deletingLastPathComponent())
        try Self.makeFolder(recording)
        for name in Self.subfolders {
            try Self.makeFolder(recording.appending(path: name, directoryHint: .isDirectory))
        }
    }

    // A torn last line, from a short write or a power loss, is ended first, so this one stays whole.
    public func append(_ data: Data, to file: String, of id: RecordingID, machine: VirtualMachineID) throws {
        let path = folder(of: id, machine: machine).appending(path: file).path(percentEncoded: false)
        let descriptor = open(path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.failure(path) }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw Self.failure(path) }
        guard status.st_mode & S_IFMT == S_IFREG else {
            throw StorageError.writeFailed(path, String(cString: strerror(EFTYPE)))
        }
        var last: UInt8 = 0x0A
        if status.st_size > 0, pread(descriptor, &last, 1, status.st_size - 1) != 1 {
            throw Self.failure(path)
        }
        let line = last == 0x0A ? data : Data([0x0A]) + data
        let written = line.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        guard written == line.count else { throw Self.failure(path) }
    }

    public func writeOnce(_ data: Data, named file: String, of id: RecordingID, machine: VirtualMachineID) throws
        -> Bool
    {
        let target = folder(of: id, machine: machine).appending(path: file)
        let path = target.path(percentEncoded: false)
        var status = stat()
        if lstat(path, &status) == 0 {
            return false
        }
        let temporary = target.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).part")
            .path(percentEncoded: false)
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.failure(temporary) }
        let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        close(descriptor)
        guard written == data.count else {
            let error = Self.failure(temporary)
            unlink(temporary)
            throw error
        }
        guard renamex_np(temporary, path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            unlink(temporary)
            guard code == EEXIST else { throw StorageError.writeFailed(path, String(cString: strerror(code))) }
            return false
        }
        return true
    }

    // A process of the person's may have left a pipe, a device or a link at a name the index gives: only a plain file
    // is read, and its open never waits.
    private static func plainFile(_ path: String) throws -> FileHandle {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw StorageError.readFailed(path, String(cString: strerror(errno))) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            throw StorageError.readFailed(path, String(cString: strerror(EFTYPE)))
        }
        return handle
    }

    public func sha256(of file: String, of id: RecordingID, machine: VirtualMachineID) throws -> String {
        let handle = try Self.plainFile(
            folder(of: id, machine: machine).appending(path: file).path(percentEncoded: false))
        var digest = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            digest.update(data: chunk)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public func size(of file: String, of id: RecordingID, machine: VirtualMachineID) throws -> UInt64 {
        let path = folder(of: id, machine: machine).appending(path: file).path(percentEncoded: false)
        var status = stat()
        guard lstat(path, &status) == 0 else { throw StorageError.readFailed(path, String(cString: strerror(errno))) }
        guard status.st_mode & S_IFMT == S_IFREG else {
            throw StorageError.readFailed(path, String(cString: strerror(EFTYPE)))
        }
        return UInt64(status.st_size)
    }

    public func list() throws -> [StoredRecording] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: folder.path(percentEncoded: false)) else { return [] }
        var recordings: [StoredRecording] = []
        for machineFolder in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            guard let machine = VirtualMachineID(machineFolder.lastPathComponent) else { continue }
            let entries =
                (try? manager.contentsOfDirectory(
                    at: machineFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for entry in entries {
                guard let id = RecordingID(entry.lastPathComponent) else { continue }
                let index = entry.appending(path: RecordingFiles.index)
                let (first, last) = Self.edgeLines(of: index)
                let open = first.flatMap { try? RecordingIndexLine.parse($0) }
                let close = last.flatMap { try? RecordingIndexLine.parse($0) }.flatMap { $0.type == .close ? $0 : nil }
                let modified =
                    (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
                recordings.append(
                    StoredRecording(
                        id: id, machine: machine, bytes: Self.size(of: entry), open: open?.type == .open ? open : nil,
                        close: close, modified: modified))
            }
        }
        return recordings
    }

    private static func size(of folder: URL) -> UInt64 {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        var total: UInt64 = 0
        while let file = files?.nextObject() as? URL {
            total += UInt64((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    private static func edgeLines(of index: URL) -> (first: Data?, last: Data?) {
        guard let handle = try? plainFile(index.path(percentEncoded: false)) else { return (nil, nil) }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: edge)) ?? Data()
        let first = head.firstIndex(of: 0x0A).map { head[head.startIndex..<$0] }
        guard let end = try? handle.seekToEnd(), end > 0 else { return (first.map { Data($0) }, nil) }
        let start = end > UInt64(edge) ? end - UInt64(edge) : 0
        try? handle.seek(toOffset: start)
        let tail = (try? handle.readToEnd()) ?? Data()
        let lines = tail.split(separator: 0x0A, omittingEmptySubsequences: false)
        // An incomplete last line, as after a crash, has no `\n` after it.
        let last = tail.last == 0x0A ? lines.dropLast().last : nil
        return (first.map { Data($0) }, last.map { Data($0) })
    }

    public func index(of id: RecordingID, after: Int, limit: Int, maxBytes: Int) throws -> RecordingIndexPage {
        guard let machine = try list().first(where: { $0.id == id })?.machine else {
            throw ServiceError.noSuchRecording(id.description)
        }
        let recording = folder(of: id, machine: machine)
        let data =
            try Self.plainFile(recording.appending(path: RecordingFiles.index).path(percentEncoded: false))
            .readToEnd() ?? Data()
        var lines = data.split(separator: 0x0A, omittingEmptySubsequences: false).map { Data($0) }
        // Only whole lines.
        lines.removeLast()
        let isOpen = lines.last.flatMap { try? RecordingIndexLine.parse($0) }?.type != .close
        var page: [Data] = []
        var bytes = 0
        for line in lines.dropFirst(after) {
            if !page.isEmpty, page.count >= limit || bytes + line.count > maxBytes {
                break
            }
            page.append(line)
            bytes += line.count
        }
        let next = after + page.count < lines.count ? after + page.count : nil
        return RecordingIndexPage(lines: page, folder: recording, isOpen: isOpen, next: next)
    }

    // A machine's folder goes with its last recording.
    public func remove(_ id: RecordingID, machine: VirtualMachineID) throws {
        let recording = folder(of: id, machine: machine)
        try FileManager.default.removeItem(at: recording)
        let machineFolder = recording.deletingLastPathComponent()
        if (try? FileManager.default.contentsOfDirectory(atPath: machineFolder.path(percentEncoded: false)))?
            .isEmpty == true
        {
            try? FileManager.default.removeItem(at: machineFolder)
        }
    }

    public func availableRoom() -> UInt64? {
        room(folder)
    }
}
