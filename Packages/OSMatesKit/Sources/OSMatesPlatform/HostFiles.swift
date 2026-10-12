import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The Mac's files for transfers (ADR-0032): plain files through file handles, folders as tar streams of the system's
// bsdtar, without the AppleDouble files and extended attributes that only a Mac reads.
public struct HostFiles: HostFileSystem {
    static let tar = URL(filePath: "/usr/bin/tar")

    public init() {}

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

    public func openFile(_ path: String) throws -> any HostByteSource {
        do {
            return FileSource(handle: try FileHandle(forReadingFrom: URL(filePath: path)), process: nil)
        } catch {
            throw HostFileError.unreadable(path, error.localizedDescription)
        }
    }

    // Entries are named after `name`, whatever the folder's own name.
    public func archive(_ folder: String, as name: String) throws -> any HostByteSource {
        let url = URL(filePath: folder)
        let original = url.lastPathComponent
        var arguments = [
            "-c", "-f", "-", "--no-mac-metadata", "--no-xattrs", "-C", url.deletingLastPathComponent().path,
        ]
        if name != original {
            // bsdtar takes any character as the delimiter of its substitution; file names never hold U+0001.
            let pattern = NSRegularExpression.escapedPattern(for: original)
            arguments += ["-s", "\u{1}^\(pattern)\u{1}\(Self.replacement(name))\u{1}"]
        }
        let process = TarProcess(arguments: arguments + [original], writesOutput: true)
        try process.start()
        return FileSource(handle: process.output, process: process)
    }

    // A substitution puts every entry under `folder`, and leaves the targets of symbolic links as they are.
    public func archive(items: [String], under folder: String) throws -> any HostByteSource {
        var arguments = [
            "-c", "-f", "-", "--no-mac-metadata", "--no-xattrs", "-s", "\u{1}^\u{1}\(Self.replacement(folder))/\u{1}S",
        ]
        var parent: String?
        for item in items {
            let url = URL(filePath: item)
            let folder = url.deletingLastPathComponent().path
            if folder != parent {
                arguments += ["-C", folder]
                parent = folder
            }
            arguments.append(url.lastPathComponent)
        }
        let process = TarProcess(arguments: arguments, writesOutput: true)
        try process.start()
        return FileSource(handle: process.output, process: process)
    }

    // In bsdtar's replacement, ~ is the match and a backslash escapes; & is itself, unlike in sed.
    static func replacement(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "~", with: "\\~")
    }

    public func checkPlainItems(_ names: [String], in folder: String) throws {
        for name in names {
            let item = URL(filePath: folder).appending(path: name).path
            guard try Self.checkPlain(item) == .typeDirectory else { continue }
            guard let inside = FileManager.default.enumerator(atPath: item) else {
                throw HostFileError.unreadable(item, "its contents cannot be listed")
            }
            while let path = inside.nextObject() as? String {
                _ = try Self.checkPlain(URL(filePath: item).appending(path: path).path)
            }
        }
    }

    // The item itself, not what a link names.
    private static func checkPlain(_ path: String) throws -> FileAttributeType? {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: path)
        } catch {
            throw HostFileError.unreadable(path, error.localizedDescription)
        }
        let type = attributes[.type] as? FileAttributeType
        let links = (attributes[.referenceCount] as? NSNumber)?.intValue ?? 1
        guard type == .typeDirectory || (type == .typeRegular && links == 1) else {
            throw HostFileError.notPlain(path)
        }
        return type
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

    public func createFile(_ path: String) throws -> any HostByteSink {
        let destination = URL(filePath: path)
        let partial = destination.deletingLastPathComponent().appending(
            path: ".\(destination.lastPathComponent).partial")
        guard FileManager.default.createFile(atPath: partial.path, contents: nil) else {
            throw HostFileError.unwritable(partial.path, "the file cannot be created")
        }
        do {
            return FileSink(handle: try FileHandle(forWritingTo: partial), partial: partial, destination: destination)
        } catch {
            throw HostFileError.unwritable(partial.path, error.localizedDescription)
        }
    }

    public func extract(into folder: String) throws -> any HostByteSink {
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        } catch {
            throw HostFileError.unwritable(folder, error.localizedDescription)
        }
        let process = TarProcess(arguments: ["-x", "-f", "-", "-C", folder], writesOutput: false)
        try process.start()
        return FileSink(handle: process.input, process: process)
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
private final class BlockingIO: Sendable {
    private let queue = DispatchQueue(label: "com.osmates.OSMates.host-files")

    func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }
}

private final class Hasher: Sendable {
    private let state = Mutex(SHA256())

    func update(_ data: Data) {
        state.withLock { $0.update(data: data) }
    }

    var hex: String {
        state.withLock { $0.finalize().map { String(format: "%02x", $0) }.joined() }
    }
}

private final class FileSource: HostByteSource {
    private let handle: FileHandle
    private let process: TarProcess?
    private let io = BlockingIO()
    private let hasher = Hasher()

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
    private let partial: URL?
    private let destination: URL?
    private let process: TarProcess?
    private let io = BlockingIO()
    private let hasher = Hasher()

    init(handle: FileHandle, partial: URL? = nil, destination: URL? = nil, process: TarProcess? = nil) {
        self.handle = handle
        self.partial = partial
        self.destination = destination
        self.process = process
    }

    func write(_ data: Data) async throws {
        hasher.update(data)
        try await io.run { [handle] in try handle.write(contentsOf: data) }
    }

    func finish() async throws -> String {
        try handle.close()
        try await process?.waitForSuccess()
        if let partial, let destination {
            // The file appears under its own name only once it is complete.
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: partial)
        }
        return hasher.hex
    }

    func cancel() async {
        try? handle.close()
        process?.terminate()
        if let partial {
            try? FileManager.default.removeItem(at: partial)
        }
    }
}

private final class TarProcess: Sendable {
    private let process = Process()
    private let outputPipe = Pipe()
    private let inputPipe = Pipe()
    private let errorPipe = Pipe()
    private let exit = Mutex<CheckedContinuation<Void, Never>?>(nil)
    private let exited = Mutex(false)

    init(arguments: [String], writesOutput: Bool) {
        process.executableURL = HostFiles.tar
        process.arguments = arguments
        // A name that is not ASCII goes as UTF-8, which the guest's tar reads, only in a UTF-8 locale.
        process.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "en_US.UTF-8"]) { $1 }
        process.standardInput = writesOutput ? FileHandle.nullDevice : inputPipe
        process.standardOutput = writesOutput ? outputPipe : FileHandle.nullDevice
        process.standardError = errorPipe
        process.terminationHandler = { [weak self] _ in
            guard let self else { return }
            let waiting = exit.withLock { continuation in
                defer { continuation = nil }
                return continuation
            }
            exited.withLock { $0 = true }
            waiting?.resume()
        }
    }

    var output: FileHandle { outputPipe.fileHandleForReading }
    var input: FileHandle { inputPipe.fileHandleForWriting }

    func start() throws {
        do {
            try process.run()
        } catch {
            throw HostFileError.tarFailed(error.localizedDescription)
        }
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }

    func waitForSuccess() async throws {
        await withCheckedContinuation { continuation in
            let done = exited.withLock { exited in
                if !exited { exit.withLock { $0 = continuation } }
                return exited
            }
            if done { continuation.resume() }
        }
        guard process.terminationStatus == 0 else {
            let message = (try? errorPipe.fileHandleForReading.readToEnd()).flatMap {
                String(data: $0, encoding: .utf8)
            }
            throw HostFileError.tarFailed(message ?? "exit status \(process.terminationStatus)")
        }
    }
}
