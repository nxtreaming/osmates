import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// The one way to a disc's image (ADR-0152). A guest that writes a shared folder can leave links in it (ADR-0082), so
// the person's chosen file may not be one, and the worker opens a recorded path without following any.
public struct HostDiscImages: DiscImages {
    // The clone call, which a test replaces to see how its errors read.
    let cloneFile: @Sendable (_ source: Int32, _ folder: Int32, _ name: String) -> Int32

    public init() {
        self.init { source, folder, name in fclonefileat(source, folder, name, 0) }
    }

    init(cloneFile: @escaping @Sendable (Int32, Int32, String) -> Int32) {
        self.cloneFile = cloneFile
    }

    // The file the person chose, before it is sent: not a link or a Finder alias, a regular file of a disc's size. Only
    // its folder is resolved (ADR-0077 point 6): a link put in the file's place later fails the worker's open.
    public static func chosen(_ file: URL) throws -> URL {
        let name = DiscFile.name(of: file)
        do throws(DiscRefusal) {
            let folder = file.deletingLastPathComponent().path(percentEncoded: false)
            guard !name.isEmpty, name != "/" else { throw .notRegular }
            guard let real = realpath(folder, nil) else { throw refusal(errno, file, byWorker: false) }
            defer { free(real) }
            let path = URL(filePath: String(cString: real), directoryHint: .isDirectory).appending(path: name)
            var status = stat()
            guard lstat(path.path(percentEncoded: false), &status) == 0 else {
                throw refusal(errno, file, byWorker: false)
            }
            if status.st_mode & S_IFMT == S_IFLNK { throw .link }
            guard status.st_mode & S_IFMT == S_IFREG else { throw .notRegular }
            if (try? path.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == true { throw .link }
            try DiscFile.check(size: UInt64(status.st_size))
            return path
        } catch {
            throw ServiceError.discUnavailable(disc: name, reason: error)
        }
    }

    // O_NONBLOCK so that a FIFO in its place opens without waiting for a writer, and is then refused.
    public func open(_ disc: URL, outside protected: [URL]) throws(DiscRefusal) -> OpenedDisc {
        let path = disc.path(percentEncoded: false)
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw Self.refusal(errno, disc) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            let error = errno
            close(descriptor)
            throw Self.refusal(error, disc)
        }
        let opened = OpenedDisc(descriptor: descriptor, size: UInt64(max(0, status.st_size)), path: disc)
        guard status.st_mode & S_IFMT == S_IFREG else { throw .notRegular }
        guard let real = Self.path(of: descriptor) else { throw .unreadable(String(cString: strerror(errno))) }
        let volumePaths = protected.map { URL(filePath: HostFiles().volumePath($0.path(percentEncoded: false))) }
        if volumePaths.contains(where: { SharedFolder.overlap(real, $0) }) { throw .protected }
        try DiscFile.check(size: opened.size)
        return opened
    }

    // A clone of the open file, in a folder only OSMates writes: EXDEV and ENOTSUP mean the folder's volume cannot
    // hold one.
    public func clone(_ disc: OpenedDisc, into folder: URL) throws(DiscRefusal) -> URL {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw .unreadable(error.localizedDescription)
        }
        let directory = Darwin.open(folder.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw .unreadable(String(cString: strerror(errno))) }
        defer { close(directory) }
        let name = "\(UUID().uuidString).iso"
        guard cloneFile(disc.descriptor, directory, name) == 0 else {
            let error = errno
            throw error == EXDEV || error == ENOTSUP ? .otherVolume : .unreadable(String(cString: strerror(error)))
        }
        return folder.appending(path: name)
    }

    // The worker's EPERM is macOS's privacy setting for the folder, such as a removable or network volume the person
    // did not allow; EACCES is the file's own permissions.
    static func refusal(_ error: Int32, _ disc: URL, byWorker: Bool = true) -> DiscRefusal {
        switch error {
        case ELOOP: .link
        case ENOENT, ENOTDIR: .missing
        case EPERM where byWorker: .notAllowed(folder: disc.deletingLastPathComponent().lastPathComponent)
        default: .unreadable(String(cString: strerror(error)))
        }
    }

    // Where an open file is on its volume, through no link or firmlink.
    private static func path(of descriptor: Int32) -> URL? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH_NOFIRMLINK, &buffer) == 0 else { return nil }
        return URL(filePath: String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
    }
}
