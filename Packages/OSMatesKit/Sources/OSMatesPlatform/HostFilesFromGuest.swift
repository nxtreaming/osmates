import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// ADR-0129: staged in the volume's item replacement folder, checked, quarantined, then renamed in.
extension HostFiles {
    // Without these bsdtar restores AppleDouble attributes, a guest's own quarantine among them.
    static let unpackingFromGuest = ["-x", "-f", "-", "--no-mac-metadata", "--no-xattrs", "--no-acls", "--no-fflags"]

    public func extractFromGuest(into folder: String, _ unpacking: GuestUnpacking) throws -> any HostByteSink {
        let destination = try GuestDestination(folder)
        let staging: GuestStaging
        switch try destination.kind() {
        case nil:
            staging = try GuestStaging.make(
                for: destination.path, on: destination.parent, at: destination.parentPath, volumes)
        case .folder:
            // The items move into the folder, which may be a volume's root.
            let target = try GuestUnpacker.openTarget(
                destination.name, in: destination.parent.descriptor, path: destination.path)
            staging = try GuestStaging.make(for: destination.path, on: target, at: destination.path, volumes)
        case .link: throw HostFileError.unwritable(folder, Self.reason(ELOOP))
        case .file, .other: throw HostFileError.unwritable(folder, Self.reason(ENOTDIR))
        }
        let process: TarProcess
        do {
            guard
                mkdirat(
                    staging.folder.descriptor, GuestStaging.unpacked, S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH)
                    == 0
            else { throw HostFileError.unwritable(staging.path, Self.reason(errno)) }
            let unpacked = try staging.open(GuestStaging.unpacked, path: staging.path)
            process = TarProcess(arguments: Self.unpackingFromGuest, in: unpacked, writesOutput: false)
            try process.start()
        } catch {
            staging.discard()
            throw error
        }
        let quarantine = quarantine
        return GuestCopySink(handle: process.input, process: process, staging: staging) {
            var unpacker = GuestUnpacker(
                staging: staging, destination: destination, unpacking: unpacking, quarantine: quarantine)
            try unpacker.run()
        }
    }

    public func createFileFromGuest(_ path: String) throws -> any HostByteSink {
        let destination = try GuestDestination(path)
        try destination.refuseFolder()
        let staging = try GuestStaging.make(
            for: destination.path, on: destination.parent, at: destination.parentPath, volumes)
        let descriptor = openat(
            staging.folder.descriptor, destination.name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard descriptor >= 0 else {
            let failure = errno
            staging.discard()
            throw HostFileError.unwritable(path, Self.reason(failure))
        }
        let quarantine = quarantine
        return GuestCopySink(
            handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), process: nil, staging: staging
        ) {
            try staging.checkStopped()
            _ = try quarantine.start(
                at: URL(filePath: staging.path).appending(path: destination.name), for: destination.path)
            try staging.checkStopped()
            try destination.refuseFolder()
            try GuestUnpacker.rename(
                staging.folder.descriptor, destination.name, to: destination.parent.descriptor, exclusive: false,
                path: destination.path)
        }
    }
}

struct GuestDestination: Sendable {
    let parent: FolderDescriptor
    let parentPath: String
    let name: String
    let path: String

    init(_ path: String) throws {
        let url = URL(filePath: path)
        name = url.lastPathComponent
        guard !["", ".", "..", "/"].contains(name) else {
            throw HostFileError.unwritable(path, "it names no file or folder")
        }
        parentPath = url.deletingLastPathComponent().path
        parent = try HostFiles.openFolder(parentPath, creating: true)
        self.path = path
    }

    func kind() throws -> GuestItemKind? {
        var status = stat()
        guard fstatat(parent.descriptor, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
            guard errno == ENOENT else { throw HostFileError.unwritable(path, HostFiles.reason(errno)) }
            return nil
        }
        return GuestItemKind(status.st_mode)
    }

    // A file from a guest replaces a file, or a link to one, but no folder.
    func refuseFolder() throws {
        switch try kind() {
        case .folder:
            throw HostFileError.unwritable(path, "a folder is where the file goes")
        case .link:
            var status = stat()
            if fstatat(parent.descriptor, name, &status, 0) == 0, GuestItemKind(status.st_mode) == .folder {
                throw HostFileError.unwritable(path, "a link to a folder is where the file goes")
            }
        default:
            break
        }
    }
}

enum GuestItemKind: Equatable {
    case file, folder, link, other

    init(_ mode: mode_t) {
        switch mode & S_IFMT {
        case S_IFREG: self = .file
        case S_IFDIR: self = .folder
        case S_IFLNK: self = .link
        default: self = .other
        }
    }
}

// What a copy from a guest asks of the volume it goes to (ADR-0129 points 5 and 11).
struct GuestCopyVolumes: Sendable {
    static let system = GuestCopyVolumes(
        itemReplacementFolder: { url in
            try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        },
        keepsExtendedAttributes: keepsExtendedAttributes)

    let itemReplacementFolder: @Sendable (_ appropriateFor: URL) throws -> URL
    let keepsExtendedAttributes: @Sendable (_ folder: Int32) -> Bool

    // Without VOL_CAP_INT_EXTENDED_ATTR, set in `valid` too, a volume keeps attributes in `._` files that tar would
    // unpack as the guest's. getattrlist(2) packs the length, then the capabilities.
    static func keepsExtendedAttributes(_ descriptor: Int32) -> Bool {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        let offset = MemoryLayout<UInt32>.size
        let size = offset + MemoryLayout<vol_capabilities_attr_t>.size
        return withUnsafeTemporaryAllocation(byteCount: size, alignment: 8) { buffer in
            guard let start = buffer.baseAddress, fgetattrlist(descriptor, &request, start, size, 0) == 0 else {
                return false
            }
            let volume = start.loadUnaligned(fromByteOffset: offset, as: vol_capabilities_attr_t.self)
            let interfaces = { (set: vol_capabilities_set_t) in
                withUnsafeBytes(of: set) {
                    $0.load(
                        fromByteOffset: Int(VOL_CAPABILITIES_INTERFACES) * MemoryLayout<UInt32>.size, as: UInt32.self)
                }
            }
            return interfaces(volume.capabilities) & interfaces(volume.valid) & UInt32(VOL_CAP_INT_EXTENDED_ATTR) != 0
        }
    }
}

final class GuestStaging: Sendable {
    static let unpacked = "unpacked"

    let folder: FolderDescriptor
    let path: String
    let device: dev_t
    private let stopped = Atomic(false)
    private let discarded = Mutex(false)

    private init(folder: FolderDescriptor, path: String, device: dev_t) {
        self.folder = folder
        self.path = path
        self.device = device
    }

    // Not a folder beside the destination: a guest reaches that one when the destination is in a share.
    static func make(
        for destination: String, on volume: FolderDescriptor, at volumePath: String, _ volumes: GuestCopyVolumes
    ) throws -> GuestStaging {
        guard volumes.keepsExtendedAttributes(volume.descriptor) else {
            throw HostFileError.unwritable(
                destination,
                "its volume keeps no extended attributes of its own, so files from a guest cannot be quarantined "
                    + "there; copy them to a folder on this Mac's disk")
        }
        let refusal = HostFileError.unwritable(
            destination,
            "its volume gives no folder for a copy in progress, so files from a guest cannot be quarantined there; "
                + "copy them to a folder on this Mac's disk")
        let made: URL
        do {
            made = try volumes.itemReplacementFolder(URL(filePath: volumePath, directoryHint: .isDirectory))
        } catch {
            throw refusal
        }
        // The system gives the startup disk's through /var, a link.
        guard let resolved = realpath(made.path(percentEncoded: false), nil) else {
            try? FileManager.default.removeItem(at: made)
            throw refusal
        }
        let path = String(cString: resolved)
        free(resolved)
        let opened: FolderDescriptor
        do {
            opened = try HostFiles.openFolder(path, creating: false)
        } catch {
            try? FileManager.default.removeItem(at: made)
            throw refusal
        }
        var ours = stat()
        var theirs = stat()
        let measured = fstat(opened.descriptor, &ours) == 0 && fstat(volume.descriptor, &theirs) == 0
        let staging = GuestStaging(folder: opened, path: path, device: ours.st_dev)
        guard measured, ours.st_dev == theirs.st_dev else {
            staging.discard()
            throw refusal
        }
        return staging
    }

    func stop() {
        stopped.store(true, ordering: .relaxed)
    }

    func checkStopped() throws {
        if stopped.load(ordering: .relaxed) { throw CancellationError() }
    }

    func open(_ name: String, path: String) throws -> FolderDescriptor {
        let descriptor = openat(folder.descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw HostFileError.unwritable(path, HostFiles.reason(errno)) }
        return FolderDescriptor(descriptor)
    }

    func discard() {
        let first = discarded.withLock { done in
            defer { done = true }
            return !done
        }
        guard first else { return }
        Self.empty(folder.descriptor)
        rmdir(path)
    }

    // bsdtar nests folders past PATH_MAX: one descriptor goes down, making each folder writable, and back up through
    // "..", which must be the folder it came down from, as fts(3) checks.
    private static func empty(_ root: Int32) {
        var current = openat(root, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard current >= 0 else { return }
        var left = (try? GuestUnpacker.names(in: current, path: "")) ?? []
        var above: [(name: String, device: dev_t, inode: ino_t, left: [String])] = []
        while true {
            if let name = left.popLast() {
                var status = stat()
                guard fstatat(current, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                guard GuestItemKind(status.st_mode) == .folder else {
                    unlinkat(current, name, 0)
                    continue
                }
                if status.st_mode & S_IRWXU != S_IRWXU {
                    fchmodat(current, name, (status.st_mode & 0o7777) | S_IRWXU, AT_SYMLINK_NOFOLLOW)
                }
                var here = stat()
                let inner = openat(current, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard inner >= 0, fstat(current, &here) == 0 else {
                    if inner >= 0 { close(inner) }
                    continue
                }
                above.append((name, here.st_dev, here.st_ino, left))
                close(current)
                current = inner
                left = (try? GuestUnpacker.names(in: current, path: "")) ?? []
                continue
            }
            guard let level = above.popLast() else { break }
            let parent = openat(current, "..", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            close(current)
            var status = stat()
            guard parent >= 0, fstat(parent, &status) == 0, status.st_dev == level.device,
                status.st_ino == level.inode
            else {
                if parent >= 0 { close(parent) }
                return
            }
            current = parent
            unlinkat(current, level.name, AT_REMOVEDIR)
            left = level.left
        }
        close(current)
    }
}

// `end` is past a folder's last descendant in the walk; `mode` is tar's, before the walk made it u+rwx.
struct StagedItem {
    let path: String
    let name: String
    let parent: String
    let kind: GuestItemKind
    let mode: mode_t
    let links: nlink_t
    let inode: ino_t
    var end = 0

    var wasOpened: Bool { kind == .folder && mode & S_IRWXU != S_IRWXU }
}

// Keeps only the last folder open: the walk's order groups each folder's items, so depth costs no descriptors.
struct OpenFolders {
    let root: Int32
    let path: String
    private var last: (relative: String, folder: FolderDescriptor)?

    init(root: Int32, path: String) {
        self.root = root
        self.path = path
    }

    mutating func open(_ relative: String) throws -> Int32 {
        guard !relative.isEmpty else { return root }
        if let last, last.relative == relative { return last.folder.descriptor }
        let descriptor = openat(root, relative, O_EXEC | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw HostFileError.unwritable(path + "/" + relative, HostFiles.reason(errno)) }
        last = (relative, FolderDescriptor(descriptor))
        return descriptor
    }
}

// Loops, not recursion, so a copy's depth costs no stack (ADR-0129 points 7 to 9).
struct GuestUnpacker {
    struct Placement {
        let index: Int
        let replaces: Bool
    }

    let staging: GuestStaging
    let destination: GuestDestination
    let unpacking: GuestUnpacking
    let quarantine: GuestFileQuarantine
    private var counted = 0

    init(
        staging: GuestStaging, destination: GuestDestination, unpacking: GuestUnpacking,
        quarantine: GuestFileQuarantine
    ) {
        self.staging = staging
        self.destination = destination
        self.unpacking = unpacking
        self.quarantine = quarantine
    }

    mutating func run() throws {
        try staging.checkStopped()
        // A stream's "./" may give the folder tar unpacks in a mode of the guest's, and it moves only while writable.
        var status = stat()
        let held = staging.folder.descriptor
        guard fstatat(held, GuestStaging.unpacked, &status, AT_SYMLINK_NOFOLLOW) == 0,
            status.st_mode & S_IRWXU == S_IRWXU
                || fchmodat(held, GuestStaging.unpacked, (status.st_mode & 0o7777) | S_IRWXU, AT_SYMLINK_NOFOLLOW) == 0
        else { throw HostFileError.unwritable(staging.path, HostFiles.reason(errno)) }
        let unpacked = try staging.open(GuestStaging.unpacked, path: staging.path)
        let root = staging.path + "/" + GuestStaging.unpacked
        let items = try walk(unpacked.descriptor, under: root)
        if case .items(let names) = unpacking {
            try Self.check(names, against: items, in: unpacked.descriptor)
        }
        let rootURL = URL(filePath: root, directoryHint: .isDirectory)
        switch try destination.kind() {
        case nil:
            try staging.checkStopped()
            let marked = try quarantine.start(at: rootURL, for: destination.path)
            try mark(items[...], under: rootURL, with: marked)
            try staging.checkStopped()
            try Self.restoreModes(of: items[...], in: unpacked.descriptor, path: destination.path)
            try Self.rename(
                staging.folder.descriptor, GuestStaging.unpacked, to: destination.parent.descriptor,
                as: destination.name, exclusive: true, path: destination.path)
        case .folder:
            let folder = try Self.openTarget(
                destination.name, in: destination.parent.descriptor, path: destination.path)
            let placements = try plan(items, into: folder.descriptor, path: destination.path)
            try staging.checkStopped()
            let marked = try quarantine.start(at: rootURL, for: destination.path)
            for placement in placements {
                try mark(items[placement.index..<items[placement.index].end], under: rootURL, with: marked)
            }
            try staging.checkStopped()
            try Self.move(
                placements, of: items, from: unpacked.descriptor, to: folder.descriptor, path: destination.path)
        case .link:
            throw HostFileError.unwritable(destination.path, HostFiles.reason(ELOOP))
        case .file, .other:
            throw HostFileError.unwritable(destination.path, HostFiles.reason(ENOTDIR))
        }
    }

    private mutating func tick() throws {
        counted += 1
        if counted % 256 == 0 { try staging.checkStopped() }
    }

    // MARK: - Walk

    // The quarantine goes on by path, so a staged path past PATH_MAX refuses the copy.
    private mutating func walk(_ unpacked: Int32, under root: String) throws -> [StagedItem] {
        let longest = Int(PATH_MAX) - 2 - root.utf8.count
        var items: [StagedItem] = []
        let top = try list(unpacked, parent: "", longest: longest)
        var pending = [Array(top.reversed())]
        var folders: [Int] = []
        while !pending.isEmpty {
            guard var item = pending[pending.count - 1].popLast() else {
                pending.removeLast()
                if let folder = folders.popLast() {
                    items[folder].end = items.count
                }
                continue
            }
            item.end = items.count + 1
            items.append(item)
            guard item.kind == .folder else { continue }
            folders.append(items.count - 1)
            let folder = openat(unpacked, item.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard folder >= 0 else { throw HostFileError.unreadable(item.path, HostFiles.reason(errno)) }
            defer { close(folder) }
            let inside = try list(folder, parent: item.path, longest: longest)
            pending.append(Array(inside.reversed()))
        }
        return items
    }

    // Every folder becomes u+rwx so that it can be read, emptied and moved; its own mode comes back after the move.
    private mutating func list(_ folder: Int32, parent: String, longest: Int) throws -> [StagedItem] {
        var items: [StagedItem] = []
        for name in try Self.names(in: folder, path: parent) {
            try tick()
            let path = parent.isEmpty ? name : parent + "/" + name
            guard path.utf8.count <= longest else {
                throw HostFileError.unwritable(
                    destination.path,
                    "the copy holds an item whose path is longer than the \(PATH_MAX) bytes a path can have")
            }
            var status = stat()
            guard fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw HostFileError.unreadable(path, HostFiles.reason(errno))
            }
            let item = StagedItem(
                path: path, name: name, parent: parent, kind: GuestItemKind(status.st_mode),
                mode: status.st_mode & 0o7777, links: status.st_nlink, inode: status.st_ino)
            if item.wasOpened {
                guard fchmodat(folder, name, item.mode | S_IRWXU, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw HostFileError.unreadable(path, HostFiles.reason(errno))
                }
            }
            items.append(item)
        }
        return items
    }

    static func names(in folder: Int32, path: String) throws -> [String] {
        let listing = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listing >= 0, let stream = fdopendir(listing) else {
            if listing >= 0 { close(listing) }
            throw HostFileError.unreadable(path, HostFiles.reason(errno))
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

    // Names are looked up so the volume's own case rules decide what the guest listed.
    static func check(_ names: [String], against items: [StagedItem], in folder: Int32) throws {
        var listed: Set<ino_t> = []
        for name in names {
            var status = stat()
            guard !["", ".", ".."].contains(name), !name.contains("/"), !name.contains("\0"),
                fstatat(folder, name, &status, AT_SYMLINK_NOFOLLOW) == 0
            else { throw refusal(name) }
            listed.insert(status.st_ino)
        }
        for item in items {
            guard !item.parent.isEmpty || listed.contains(item.inode) else { throw refusal(item.name) }
            switch item.kind {
            case .file where item.links == 1, .folder: break
            default: throw refusal(item.path)
            }
        }
    }

    private static func refusal(_ name: String) -> ServiceError {
        .guestRequestFailed(
            "The guest sent what it did not list, or what is not only files and folders: \(GuestText.quoted(name))")
    }

    // MARK: - Plan

    // Every conflict refuses the copy before anything moves; a folder the copy meets is merged into.
    private mutating func plan(_ items: [StagedItem], into folder: Int32, path: String) throws -> [Placement] {
        try Self.checkMerge(folder, path: path, device: staging.device)
        var targets = OpenFolders(root: folder, path: path)
        var placements: [Placement] = []
        var index = 0
        while index < items.count {
            try tick()
            let item = items[index]
            let target = path + "/" + item.path
            let parent = try targets.open(item.parent)
            var status = stat()
            guard fstatat(parent, item.name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                guard errno == ENOENT else { throw HostFileError.unwritable(target, HostFiles.reason(errno)) }
                placements.append(Placement(index: index, replaces: false))
                index = item.end
                continue
            }
            if case .items = unpacking {
                throw HostFileError.unwritable(
                    target,
                    "it is there already, and a copy from a guest replaces nothing; move it or choose another folder")
            }
            switch (item.kind, GuestItemKind(status.st_mode)) {
            case (.folder, .folder):
                let inner = try Self.openTarget(item.name, in: parent, path: target)
                try Self.checkMerge(inner.descriptor, path: target, device: staging.device)
                index += 1
            case (.folder, _):
                throw HostFileError.unwritable(target, "the copy has a folder where this is not one")
            case (_, .folder):
                throw HostFileError.unwritable(target, "the copy has a file or a link where this is a folder")
            case (_, .file), (_, .link):
                placements.append(Placement(index: index, replaces: true))
                index = item.end
            case (_, .other):
                throw HostFileError.unwritable(target, "the copy has a file or a link where this is a special file")
            }
        }
        return placements
    }

    // A folder the copy adds to: on the staging folder's volume, as a rename cannot leave its volume, and writable.
    static func checkMerge(_ folder: Int32, path: String, device: dev_t) throws {
        var status = stat()
        guard fstat(folder, &status) == 0 else { throw HostFileError.unwritable(path, HostFiles.reason(errno)) }
        guard status.st_dev == device else {
            throw HostFileError.unwritable(
                path,
                "it is on another volume, so files from a guest cannot be quarantined and moved into it; copy them to "
                    + "a folder on this Mac's disk")
        }
        guard faccessat(folder, ".", W_OK | X_OK, AT_EACCESS) == 0 else {
            throw HostFileError.unwritable(path, "the copy adds to this folder, which is not writable")
        }
    }

    static func openTarget(_ name: String, in folder: Int32, path: String) throws -> FolderDescriptor {
        let descriptor = openat(folder, name, O_EXEC | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw HostFileError.unwritable(path, HostFiles.reason(errno)) }
        return FolderDescriptor(descriptor)
    }

    // MARK: - Mark

    // Links and other kinds are left alone: Gatekeeper judges what a link names.
    private mutating func mark(
        _ items: ArraySlice<StagedItem>, under root: URL, with mark: GuestFileQuarantine.Mark
    ) throws {
        for item in items where item.kind == .file || item.kind == .folder {
            try tick()
            try mark.apply(
                to: root.appending(path: item.path, directoryHint: item.kind == .folder ? .isDirectory : .notDirectory))
        }
    }

    // MARK: - Move

    // Renames, once begun, finish; one that fails leaves what moved and names its path.
    private static func move(
        _ placements: [Placement], of items: [StagedItem], from unpacked: Int32, to folder: Int32, path: String
    ) throws {
        var sources = OpenFolders(root: unpacked, path: path)
        var targets = OpenFolders(root: folder, path: path)
        for placement in placements {
            let item = items[placement.index]
            let inside = path + "/" + item.path
            if placement.replaces {
                try rename(
                    try sources.open(item.parent), item.name, to: try targets.open(item.parent), exclusive: false,
                    path: inside)
                continue
            }
            try restoreModes(of: items[placement.index + 1..<item.end], in: unpacked, path: path)
            let target = try targets.open(item.parent)
            try rename(try sources.open(item.parent), item.name, to: target, exclusive: true, path: inside)
            if item.wasOpened {
                try restoreMode(of: item, in: target, path: inside)
            }
        }
    }

    // Deepest first, while the folders that hold each are still u+rwx.
    static func restoreModes(of items: ArraySlice<StagedItem>, in unpacked: Int32, path: String) throws {
        var folders = OpenFolders(root: unpacked, path: path)
        for item in items.reversed() where item.wasOpened {
            try restoreMode(of: item, in: try folders.open(item.parent), path: path + "/" + item.path)
        }
    }

    private static func restoreMode(of item: StagedItem, in folder: Int32, path: String) throws {
        guard fchmodat(folder, item.name, item.mode, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw HostFileError.unwritable(path, HostFiles.reason(errno))
        }
    }

    // RENAME_EXCL where the volume has it; where it lacks it, a look first.
    static func rename(
        _ source: Int32, _ name: String, to target: Int32, as newName: String? = nil, exclusive: Bool, path: String
    ) throws {
        let newName = newName ?? name
        guard renameatx_np(source, name, target, newName, exclusive ? UInt32(RENAME_EXCL) : 0) != 0 else { return }
        var failure = errno
        if exclusive, failure == ENOTSUP {
            var status = stat()
            if fstatat(target, newName, &status, AT_SYMLINK_NOFOLLOW) == 0 {
                failure = EEXIST
            } else if errno != ENOENT {
                failure = errno
            } else if renameat(source, name, target, newName) == 0 {
                return
            } else {
                failure = errno
            }
        }
        throw HostFileError.unwritable(
            path, failure == EEXIST ? "something took its name while the copy was made" : HostFiles.reason(failure))
    }
}

final class GuestCopySink: HostByteSink {
    private let handle: FileHandle
    private let process: TarProcess?
    private let staging: GuestStaging
    private let place: @Sendable () throws -> Void
    private let io = BlockingIO()
    private let hasher = SHA256Stream()

    init(
        handle: FileHandle, process: TarProcess?, staging: GuestStaging, place: @escaping @Sendable () throws -> Void
    ) {
        self.handle = handle
        self.process = process
        self.staging = staging
        self.place = place
    }

    // For tests.
    var stagingPath: String { staging.path }
    var tarHasExited: Bool { process?.hasExited ?? true }

    func write(_ data: Data) async throws {
        hasher.update(data)
        do {
            try await io.run { [handle] in try handle.write(contentsOf: data) }
        } catch {
            guard let process else { throw error }
            // tar stopped reading: its failure says why, and after a clean end the rest goes unread.
            try await process.waitForSuccess()
        }
    }

    func finish() async throws -> String {
        do {
            try handle.close()
            try await process?.waitForSuccess()
        } catch {
            await discard()
            throw error
        }
        try await withTaskCancellationHandler {
            try await io.run { [staging, place] in
                defer { staging.discard() }
                try place()
            }
        } onCancel: { [staging] in
            staging.stop()
        }
        return hasher.hex
    }

    func cancel() async {
        try? handle.close()
        staging.stop()
        if let process {
            process.terminate()
            try? await process.waitForSuccess()
        }
        await discard()
    }

    private func discard() async {
        _ = try? await io.run { [staging] in staging.discard() }
    }
}
