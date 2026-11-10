import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// A share's folder read for its return paths (ADR-0168). The share's own path is the person's and may be a link; every
// name below it is opened from its folder's descriptor with O_NOFOLLOW, so a link the guest puts on the way, also one
// swapped in while a scan runs, fails instead of leading out of the share. A file is opened with O_NONBLOCK, so a FIFO
// swapped in for it cannot hold the read.
public struct HostShareFiles: ShareFiles {
    public init() {}

    public func entries(of folder: [String], in root: String, limit: Int) throws -> ShareListing {
        let path = Self.path(root, folder)
        let descriptor = try Self.open(folder, in: root)
        guard let stream = fdopendir(descriptor) else {
            let reason = Self.reason()
            close(descriptor)
            throw HostFileError.unreadable(path, reason)
        }
        defer { closedir(stream) }
        let folderDescriptor = dirfd(stream)
        var entries: [ShareEntry] = []
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw HostFileError.unreadable(path, Self.reason()) }
                return ShareListing(entries: entries)
            }
            let name = withUnsafeBytes(of: item.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            guard entries.count < limit else { return ShareListing(entries: entries, isCut: true) }
            var status = stat()
            guard fstatat(folderDescriptor, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                // Gone since the folder was read.
                if errno == ENOENT { continue }
                throw HostFileError.unreadable(path + "/" + name, Self.reason())
            }
            entries.append(Self.entry(name, status, in: folderDescriptor))
        }
    }

    public func sha256(of file: [String], in root: String, limit: UInt64) throws -> String? {
        var hash = SHA256()
        let read = try withFile(file, in: root, limit: limit) { bytes in hash.update(data: bytes) }
        guard read else { return nil }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public func read(_ file: [String], in root: String, limit: UInt64) throws -> [UInt8]? {
        var content: [UInt8] = []
        let read = try withFile(file, in: root, limit: limit) { bytes in content.append(contentsOf: bytes) }
        return read ? content : nil
    }

    // Each chunk to `take`; false, with what was taken, when the file has more than `limit` bytes.
    private func withFile(
        _ file: [String], in root: String, limit: UInt64, take: (UnsafeRawBufferPointer) -> Void
    ) throws -> Bool {
        let path = Self.path(root, file)
        guard let name = file.last else { throw HostFileError.notPlain(path) }
        let folder = try Self.open(Array(file.dropLast()), in: root)
        defer { close(folder) }
        let descriptor = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw HostFileError.unreadable(path, Self.reason()) }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw HostFileError.unreadable(path, Self.reason()) }
        guard status.st_mode & S_IFMT == S_IFREG else { throw HostFileError.notPlain(path) }
        guard UInt64(status.st_size) <= limit else { return false }
        let chunk = 1 << 20
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buffer.deallocate() }
        var total: UInt64 = 0
        while true {
            let count = Darwin.read(descriptor, buffer.baseAddress, chunk)
            if count < 0 {
                if errno == EINTR { continue }
                throw HostFileError.unreadable(path, Self.reason())
            }
            if count == 0 { return true }
            total += UInt64(count)
            // It grew since its size was read.
            guard total <= limit else { return false }
            take(UnsafeRawBufferPointer(rebasing: buffer[..<count]))
        }
    }

    // The folder's descriptor, each name opened from the one before it and none through a link.
    private static func open(_ folder: [String], in root: String) throws -> Int32 {
        var descriptor = Darwin.open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw HostFileError.unreadable(root, reason()) }
        for (index, name) in folder.enumerated() {
            let next = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let failure = next < 0 ? reason() : nil
            close(descriptor)
            if let failure {
                throw HostFileError.unreadable(path(root, Array(folder[...index])), failure)
            }
            descriptor = next
        }
        return descriptor
    }

    private static func entry(_ name: String, _ status: stat, in folder: Int32) -> ShareEntry {
        let kind: ShareEntry.Kind =
            switch status.st_mode & S_IFMT {
            case S_IFREG: .file
            case S_IFDIR: .folder
            case S_IFLNK: .link
            default: .other
            }
        return ShareEntry(
            name: name, kind: kind, size: UInt64(max(0, status.st_size)),
            executable: status.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH) != 0,
            modifiedSeconds: Int64(status.st_mtimespec.tv_sec),
            modifiedNanoseconds: UInt32(status.st_mtimespec.tv_nsec),
            target: kind == .link ? target(of: name, in: folder) : nil)
    }

    // A link's target as its bytes are, up to PATH_MAX.
    private static func target(of name: String, in folder: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = buffer.withUnsafeMutableBytes { bytes in
            readlinkat(folder, name, bytes.baseAddress, bytes.count)
        }
        guard count >= 0 else { return nil }
        return String(decoding: buffer.prefix(count), as: UTF8.self)
    }

    private static func path(_ root: String, _ names: [String]) -> String {
        ([root.hasSuffix("/") ? String(root.dropLast()) : root] + names).joined(separator: "/")
    }

    private static func reason() -> String {
        String(cString: strerror(errno))
    }
}
