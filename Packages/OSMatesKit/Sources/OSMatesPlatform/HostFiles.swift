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
        let contents = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        while let item = contents?.nextObject() as? URL {
            size += UInt64((try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return HostItem(kind: .folder, size: size, mode: mode)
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
        var arguments = ["-c", "-f", "-", "--no-mac-metadata", "-C", url.deletingLastPathComponent().path]
        if name != original {
            // bsdtar takes any character as the delimiter of its substitution; file names never hold U+0001.
            let pattern = NSRegularExpression.escapedPattern(for: original)
            let replacement = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(
                of: "&", with: "\\&")
            arguments += ["-s", "\u{1}^\(pattern)\u{1}\(replacement)\u{1}"]
        }
        let process = TarProcess(arguments: arguments + [original], writesOutput: true)
        try process.start()
        return FileSource(handle: process.output, process: process)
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

    public var description: String {
        switch self {
        case .unreadable(let path, let reason): "\(path) cannot be read: \(reason)"
        case .unwritable(let path, let reason): "\(path) cannot be written: \(reason)"
        case .tarFailed(let reason): "tar failed: \(reason)"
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
