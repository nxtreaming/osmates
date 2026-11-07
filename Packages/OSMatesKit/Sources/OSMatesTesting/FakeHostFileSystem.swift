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
        var fromGuest: [(path: String, unpacking: GuestUnpacking?)] = []
        var keepsNoQuarantine = false
        var removed: [String] = []
        var opened: [String] = []
        var moved: [(from: String, to: String)] = []
        var unpackedLink: String?
        var links: Set<String> = []
        var aliases: [String: String] = [:]
        var firmlinks: [String: String] = [:]
        var handed: [String: String] = [:]
        var linkTargets: [String: String] = [:]
        var specials: Set<String> = []
        var executables: Set<String> = []
        var times: [String: (seconds: Int64, nanoseconds: UInt32)] = [:]
        var gitFolders: [(plan: GitFolderPlan, folder: String)] = []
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

    // A symbolic link at `path`, which what is below it is reached through.
    public func addLink(_ path: String) {
        state.withLock { _ = $0.links.insert(path) }
    }

    public var removed: [String] {
        state.withLock { $0.removed }
    }

    // The files `openFile` read, in order.
    public var opened: [String] {
        state.withLock { $0.opened }
    }

    public var moved: [(from: String, to: String)] {
        state.withLock { $0.moved }
    }

    // A symbolic link in what tar unpacks, as a guest's archive may hold.
    public var unpackedLink: String? {
        get { state.withLock { $0.unpackedLink } }
        set { state.withLock { $0.unpackedLink = newValue } }
    }

    public func extracted(into folder: String) -> Data? {
        state.withLock { $0.extracted[folder] }
    }

    public var fromGuest: [(path: String, unpacking: GuestUnpacking?)] {
        state.withLock { $0.fromGuest }
    }

    public var keepsNoQuarantine: Bool {
        get { state.withLock { $0.keepsNoQuarantine } }
        set { state.withLock { $0.keepsNoQuarantine = newValue } }
    }

    public struct KeepsNoQuarantine: Error, CustomStringConvertible {
        public let path: String
        public var description: String { "\(path) cannot be written: its volume keeps no quarantine" }
    }

    public func item(at path: String) throws -> HostItem? {
        state.withLock { state in
            if let file = state.files[path] { return HostItem(kind: .file, size: UInt64(file.count), mode: 0o644) }
            return state.folders[path]
        }
    }

    public func openFile(_ path: String) throws -> any HostByteSource {
        let data = state.withLock { state in
            state.opened.append(path)
            return state.files[path]
        }
        guard let data else { throw CocoaError(.fileNoSuchFile) }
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
            state.linkTargets = state.linkTargets.filter { !inside($0.key) }
        }
    }

    public func move(_ path: String, to destination: String) throws {
        state.withLock { state in
            state.moved.append((path, destination))
            if let file = state.files.removeValue(forKey: path) { state.files[destination] = file }
            if let folder = state.folders.removeValue(forKey: path) { state.folders[destination] = folder }
        }
    }

    public func createFile(_ path: String) throws -> any HostByteSink {
        Sink(
            waits: { [weak self] in await self?.waitToWrite() }, done: { [weak self] data in self?[file: path] = data })
    }

    private let writes = Mutex<(holds: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

    // Writes to the files `createFile` makes wait until `releaseWrites()`.
    public func holdWrites() {
        writes.withLock { $0.holds = true }
    }

    public var heldWrites: Int {
        writes.withLock { $0.waiting.count }
    }

    public func releaseWrites() {
        let waiting = writes.withLock { state in
            state.holds = false
            defer { state.waiting = [] }
            return state.waiting
        }
        for write in waiting {
            write.resume()
        }
    }

    private func waitToWrite() async {
        await withCheckedContinuation { continuation in
            let held = writes.withLock { state in
                guard state.holds else { return false }
                state.waiting.append(continuation)
                return true
            }
            if !held {
                continuation.resume()
            }
        }
    }

    public func extractFromGuest(into folder: String, _ unpacking: GuestUnpacking) throws -> any HostByteSink {
        state.withLock { $0.fromGuest.append((folder, unpacking)) }
        return Sink { [weak self] data in
            try self?.state.withLock { state in
                if state.keepsNoQuarantine { throw KeepsNoQuarantine(path: folder) }
                if case .items = unpacking, let link = state.unpackedLink {
                    throw ServiceError.guestRequestFailed(
                        "The guest sent what it did not list, or what is not only files and folders: \(link)")
                }
                state.extracted[folder] = data
            }
        }
    }

    public func createFileFromGuest(_ path: String) throws -> any HostByteSink {
        state.withLock { $0.fromGuest.append((path, nil)) }
        return Sink { [weak self] data in
            try self?.state.withLock { state in
                if state.keepsNoQuarantine { throw KeepsNoQuarantine(path: path) }
                state.files[path] = data
            }
        }
    }

    // Files and folders it holds below the folder, through no link, named in any case as on the Mac's default volumes.
    public func plainPath(_ path: String, inside folder: String) -> String? {
        guard path == folder || path.hasPrefix(folder + "/") else { return nil }
        return state.withLock { state in
            let held = (Array(state.files.keys) + Array(state.folders.keys)).first {
                $0.lowercased() == path.lowercased()
            }
            guard let held, !state.links.contains(where: { held == $0 || held.hasPrefix($0 + "/") }) else {
                return nil
            }
            return held
        }
    }

    // A link whose target `resolve` follows.
    public func alias(_ path: String, to target: String) {
        state.withLock { $0.aliases[path] = target }
    }

    // A folder also reached by `path`, as macOS makes /Users of /System/Volumes/Data/Users.
    public func firmlink(_ path: String, to volume: String) {
        state.withLock { $0.firmlinks[path] = volume }
    }

    // Where a file handed over with this name is.
    public func hand(_ name: String, from path: String) {
        state.withLock { $0.handed[name] = path }
    }

    public func resolve(_ path: String) throws -> ResolvedHostPath {
        var existing = path
        var missing: [String] = []
        while existing != "/", (try item(at: existing)) == nil, state.withLock({ $0.aliases[existing] }) == nil {
            missing.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        guard !missing.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let target = state.withLock { $0.aliases[existing] } ?? existing
        return ResolvedHostPath(existing: target, missing: missing)
    }

    public func contains(_ folder: String, _ item: String) -> Bool {
        item == folder || item.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }

    public func volumePath(_ path: String) -> String {
        state.withLock { state in
            for (link, volume) in state.firmlinks where path == link || path.hasPrefix(link + "/") {
                return volume + path.dropFirst(link.count)
            }
            return path
        }
    }

    public func path(of file: HandedFile) -> String? {
        state.withLock { $0.handed[file.name] }
    }

    // A symbolic link that a workspace's copy takes as a link, with its target (ADR-0082).
    public func addLink(_ path: String, to target: String) {
        state.withLock { $0.linkTargets[path] = target }
    }

    // A pipe or a socket, which a workspace's copy leaves out.
    public func addSpecialFile(_ path: String) {
        state.withLock { _ = $0.specials.insert(path) }
    }

    public func makeExecutable(_ path: String) {
        state.withLock { _ = $0.executables.insert(path) }
    }

    // The modification time `status(of:)` gives a file.
    public func setModified(_ path: String, seconds: Int64, nanoseconds: UInt32 = 0) {
        state.withLock { $0.times[path] = (seconds, nanoseconds) }
    }

    // The git folders built, with the folder each went into.
    public var gitFolders: [(plan: GitFolderPlan, folder: String)] {
        state.withLock { $0.gitFolders }
    }

    // Files and links below `folder`, as `names` lists them or all of them, copied below `staging`.
    public func cloneTree(_ names: [String]?, from folder: String, into staging: String) throws -> ClonedTree {
        try state.withLock { state in
            let prefix = folder + "/"
            let below = { (path: String) in path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil }
            let wanted =
                names
                ?? (Array(state.files.keys) + Array(state.linkTargets.keys) + Array(state.specials)).compactMap(below)
            var tree = ClonedTree()
            state.folders[staging] = HostItem(kind: .folder, size: 0)
            for name in wanted.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                let path = prefix + name
                if state.links.contains(where: { path.hasPrefix($0 + "/") }) {
                    throw ServiceError.workspaceRefused("\(path) is no longer a folder of the workspace.")
                }
                if let data = state.files[path] {
                    state.files[staging + "/" + name] = data
                    tree.entries.append(
                        WorkspaceEntry(
                            path: name, kind: .file, executable: state.executables.contains(path),
                            size: UInt64(data.count), sha256: FakeHostFileSystem.sha256(data)))
                } else if let target = state.linkTargets[path] {
                    state.linkTargets[staging + "/" + name] = target
                    tree.entries.append(
                        WorkspaceEntry(
                            path: name, kind: .link, size: UInt64(target.utf8.count),
                            sha256: FakeHostFileSystem.sha256(Data(target.utf8)), target: target))
                } else if state.specials.contains(path) {
                    tree.leftOut.append(
                        WorkspaceLeftOut(path: name, reason: "a special file, such as a pipe or a socket"))
                }
            }
            return tree
        }
    }

    // Each item's files copied to its place, then the plan's own files written.
    public func cloneGitFolder(_ plan: GitFolderPlan, into folder: String) throws {
        state.withLock { state in
            state.gitFolders.append((plan, folder))
            for item in plan.items {
                let source = item.gitDir + "/" + item.name
                for (path, data) in state.files where path == source || path.hasPrefix(source + "/") {
                    state.files[folder + "/" + item.destination + path.dropFirst(source.count)] = data
                }
            }
            for name in plan.folders {
                state.folders[folder + "/" + name] = HostItem(kind: .folder, size: 0)
            }
            for (name, data) in plan.files {
                state.files[folder + "/" + name] = data
            }
        }
    }

    public func read(_ path: String, limit: UInt64) throws -> [UInt8] {
        guard let data = self[file: path] else { throw CocoaError(.fileNoSuchFile) }
        guard UInt64(data.count) <= limit else { throw CocoaError(.fileReadTooLarge) }
        return Array(data)
    }

    public func makeFolder(_ path: String) throws {
        state.withLock { state in
            if state.folders[path] == nil {
                state.folders[path] = HostItem(kind: .folder, size: 0)
            }
        }
    }

    public func status(of path: String) -> HostItemStatus? {
        state.withLock { state in
            let time = state.times[path] ?? (0, 0)
            if let data = state.files[path] {
                return HostItemStatus(
                    kind: .file, size: UInt64(data.count), modifiedSeconds: time.seconds,
                    modifiedNanoseconds: time.nanoseconds)
            }
            if let target = state.linkTargets[path] {
                return HostItemStatus(
                    kind: .link, size: UInt64(target.utf8.count), modifiedSeconds: time.seconds,
                    modifiedNanoseconds: time.nanoseconds)
            }
            if state.links.contains(path) {
                return HostItemStatus(kind: .link, size: 0, modifiedSeconds: 0, modifiedNanoseconds: 0)
            }
            if state.specials.contains(path) {
                return HostItemStatus(kind: .other, size: 0, modifiedSeconds: 0, modifiedNanoseconds: 0)
            }
            let held = state.folders[path] != nil || state.files.keys.contains { $0.hasPrefix(path + "/") }
            return held
                ? HostItemStatus(
                    kind: .folder, size: 0, modifiedSeconds: time.seconds, modifiedNanoseconds: time.nanoseconds)
                : nil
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
        private let waits: @Sendable () async -> Void
        private let done: @Sendable (Data) throws -> Void

        init(waits: @escaping @Sendable () async -> Void = {}, done: @escaping @Sendable (Data) throws -> Void) {
            self.waits = waits
            self.done = done
        }

        func write(_ data: Data) async throws {
            await waits()
            written.withLock { $0.append(data) }
        }

        func finish() async throws -> String {
            let data = written.withLock { $0 }
            try done(data)
            return FakeHostFileSystem.sha256(data)
        }

        func cancel() async {}
    }
}
