import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Files in memory. A folder's archive is the text "tar of <folder> as <name>", which `extracted` records back.
public final class FakeHostFileSystem: HostFileSystem {
    private let state = Mutex<(files: [String: Data], folders: Set<String>, extracted: [String: Data])>(([:], [], [:]))

    public init() {}

    public subscript(file path: String) -> Data? {
        get { state.withLock { $0.files[path] } }
        set { state.withLock { $0.files[path] = newValue } }
    }

    public func addFolder(_ path: String) {
        state.withLock { _ = $0.folders.insert(path) }
    }

    public func extracted(into folder: String) -> Data? {
        state.withLock { $0.extracted[folder] }
    }

    public func item(at path: String) throws -> HostItem? {
        state.withLock { state in
            if let file = state.files[path] { return HostItem(kind: .file, size: UInt64(file.count), mode: 0o644) }
            return state.folders.contains(path) ? HostItem(kind: .folder, size: 100) : nil
        }
    }

    public func openFile(_ path: String) throws -> any HostByteSource {
        guard let data = self[file: path] else { throw CocoaError(.fileNoSuchFile) }
        return Source(data: data)
    }

    public func archive(_ folder: String, as name: String) throws -> any HostByteSource {
        Source(data: Data("tar of \(folder) as \(name)".utf8))
    }

    public func createFile(_ path: String) throws -> any HostByteSink {
        Sink { [weak self] data in self?[file: path] = data }
    }

    public func extract(into folder: String) throws -> any HostByteSink {
        Sink { [weak self] data in self?.state.withLock { $0.extracted[folder] = data } }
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
