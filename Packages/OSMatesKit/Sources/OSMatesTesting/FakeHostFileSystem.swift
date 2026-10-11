import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Files in memory. A folder's archive is the text "tar of <folder> as <name>", which `extracted` records back.
public final class FakeHostFileSystem: HostFileSystem {
    private struct State {
        var files: [String: Data] = [:]
        var folders: [String: HostItem] = [:]
        var extracted: [String: Data] = [:]
        var removed: [String] = []
        var unpackedLink: String?
    }

    private let state = Mutex(State())

    public init() {}

    public subscript(file path: String) -> Data? {
        get { state.withLock { $0.files[path] } }
        set { state.withLock { $0.files[path] = newValue } }
    }

    public func addFolder(_ path: String, size: UInt64 = 100, count: Int = 1) {
        state.withLock { $0.folders[path] = HostItem(kind: .folder, size: size, count: count) }
    }

    public var removed: [String] {
        state.withLock { $0.removed }
    }

    // A name that what tar unpacks holds as a symbolic link, as a guest's archive may.
    public var unpackedLink: String? {
        get { state.withLock { $0.unpackedLink } }
        set { state.withLock { $0.unpackedLink = newValue } }
    }

    public func extracted(into folder: String) -> Data? {
        state.withLock { $0.extracted[folder] }
    }

    public func item(at path: String) throws -> HostItem? {
        state.withLock { state in
            if let file = state.files[path] { return HostItem(kind: .file, size: UInt64(file.count), mode: 0o644) }
            return state.folders[path]
        }
    }

    public func openFile(_ path: String) throws -> any HostByteSource {
        guard let data = self[file: path] else { throw CocoaError(.fileNoSuchFile) }
        return Source(data: data)
    }

    public func archive(_ folder: String, as name: String) throws -> any HostByteSource {
        Source(data: Data("tar of \(folder) as \(name)".utf8))
    }

    public func archive(items: [String], under folder: String) throws -> any HostByteSource {
        Source(data: Data("tar of \(items.joined(separator: ", ")) under \(folder)".utf8))
    }

    public func contents(of folder: String) throws -> [String] {
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        return state.withLock { state in
            let paths = Array(state.files.keys) + Array(state.folders.keys) + Array(state.extracted.keys)
            return Array(
                Set(
                    paths.filter { $0.hasPrefix(prefix) }.compactMap {
                        $0.dropFirst(prefix.count).split(separator: "/").first.map(String.init)
                    })
            ).sorted()
        }
    }

    public func remove(_ path: String) throws {
        state.withLock { state in
            state.removed.append(path)
            let inside = { (key: String) in key == path || key.hasPrefix(path + "/") }
            state.files = state.files.filter { !inside($0.key) }
            state.folders = state.folders.filter { !inside($0.key) }
            state.extracted = state.extracted.filter { !inside($0.key) }
        }
    }

    public func createFile(_ path: String) throws -> any HostByteSink {
        Sink { [weak self] data in self?[file: path] = data }
    }

    public func extract(into folder: String) throws -> any HostByteSink {
        Sink { [weak self] data in self?.state.withLock { $0.extracted[folder] = data } }
    }

    public func checkPlainItems(_ names: [String], in folder: String) throws {
        if let link = unpackedLink {
            throw ServiceError.controlFailed("\(folder)/\(link) is a symbolic link")
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private final class Source: HostByteSource {
        private let remaining: Mutex<Data>
        private let all: Data

        init(data: Data) {
            remaining = Mutex(data)
            all = data
        }

        func read(upTo count: Int) async throws -> Data? {
            remaining.withLock { remaining in
                guard !remaining.isEmpty else { return nil }
                defer { remaining = Data(remaining.dropFirst(count)) }
                return Data(remaining.prefix(count))
            }
        }

        func finish() async throws -> String { FakeHostFileSystem.sha256(all) }
        func cancel() async {}
    }

    private final class Sink: HostByteSink {
        private let written = Mutex(Data())
        private let done: @Sendable (Data) -> Void

        init(done: @escaping @Sendable (Data) -> Void) {
            self.done = done
        }

        func write(_ data: Data) async throws {
            written.withLock { $0.append(data) }
        }

        func finish() async throws -> String {
            let data = written.withLock { $0 }
            done(data)
            return FakeHostFileSystem.sha256(data)
        }

        func cancel() async {}
    }
}
