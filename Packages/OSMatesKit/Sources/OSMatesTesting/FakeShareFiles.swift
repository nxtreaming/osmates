import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Folders of files, folders and links in memory, by their paths below a share's folder, read as HostShareFiles reads
// them: a link on the way fails, and nothing follows one. Counts what it was asked to read.
public final class FakeShareFiles: ShareFiles, Sendable {
    public enum Item: Hashable, Sendable {
        case file(Data, executable: Bool)
        case folder
        case link(String)
        case other
    }

    private struct State {
        // By root, then by the path below it; a root's own folder is "".
        var trees: [String: [String: Item]] = [:]
        var times: [String: [String: Int64]] = [:]
        var unreadable: Set<String> = []
        var listings: [(root: String, path: String)] = []
        var hashes: [(root: String, path: String)] = []
        var reads: [(root: String, path: String)] = []
    }

    private let state = Mutex(State())
    private let listingGate = BlockingGate()

    public init() {}

    // Listings wait while `body` runs, as on a slow volume, and are released however it ends.
    public func withListingsHeld<Value>(_ body: () async throws -> Value) async rethrows -> Value {
        listingGate.hold()
        defer { listingGate.release() }
        return try await body()
    }

    // A file's folders are made on the way.
    public func put(_ path: String, _ item: Item, in root: String, modified: Int64 = 1) {
        state.withLock { state in
            var tree = state.trees[root] ?? ["": .folder]
            let names = path.split(separator: "/").map(String.init)
            for index in names.indices.dropLast() {
                let folder = names[...index].joined(separator: "/")
                if tree[folder] == nil {
                    tree[folder] = .folder
                }
            }
            tree[path] = item
            state.trees[root] = tree
            state.times[root, default: [:]][path] = modified
        }
    }

    public func write(_ path: String, _ text: String, in root: String, executable: Bool = false, modified: Int64 = 1) {
        put(path, .file(Data(text.utf8), executable: executable), in: root, modified: modified)
    }

    // The item and what is below it.
    public func remove(_ path: String, in root: String) {
        state.withLock { state in
            state.trees[root] = state.trees[root]?.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
        }
    }

    // A folder whose listing fails, as one macOS denies.
    public func refuse(_ path: String, in root: String) {
        state.withLock { _ = $0.unreadable.insert(root + "|" + path) }
    }

    // The folders listed and the files hashed below `root`, in order.
    public func listings(in root: String) -> [String] {
        state.withLock { $0.listings.filter { $0.root == root }.map(\.path) }
    }

    public func hashes(in root: String) -> [String] {
        state.withLock { $0.hashes.filter { $0.root == root }.map(\.path) }
    }

    public func entries(of folder: [String], in root: String, limit: Int) throws -> ShareListing {
        let path = folder.joined(separator: "/")
        guard listingGate.pass() else { throw HeldPastLimit(call: "A listing of \(root)/\(path)") }
        return try state.withLock { state in
            state.listings.append((root, path))
            try Self.walk(folder, in: root, state)
            guard !state.unreadable.contains(root + "|" + path), let tree = state.trees[root] else {
                throw FakeShareFilesError.unreadable(path)
            }
            let prefix = path.isEmpty ? "" : path + "/"
            // Reversed, as a folder's names come in no order.
            let names = tree.keys.filter {
                $0.hasPrefix(prefix) && !$0.isEmpty && !$0.dropFirst(prefix.count).contains("/")
            }
            .sorted().reversed()
            var entries: [ShareEntry] = []
            for full in names {
                guard entries.count < limit else { return ShareListing(entries: entries, isCut: true) }
                let name = String(full.dropFirst(prefix.count))
                let modified = state.times[root]?[full] ?? 1
                switch tree[full] {
                case .file(let data, let executable):
                    entries.append(
                        ShareEntry(
                            name: name, kind: .file, size: UInt64(data.count), executable: executable,
                            modifiedSeconds: modified))
                case .folder: entries.append(ShareEntry(name: name, kind: .folder, modifiedSeconds: modified))
                case .link(let target): entries.append(ShareEntry(name: name, kind: .link, target: target))
                case .other, nil: entries.append(ShareEntry(name: name, kind: .other))
                }
            }
            return ShareListing(entries: entries)
        }
    }

    public func sha256(of file: [String], in root: String, limit: UInt64) throws -> String? {
        guard let data = try content(of: file, in: root, recording: \.hashes) else { return nil }
        guard UInt64(data.count) <= limit else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func read(_ file: [String], in root: String, limit: UInt64) throws -> [UInt8]? {
        guard let data = try content(of: file, in: root, recording: \.reads) else { return nil }
        return UInt64(data.count) <= limit ? Array(data) : nil
    }

    public static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func content(
        of file: [String], in root: String, recording list: WritableKeyPath<State, [(root: String, path: String)]>
    ) throws -> Data? {
        let path = file.joined(separator: "/")
        return try state.withLock { state in
            state[keyPath: list].append((root, path))
            try Self.walk(file.dropLast(), in: root, state)
            guard case .file(let data, _) = state.trees[root]?[path] else { throw FakeShareFilesError.notAFile(path) }
            return data
        }
    }

    // Every folder on the way is a folder, never a link.
    private static func walk(_ names: some Collection<String>, in root: String, _ state: State) throws {
        guard let tree = state.trees[root] else { throw FakeShareFilesError.unreadable(root) }
        var path: [String] = []
        for name in names {
            path.append(name)
            let joined = path.joined(separator: "/")
            guard tree[joined] == .folder else { throw FakeShareFilesError.notAFolder(joined) }
        }
    }
}

public enum FakeShareFilesError: Error, Equatable {
    case unreadable(String)
    case notAFolder(String)
    case notAFile(String)
}
