import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// A workspace's baseline in the machine's bundle (ADR-0082 point 7), cloned through descriptors that follow no link,
// so that a link put in a folder's place while the copy runs cannot take it out of the folder.
extension HostFiles {
    public func cloneTree(_ names: [String]?, from folder: String, into staging: String) throws -> ClonedTree {
        let source = Darwin.open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard source >= 0 else { throw HostFileError.unreadable(folder, String(cString: strerror(errno))) }
        defer { close(source) }
        try makeFolder(staging)
        let target = Darwin.open(staging, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard target >= 0 else { throw HostFileError.unwritable(staging, String(cString: strerror(errno))) }
        defer { close(target) }
        var tree = ClonedTree()
        if let names {
            var folders = FolderPairs(source: source, target: target, root: folder)
            defer { folders.closeAll() }
            for name in names.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                let parts = name.split(separator: "/").map(String.init)
                guard let last = parts.last, !parts.contains(where: { $0 == "." || $0 == ".." }) else { continue }
                guard let (from, to) = try folders.open(Array(parts.dropLast())) else { continue }
                try Self.clone(last, path: name, from: from, to: to, walking: false, into: &tree)
            }
        } else {
            try Self.walk(source, target, prefix: "", into: &tree)
        }
        return tree
    }

    private static func walk(_ source: Int32, _ target: Int32, prefix: String, into tree: inout ClonedTree) throws {
        for name in try names(in: source, path: prefix) {
            // A repository's own folder never goes in as files; a diff could not name them.
            if name.lowercased() == ".git" {
                tree.leftOut.append(WorkspaceLeftOut(path: prefix + name, reason: "a git folder"))
                continue
            }
            try clone(name, path: prefix + name, from: source, to: target, walking: true, into: &tree)
        }
    }

    private static func names(in folder: Int32, path: String) throws -> [String] {
        let copy = dup(folder)
        guard copy >= 0, let stream = fdopendir(copy) else {
            if copy >= 0 { close(copy) }
            throw HostFileError.unreadable(path, String(cString: strerror(errno)))
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." {
                names.append(name)
            }
        }
        return names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    // One name of a folder: a file cloned, a link cloned as a link, a folder made and walked when `walking`, which a
    // list of names gives one by one instead; anything else left out.
    private static func clone(
        _ name: String, path: String, from source: Int32, to target: Int32, walking: Bool, into tree: inout ClonedTree
    ) throws {
        var status = stat()
        guard fstatat(source, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            // A tracked file the person deleted is not in the copy, as it is not in the folder.
            if errno == ENOENT { return }
            throw HostFileError.unreadable(path, String(cString: strerror(errno)))
        }
        switch status.st_mode & S_IFMT {
        case S_IFREG:
            let file = openat(source, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { throw HostFileError.unreadable(path, String(cString: strerror(errno))) }
            defer { close(file) }
            var opened = stat()
            guard fstat(file, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG, opened.st_ino == status.st_ino
            else { throw HostFileError.notPlain(path) }
            try copyFile(file, mode: opened.st_mode, to: target, as: name, path: path)
            let (size, digest) = try digest(of: name, in: target, path: path)
            // git reads the owner's execute bit alone.
            tree.entries.append(
                WorkspaceEntry(
                    path: path, kind: .file, executable: opened.st_mode & S_IXUSR != 0, size: size, sha256: digest))
        case S_IFLNK:
            let bytes = try linkTarget(name, in: source, path: path)
            // The manifest and the agent's stream are JSON, which holds UTF-8 only.
            guard let text = String(validating: bytes, as: UTF8.self) else {
                tree.leftOut.append(WorkspaceLeftOut(path: path, reason: "a link whose target is not UTF-8"))
                return
            }
            try copyLink(name, target: bytes, from: source, to: target, as: name, path: path)
            tree.entries.append(
                WorkspaceEntry(
                    path: path, kind: .link, size: UInt64(bytes.count),
                    sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), target: text))
        case S_IFDIR where walking:
            let (inner, copy) = try openFolderPair(name, from: source, to: target, as: name, path: path)
            defer {
                close(inner)
                close(copy)
            }
            try walk(inner, copy, prefix: path + "/", into: &tree)
        case S_IFDIR:
            // A submodule's folder, whose files the list names one by one.
            break
        default:
            tree.leftOut.append(WorkspaceLeftOut(path: path, reason: "a special file, such as a pipe or a socket"))
        }
    }

    // A clone, or a copy on another volume.
    private static func copyFile(_ file: Int32, mode: mode_t, to target: Int32, as name: String, path: String) throws {
        guard fclonefileat(file, target, name, 0) != 0 else { return }
        let copy = openat(target, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode & 0o777)
        guard copy >= 0 else { throw HostFileError.unwritable(path, String(cString: strerror(errno))) }
        defer { close(copy) }
        guard fcopyfile(file, copy, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_SECURITY)) == 0 else {
            throw HostFileError.unwritable(path, String(cString: strerror(errno)))
        }
    }

    private static func linkTarget(_ name: String, in folder: Int32, path: String) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlinkat(folder, name, &buffer, buffer.count - 1)
        guard count >= 0 else { throw HostFileError.unreadable(path, String(cString: strerror(errno))) }
        return Array(buffer.prefix(count))
    }

    // CLONE_NOFOLLOW clones the link itself; on another volume a link is made with the same bytes.
    private static func copyLink(
        _ name: String, target bytes: [UInt8], from source: Int32, to target: Int32, as copyName: String,
        path: String
    ) throws {
        guard clonefileat(source, name, target, copyName, UInt32(CLONE_NOFOLLOW | CLONE_NOFOLLOW_ANY)) != 0 else {
            return
        }
        let made = (bytes.map { CChar(bitPattern: $0) } + [0]).withUnsafeBufferPointer {
            symlinkat($0.baseAddress, target, copyName)
        }
        guard made == 0 else { throw HostFileError.unwritable(path, String(cString: strerror(errno))) }
    }

    // A folder opened without following a link, and its copy, made when it is not there yet.
    private static func openFolderPair(
        _ name: String, from source: Int32, to target: Int32, as copyName: String, path: String
    ) throws -> (Int32, Int32) {
        let inner = openat(source, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard inner >= 0 else { throw HostFileError.unreadable(path, String(cString: strerror(errno))) }
        let copy = try openMadeFolder(copyName, in: target, path: path)
        guard copy >= 0 else {
            close(inner)
            throw HostFileError.unwritable(path, String(cString: strerror(errno)))
        }
        return (inner, copy)
    }

    private static func openMadeFolder(_ name: String, in folder: Int32, path: String) throws -> Int32 {
        guard mkdirat(folder, name, 0o755) == 0 || errno == EEXIST else {
            throw HostFileError.unwritable(path, String(cString: strerror(errno)))
        }
        return openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    // The clone's size and SHA-256, read from the clone itself.
    private static func digest(of name: String, in folder: Int32, path: String) throws -> (UInt64, String) {
        let file = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw HostFileError.unreadable(path, String(cString: strerror(errno))) }
        defer { close(file) }
        var hash = SHA256()
        var size: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = Darwin.read(file, &buffer, buffer.count)
            guard count >= 0 else {
                if errno == EINTR { continue }
                throw HostFileError.unreadable(path, String(cString: strerror(errno)))
            }
            if count == 0 { break }
            hash.update(data: buffer[..<count])
            size += UInt64(count)
        }
        return (size, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    // Through descriptors both ways, as cloneTree; a folder is cloned whole, or copied item by item on another volume.
    public func cloneGitFolder(_ plan: GitFolderPlan, into folder: String) throws {
        try makeFolder(folder)
        let root = Darwin.open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw HostFileError.unwritable(folder, String(cString: strerror(errno))) }
        defer { close(root) }
        for item in plan.items {
            let names = item.name.split(separator: "/").map(String.init)
            let places = item.destination.split(separator: "/").map(String.init)
            guard let name = names.last, let place = places.last else { continue }
            let gitDir = Darwin.open(item.gitDir, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard gitDir >= 0 else { throw HostFileError.unreadable(item.gitDir, String(cString: strerror(errno))) }
            defer { close(gitDir) }
            let source = try Self.descend(names.dropLast(), from: gitDir, making: false, path: item.gitDir)
            defer { close(source) }
            let target = try Self.descend(places.dropLast(), from: root, making: true, path: folder)
            defer { close(target) }
            try Self.copyGitItem(name, from: source, to: target, as: place, path: item.gitDir + "/" + item.name)
        }
        for name in plan.folders {
            close(
                try Self.descend(
                    name.split(separator: "/").map(String.init)[...], from: root, making: true, path: folder))
        }
        for (name, data) in plan.files {
            let places = name.split(separator: "/").map(String.init)
            guard let place = places.last else { continue }
            let target = try Self.descend(places.dropLast(), from: root, making: true, path: folder)
            defer { close(target) }
            let file = openat(target, place, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard file >= 0 else { throw HostFileError.unwritable(name, String(cString: strerror(errno))) }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            do {
                try handle.write(contentsOf: data)
                try handle.close()
            } catch {
                throw HostFileError.unwritable(name, error.localizedDescription)
            }
        }
    }

    // A new descriptor of the folder `parts` lead to from `folder`, each opened from the one before.
    private static func descend(_ parts: ArraySlice<String>, from folder: Int32, making: Bool, path: String) throws
        -> Int32
    {
        var current = dup(folder)
        guard current >= 0 else { throw HostFileError.unreadable(path, String(cString: strerror(errno))) }
        for part in parts {
            let next: Int32
            do {
                next =
                    making
                    ? try openMadeFolder(part, in: current, path: path + "/" + part)
                    : openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            } catch {
                close(current)
                throw error
            }
            let failure = errno
            close(current)
            guard next >= 0 else {
                throw HostFileError.unreadable(path + "/" + part, String(cString: strerror(failure)))
            }
            current = next
        }
        return current
    }

    private static func copyGitItem(
        _ name: String, from source: Int32, to target: Int32, as copyName: String, path: String
    )
        throws
    {
        if clonefileat(source, name, target, copyName, UInt32(CLONE_NOFOLLOW | CLONE_NOFOLLOW_ANY)) == 0 { return }
        var status = stat()
        guard fstatat(source, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw HostFileError.unreadable(path, String(cString: strerror(errno)))
        }
        switch status.st_mode & S_IFMT {
        case S_IFREG:
            let file = openat(source, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { throw HostFileError.unreadable(path, String(cString: strerror(errno))) }
            defer { close(file) }
            try copyFile(file, mode: status.st_mode, to: target, as: copyName, path: path)
        case S_IFLNK:
            try copyLink(
                name, target: try linkTarget(name, in: source, path: path), from: source, to: target, as: copyName,
                path: path)
        case S_IFDIR:
            let (inner, copy) = try openFolderPair(name, from: source, to: target, as: copyName, path: path)
            defer {
                close(inner)
                close(copy)
            }
            for item in try names(in: inner, path: path) {
                try copyGitItem(item, from: inner, to: copy, as: item, path: path + "/" + item)
            }
        default:
            break
        }
    }

    public func read(_ path: String, limit: UInt64) throws -> [UInt8] {
        let file = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw HostFileError.unreadable(path, String(cString: strerror(errno))) }
        defer { close(file) }
        var status = stat()
        guard fstat(file, &status) == 0 else { throw HostFileError.unreadable(path, String(cString: strerror(errno))) }
        guard UInt64(status.st_size) <= limit else {
            throw HostFileError.unreadable(path, "it has \(status.st_size) bytes, more than \(limit)")
        }
        var bytes = [UInt8](repeating: 0, count: Int(status.st_size))
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeMutableBytes { buffer in
                guard let start = buffer.baseAddress else { return 0 }
                return Darwin.read(file, start + offset, buffer.count - offset)
            }
            guard count > 0 else {
                if count < 0, errno == EINTR { continue }
                throw HostFileError.unreadable(path, count == 0 ? "it ended early" : String(cString: strerror(errno)))
            }
            offset += count
        }
        return bytes
    }

    public func makeFolder(_ path: String) throws {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        } catch {
            throw HostFileError.unwritable(path, error.localizedDescription)
        }
    }

    public func status(of path: String) -> HostItemStatus? {
        var status = stat()
        guard lstat(path, &status) == 0 else { return nil }
        let kind: HostItemStatus.Kind =
            switch status.st_mode & S_IFMT {
            case S_IFREG: .file
            case S_IFDIR: .folder
            case S_IFLNK: .link
            default: .other
            }
        return HostItemStatus(
            kind: kind, size: UInt64(status.st_size), modifiedSeconds: Int64(status.st_mtimespec.tv_sec),
            modifiedNanoseconds: UInt32(status.st_mtimespec.tv_nsec))
    }
}

// The open folders of the name before, so that names of one folder share its descriptors; each is opened from its
// parent's descriptor and never through a link, and made in the copy.
private struct FolderPairs {
    private var open: [(name: String, source: Int32, target: Int32)] = []
    private let root: (source: Int32, target: Int32)
    private let rootPath: String

    init(source: Int32, target: Int32, root: String) {
        self.root = (source, target)
        rootPath = root
    }

    // Nil when a folder on the way is gone, as one the person deleted with the files the index still lists.
    mutating func open(_ parts: [String]) throws -> (Int32, Int32)? {
        var common = 0
        while common < open.count, common < parts.count, open[common].name == parts[common] {
            common += 1
        }
        while open.count > common {
            let last = open.removeLast()
            close(last.source)
            close(last.target)
        }
        for part in parts.dropFirst(common) {
            let parent = open.last.map { ($0.source, $0.target) } ?? root
            let path = rootPath + "/" + parts.prefix(open.count + 1).joined(separator: "/")
            let source = openat(parent.0, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard source >= 0 else {
                if errno == ENOENT { return nil }
                // A link in a folder's place, or a file, since the list was made.
                throw ServiceError.workspaceRefused(
                    "\(path) is no longer a folder of the workspace: \(String(cString: strerror(errno))).")
            }
            guard mkdirat(parent.1, part, 0o755) == 0 || errno == EEXIST else {
                close(source)
                throw HostFileError.unwritable(path, String(cString: strerror(errno)))
            }
            let target = openat(parent.1, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard target >= 0 else {
                close(source)
                throw HostFileError.unwritable(path, String(cString: strerror(errno)))
            }
            open.append((part, source, target))
        }
        return open.last.map { ($0.source, $0.target) } ?? root
    }

    mutating func closeAll() {
        for folder in open {
            close(folder.source)
            close(folder.target)
        }
        open = []
    }
}
