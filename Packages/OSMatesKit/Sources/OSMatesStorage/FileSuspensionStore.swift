import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// A machine's `suspended/`, which only its worker writes, and osmatesd reads and discards while the machine does not
// run (ADR-0014, ADR-0064).
public struct FileSuspensionStore: SuspensionStore {
    public init() {}

    public func suspension(at place: SuspensionFiles) throws -> Suspension? {
        let data: Data
        do {
            data = try Data(contentsOf: place.record)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        } catch {
            throw StorageError.readFailed(place.record.path, error.localizedDescription)
        }
        do {
            return try Suspension.decode(data)
        } catch {
            throw StorageError.readFailed(place.record.path, String(describing: error))
        }
    }

    public func stage(_ place: SuspensionFiles) throws {
        let staged = place.staged.url
        try? FileManager.default.removeItem(at: staged)
        do {
            try FileManager.default.createDirectory(
                at: staged, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            throw StorageError.writeFailed(staged.path, error.localizedDescription)
        }
    }

    // A place that already holds a suspension is not replaced: rename(2) refuses a folder that is not empty.
    public func commit(_ suspension: Suspension, to place: SuspensionFiles) throws {
        let staged = place.staged
        try Self.write(try suspension.encoded(), to: staged.record)
        guard rename(staged.url.path, place.url.path) == 0 else {
            throw StorageError.writeFailed(place.url.path, String(cString: strerror(errno)))
        }
        // Past the rename the suspension stands, so the folder's flush is the volume's next if it cannot be now.
        Self.synchronize(place.url.deletingLastPathComponent())
    }

    public func discardStaged(_ place: SuspensionFiles) {
        try? FileManager.default.removeItem(at: place.staged.url)
    }

    // The rename into the trash is the discard, on permanent storage before a resumed guest writes its disks; the
    // files, gigabytes of memory, go on the trash's thread (ADR-0053).
    public func discard(_ place: SuspensionFiles) throws {
        guard FileManager.default.fileExists(atPath: place.url.path) else { return }
        try Self.trash(for: place).discard(place.url)
        Self.synchronize(place.url.deletingLastPathComponent())
    }

    // A bundle's is the library's trash, which osmatesd empties again when it starts should the worker end first; a
    // spec file's place has one beside it.
    private static func trash(for place: SuspensionFiles) -> LibraryTrash {
        let holder = place.url.deletingLastPathComponent()
        let isBundle = holder.pathExtension == MachineBundle.pathExtension
        return LibraryTrash(library: isBundle ? holder.deletingLastPathComponent() : holder)
    }

    private static func write(_ data: Data, to file: URL) throws {
        let descriptor = open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw StorageError.writeFailed(file.path, String(cString: strerror(errno))) }
        defer { close(descriptor) }
        let written = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        guard written == data.count, fcntl(descriptor, F_FULLFSYNC) != -1 else {
            throw StorageError.writeFailed(file.path, String(cString: strerror(errno)))
        }
    }

    private static func synchronize(_ folder: URL) {
        let descriptor = open(folder.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        _ = fcntl(descriptor, F_FULLFSYNC)
        close(descriptor)
    }
}
