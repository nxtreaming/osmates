import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The Mac's files for transfers (ADR-0032): plain files through file handles, folders as tar streams of the system's
// bsdtar. Both directions leave the AppleDouble files and extended attributes out (ADR-0129).
public struct HostFiles: HostFileSystem {
    static let tar = URL(filePath: "/usr/bin/tar")
    // By default bsdtar reads a file's holes and writes GNU's pax sparse format, which the Windows agent does not read.
    static let packingForGuest = ["-c", "-f", "-", "--no-mac-metadata", "--no-xattrs", "--no-read-sparse"]

    let quarantine: GuestFileQuarantine
    let volumes: GuestCopyVolumes

    public init() {
        self.init(quarantine: .system)
    }

    init(quarantine: GuestFileQuarantine = .system, volumes: GuestCopyVolumes = .system) {
        self.quarantine = quarantine
        self.volumes = volumes
    }

    public func item(at path: String) throws -> HostItem? {
        let url = URL(filePath: path)
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let mode = (attributes[.posixPermissions] as? NSNumber).map { UInt16(truncating: $0) & 0o7777 }
        guard values.isDirectory == true else {
            return HostItem(kind: .file, size: UInt64(values.fileSize ?? 0), mode: mode)
        }
        var size: UInt64 = 0
        var count = 1
        let contents = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        while let item = contents?.nextObject() as? URL {
            size += UInt64((try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            count += 1
        }
        return HostItem(kind: .folder, size: size, mode: mode, count: count)
    }

    // A path with a link on the way is refused, as a guest may have put one in a shared folder (ADR-0077 point 6).
    public func openFile(_ path: String) throws -> any HostByteSource {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { throw HostFileError.unreadable(path, Self.reason(errno)) }
        return FileSource(handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), process: nil)
    }

    // Entries are named after `name`, whatever the folder's own name; the targets of symbolic links stay as they are.
    // tar starts in the folder's parent, opened without following a link.
    public func archive(_ folder: String, as name: String) throws -> any HostByteSource {
        let url = URL(filePath: folder)
        let original = url.lastPathComponent
        try Self.refuseDelimiter(in: [original, name], of: folder)
        let rename = "\u{1}^\\./\(Self.literal(original))\u{1}\(Self.replacement(name))\u{1}S"
        let parent = try Self.openFolder(url.deletingLastPathComponent().path, creating: false)
        let process = TarProcess(
            arguments: Self.packingForGuest + ["-s", rename, Self.operand(original)], in: parent, writesOutput: true)
        try process.start()
        return FileSource(handle: process.output, process: process)
    }

    // A substitution puts every entry under `folder`, and leaves the targets of symbolic links as they are.
    public func archive(items: [String], under folder: String) throws -> any HostByteSource {
        try Self.refuseDelimiter(in: [folder], of: folder)
        var arguments = Self.packingForGuest + ["-s", "\u{1}^\\./\u{1}\(Self.replacement(folder))/\u{1}S"]
        var parent: String?
        for item in items {
            let url = URL(filePath: item)
            let folder = url.deletingLastPathComponent().path
            if folder != parent {
                arguments += ["-C", folder]
                parent = folder
            }
            arguments.append(Self.operand(url.lastPathComponent))
        }
        let process = TarProcess(arguments: arguments, in: nil, writesOutput: true)
        try process.start()
        return FileSource(handle: process.output, process: process)
    }

    // bsdtar reads a name that starts with - as an option, @ as an archive to copy in, and -C anywhere as a folder to
    // change to, even after --; the substitutions take the ./ off again.
    static func operand(_ name: String) -> String {
        "./" + name
    }

    // The substitutions' delimiter, which bsdtar lets nothing escape.
    static func refuseDelimiter(in names: [String], of path: String) throws {
        guard !names.contains(where: { $0.contains("\u{1}") }) else {
            throw HostFileError.unreadable(path, "a name holds the control character U+0001")
        }
    }

    // bsdtar's patterns are POSIX basic expressions, where \( and \{ group and repeat.
    static func literal(_ text: String) -> String {
        var pattern = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if "\\.[*^$".unicodeScalars.contains(scalar) {
                pattern.append("\\")
            }
            pattern.append(scalar)
        }
        return String(pattern)
    }

    // In bsdtar's replacement, ~ is the match and a backslash escapes; & is itself, unlike in sed.
    static func replacement(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "~", with: "\\~")
    }

    // The folder's names ignoring case, as SharePaths reads them. Below it, a name the guest gave in another case is
    // found on a volume that ignores case, and given as the folder holds it.
    public func plainPath(_ path: String, inside folder: String) -> String? {
        guard let base = SharedFolder.components(of: folder), let target = SharedFolder.components(of: path),
            target.count >= base.count,
            target.prefix(base.count).map({ $0.lowercased() }) == base.map({ $0.lowercased() })
        else { return nil }
        var current = URL(filePath: folder)
        for (index, component) in target.dropFirst(base.count).enumerated() {
            guard let entry = Self.entry(current.appending(path: component).path(percentEncoded: false)) else {
                return nil
            }
            let isLast = index == target.count - base.count - 1
            guard entry.type == VDIR.rawValue || (isLast && entry.type == VREG.rawValue) else { return nil }
            current = current.appending(path: entry.name)
        }
        return current.path(percentEncoded: false)
    }

    // An item's type and its name as its folder holds it; a link itself, not what it names.
    private static func entry(_ path: String) -> (type: fsobj_type_t, name: String)? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(bitPattern: ATTR_CMN_NAME | ATTR_CMN_OBJTYPE)
        // getattrlist(2) packs the length, the name's reference and the type, then the name: NAME_MAX letters of up
        // to three bytes and a NUL.
        let referenceOffset = MemoryLayout<UInt32>.size
        let typeOffset = referenceOffset + MemoryLayout<attrreference_t>.size
        let size = typeOffset + MemoryLayout<fsobj_type_t>.size + Int(NAME_MAX) * 3 + 1
        return withUnsafeTemporaryAllocation(byteCount: size, alignment: 8) { buffer in
            guard let start = buffer.baseAddress,
                getattrlist(path, &request, start, size, UInt32(FSOPT_NOFOLLOW)) == 0
            else { return nil }
            let name = start.loadUnaligned(fromByteOffset: referenceOffset, as: attrreference_t.self)
            let offset = referenceOffset + Int(name.attr_dataoffset)
            guard name.attr_length > 1, offset >= typeOffset, offset + Int(name.attr_length) <= size else { return nil }
            let bytes = UnsafeRawBufferPointer(start: start.advanced(by: offset), count: Int(name.attr_length) - 1)
            let type = start.loadUnaligned(fromByteOffset: typeOffset, as: fsobj_type_t.self)
            return (type, String(decoding: bytes, as: UTF8.self))
        }
    }

    public func contents(of folder: String) throws -> [String] {
        guard FileManager.default.fileExists(atPath: folder) else { return [] }
        do {
            return try FileManager.default.contentsOfDirectory(atPath: folder)
        } catch {
            throw HostFileError.unreadable(folder, error.localizedDescription)
        }
    }

    public func remove(_ path: String) throws {
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            throw HostFileError.unwritable(path, error.localizedDescription)
        }
    }

    public func move(_ path: String, to destination: String) throws {
        do {
            try FileManager.default.moveItem(atPath: path, toPath: destination)
        } catch {
            throw HostFileError.unwritable(destination, error.localizedDescription)
        }
    }

    // Every step is taken in the folder opened along the path, so a link put on the way meanwhile is refused, not
    // followed (ADR-0077 point 6).
    public func createFile(_ path: String) throws -> any HostByteSink {
        let destination = URL(filePath: path)
        let name = destination.lastPathComponent
        guard !["", ".", "..", "/"].contains(name) else { throw HostFileError.unwritable(path, "it names no file") }
        let folder = try Self.openFolder(destination.deletingLastPathComponent().path, creating: true)
        let partial = ".\(name).partial"
        let descriptor = openat(
            folder.descriptor, partial, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC,
            S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard descriptor >= 0 else { throw HostFileError.unwritable(path, Self.reason(errno)) }
        return FileSink(
            handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true),
            placing: PartialFile(folder: folder, partial: partial, name: name, path: path))
    }
}

extension HostFiles {
    // The deepest item of the path that exists, resolved with realpath(3), and the names after it, none of which may
    // be `.`, `..` or empty: a new file's folder is decided by what exists (ADR-0077 point 6).
    public func resolve(_ path: String) throws -> ResolvedHostPath {
        var expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { throw HostFileError.unreadable(path, "the path is not absolute") }
        if expanded.count > 1, expanded.hasSuffix("/") {
            expanded.removeLast()
        }
        var names = expanded.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        var missing: [String] = []
        while !names.isEmpty, !FileManager.default.fileExists(atPath: "/" + names.joined(separator: "/")) {
            missing.insert(names.removeLast(), at: 0)
        }
        guard !missing.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw HostFileError.unreadable(path, "a folder that does not exist yet is named ., .. or nothing")
        }
        let existing = "/" + names.joined(separator: "/")
        guard let resolved = realpath(existing, nil) else {
            throw HostFileError.unreadable(existing, String(cString: strerror(errno)))
        }
        defer { free(resolved) }
        return ResolvedHostPath(existing: String(cString: resolved), missing: missing)
    }

    public func contains(_ folder: String, _ item: String) -> Bool {
        var relationship = FileManager.URLRelationship.other
        do {
            try FileManager.default.getRelationship(
                &relationship, ofDirectoryAt: URL(filePath: folder, directoryHint: .isDirectory),
                toItemAt: URL(filePath: item))
        } catch {
            return false
        }
        return relationship == .same || relationship == .contains
    }

    public func volumePath(_ path: String) -> String {
        var names = path.split(separator: "/").map(String.init)
        var rest: [String] = []
        while true {
            let descriptor = open("/" + names.joined(separator: "/"), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if descriptor >= 0 {
                defer { close(descriptor) }
                var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                guard fcntl(descriptor, F_GETPATH_NOFIRMLINK, &buffer) == 0 else { return path }
                let folder = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
                return rest.reduce(folder) { ($0.hasSuffix("/") ? $0 : $0 + "/") + $1 }
            }
            guard let last = names.popLast() else { return path }
            rest.insert(last, at: 0)
        }
    }

    public func path(of file: HandedFile) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(file.handle.fileDescriptor, F_GETPATH, &buffer) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    // A folder opened from / one name at a time, none of them a link, making the missing ones: the path has to be
    // resolved, as osmatesd resolves an agent's and the command line the person's. What a write does next happens in
    // this folder, which a link put in place of one of the names cannot move.
    static func openFolder(_ path: String, creating: Bool) throws -> FolderDescriptor {
        guard path.hasPrefix("/") else { throw HostFileError.unwritable(path, "the path is not absolute") }
        let flags = O_EXEC | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var current = open("/", flags)
        guard current >= 0 else { throw HostFileError.unwritable(path, reason(errno)) }
        for name in path.split(separator: "/").map(String.init) {
            guard name != ".", name != ".." else {
                close(current)
                throw HostFileError.unwritable(path, "a folder on the way is named . or ..")
            }
            var next = openat(current, name, flags)
            if next < 0, errno == ENOENT, creating {
                if mkdirat(current, name, S_IRWXU | S_IRGRP | S_IXGRP | S_IROTH | S_IXOTH) == 0 || errno == EEXIST {
                    next = openat(current, name, flags)
                }
            }
            let failure = errno
            close(current)
            guard next >= 0 else { throw HostFileError.unwritable(path, reason(failure)) }
            current = next
        }
        return FolderDescriptor(current)
    }

    static func reason(_ code: Int32) -> String {
        switch code {
        case ELOOP: "a link is on the way"
        case ENOTDIR: "a file is where a folder goes"
        default: String(cString: strerror(code))
        }
    }
}

// An open folder, closed with the last write that needs it.
final class FolderDescriptor: Sendable {
    let descriptor: Int32

    init(_ descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        close(descriptor)
    }
}

// A file written under a name of its own, which takes its place in the same folder once complete.
struct PartialFile: Sendable {
    let folder: FolderDescriptor
    let partial: String
    let name: String
    let path: String

    func place() throws {
        guard renameat(folder.descriptor, partial, folder.descriptor, name) == 0 else {
            throw HostFileError.unwritable(path, HostFiles.reason(errno))
        }
    }

    func discard() {
        unlinkat(folder.descriptor, partial, 0)
    }
}

public enum HostFileError: Error, CustomStringConvertible {
    case unreadable(String, String)
    case unwritable(String, String)
    case tarFailed(String)
    case notPlain(String)

    public var description: String {
        switch self {
        case .unreadable(let path, let reason): "\(path) cannot be read: \(reason)"
        case .unwritable(let path, let reason): "\(path) cannot be written: \(reason)"
        case .tarFailed(let reason): "tar failed: \(reason)"
        case .notPlain(let path): "\(path) is a link or a special file, not a plain file or folder"
        }
    }
}

// Blocking reads and writes run on a queue of their own, away from Swift concurrency's threads.
final class BlockingIO: Sendable {
    private let queue = DispatchQueue(label: "com.osmates.OSMates.host-files")

    func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }
}

final class SHA256Stream: Sendable {
    private let state = Mutex(SHA256())

    func update(_ data: Data) {
        state.withLock { $0.update(data: data) }
    }

    var hex: String {
        state.withLock { $0.finalize().hexText }
    }
}

private final class FileSource: HostByteSource {
    private let handle: FileHandle
    private let process: TarProcess?
    private let io = BlockingIO()
    private let hasher = SHA256Stream()

    init(handle: FileHandle, process: TarProcess?) {
        self.handle = handle
        self.process = process
    }

    func read(upTo count: Int) async throws -> Data? {
        let data = try await io.run { [handle] in try handle.read(upToCount: count) ?? Data() }
        guard !data.isEmpty else { return nil }
        hasher.update(data)
        return data
    }

    func finish() async throws -> String {
        try? handle.close()
        try await process?.waitForSuccess()
        return hasher.hex
    }

    func cancel() async {
        try? handle.close()
        process?.terminate()
    }
}

private final class FileSink: HostByteSink {
    private let handle: FileHandle
    private let placing: PartialFile
    private let io = BlockingIO()
    private let hasher = SHA256Stream()

    init(handle: FileHandle, placing: PartialFile) {
        self.handle = handle
        self.placing = placing
    }

    func write(_ data: Data) async throws {
        hasher.update(data)
        try await io.run { [handle] in try handle.write(contentsOf: data) }
    }

    // The file appears under its own name only once it is complete.
    func finish() async throws -> String {
        try handle.close()
        try await io.run { [placing] in try placing.place() }
        return hasher.hex
    }

    func cancel() async {
        try? handle.close()
        placing.discard()
    }
}

// /usr/bin/tar through posix_spawn, which starts it in an open folder (POSIX.1-2024 posix_spawn_file_actions_addfchdir);
// Process starts a program only in a folder named by its path.
final class TarProcess: Sendable {
    private let arguments: [String]
    private let folder: FolderDescriptor?
    private let writesOutput: Bool
    private let outputPipe = Pipe()
    private let inputPipe = Pipe()
    private let errorPipe = Pipe()
    // bsdtar complains of each entry it refuses, as often as a guest's stream asks; a failure keeps the first 64 KiB.
    private let errors = PipeDrain(keeping: 65536)
    private let child = Mutex<pid_t?>(nil)
    // waitpid's status once tar exited.
    private let status = Mutex<Int32?>(nil)
    // A failed write may wait for tar while cancel does.
    private let exit = Mutex<[CheckedContinuation<Void, Never>]>([])

    // `folder` nil starts tar where osmatesd is, for arguments that name absolute paths.
    init(arguments: [String], in folder: FolderDescriptor?, writesOutput: Bool) {
        self.arguments = arguments
        self.folder = folder
        self.writesOutput = writesOutput
    }

    var output: FileHandle { outputPipe.fileHandleForReading }
    var input: FileHandle { inputPipe.fileHandleForWriting }

    func start() throws {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if writesOutput {
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&actions, outputPipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        } else {
            // bsdtar may stop reading before the stream ends; the write then fails rather than raise SIGPIPE.
            _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            posix_spawn_file_actions_adddup2(&actions, inputPipe.fileHandleForReading.fileDescriptor, STDIN_FILENO)
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&actions, errorPipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO)
        if let folder {
            posix_spawn_file_actions_addfchdir(&actions, folder.descriptor)
        }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Only standard input, output and error reach tar, with every signal as the system sets it: osmatesd ignores
        // SIGTERM to handle it itself, and `terminate` sends tar one.
        var defaults = sigset_t()
        sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        // A name that is not ASCII goes as UTF-8, which the guest's tar reads, only in a UTF-8 locale.
        let environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "en_US.UTF-8"]) { $1 }
        let argv = ([HostFiles.tar.path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv + envp {
                free(pointer)
            }
        }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, HostFiles.tar.path, &actions, &attributes, argv, envp)
        try? (writesOutput ? outputPipe.fileHandleForWriting : inputPipe.fileHandleForReading).close()
        try? errorPipe.fileHandleForWriting.close()
        guard result == 0 else { throw HostFileError.tarFailed(String(cString: strerror(result))) }
        // Read while tar runs: a tar blocked on a full pipe of complaints reads and writes nothing more.
        errors.start(errorPipe.fileHandleForReading)
        let spawned = pid
        child.withLock { $0 = spawned }
        DispatchQueue.global().async { [self] in
            var code: Int32 = 0
            while waitpid(spawned, &code, 0) < 0, errno == EINTR {}
            status.withLock { $0 = code }
            let waiters = exit.withLock { waiting in
                defer { waiting = [] }
                return waiting
            }
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    var hasExited: Bool { status.withLock { $0 } != nil }

    func terminate() {
        guard status.withLock({ $0 }) == nil, let pid = child.withLock({ $0 }) else { return }
        kill(pid, SIGTERM)
    }

    func waitForSuccess() async throws {
        await withCheckedContinuation { continuation in
            let exited = exit.withLock { waiting in
                let exited = status.withLock { $0 } != nil
                if !exited { waiting.append(continuation) }
                return exited
            }
            if exited { continuation.resume() }
        }
        let code = status.withLock { $0 } ?? -1
        // Exited by itself, with status 0, as WIFEXITED and WEXITSTATUS read it.
        guard code & 0x7f == 0, (code >> 8) & 0xff == 0 else {
            let message = String(decoding: await errors.data(), as: UTF8.self)
            throw HostFileError.tarFailed(message.isEmpty ? "wait status \(code)" : message)
        }
    }
}
