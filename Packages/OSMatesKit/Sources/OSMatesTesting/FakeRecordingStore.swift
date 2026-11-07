import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Recordings in memory, with failures and the volume's room on demand.
public final class FakeRecordingStore: RecordingStore, Sendable {
    private struct State {
        var folders: Set<String> = []
        var files: [String: Data] = [:]
        var modified: [String: Date] = [:]
        var failure: (reason: String, files: String)?
        var listingFailure: String?
        var room: UInt64? = 1 << 40
        var prepared = 0
    }

    public struct Failure: Error, CustomStringConvertible {
        public var description: String
    }

    public let root = URL(filePath: "/Recordings", directoryHint: .isDirectory)
    private let state = Mutex(State())

    public init() {}

    // Writes fail with this reason, to the files whose path starts with `files`, or every one; nil lets them go again.
    public func fail(_ reason: String?, files: String = "") {
        state.withLock { $0.failure = reason.map { ($0, files) } }
    }

    // The listing fails with this reason; nil lets it go again.
    public func failListing(_ reason: String?) {
        state.withLock { $0.listingFailure = reason }
    }

    public func setRoom(_ bytes: UInt64?) {
        state.withLock { $0.room = bytes }
    }

    public var prepared: Int {
        state.withLock { $0.prepared }
    }

    private static func key(_ id: RecordingID, _ machine: VirtualMachineID) -> String {
        "\(machine)/\(id)"
    }

    private func check(_ file: String = "") throws {
        guard let failure = state.withLock({ $0.failure }), file.hasPrefix(failure.files) else { return }
        throw Failure(description: failure.reason)
    }

    public func prepare() throws {
        try check()
        state.withLock { $0.prepared += 1 }
    }

    public func folder(of id: RecordingID, machine: VirtualMachineID) -> URL {
        root.appending(path: Self.key(id, machine), directoryHint: .isDirectory)
    }

    public func create(_ id: RecordingID, machine: VirtualMachineID) throws {
        try check()
        state.withLock { state in
            state.folders.insert(Self.key(id, machine))
            state.modified[Self.key(id, machine)] = .now
        }
    }

    public func append(_ data: Data, to file: String, of id: RecordingID, machine: VirtualMachineID) throws {
        try check(file)
        try state.withLock { state in
            let folder = Self.key(id, machine)
            guard state.folders.contains(folder) else { throw Failure(description: "no folder \(folder)") }
            if let last = state.files[folder + "/" + file]?.last, last != 0x0A {
                state.files[folder + "/" + file]?.append(0x0A)
            }
            state.files[folder + "/" + file, default: Data()].append(data)
        }
    }

    public func writeOnce(_ data: Data, named file: String, of id: RecordingID, machine: VirtualMachineID) throws
        -> Bool
    {
        try check(file)
        return try state.withLock { state in
            let folder = Self.key(id, machine)
            guard state.folders.contains(folder) else { throw Failure(description: "no folder \(folder)") }
            guard state.files[folder + "/" + file] == nil else { return false }
            state.files[folder + "/" + file] = data
            return true
        }
    }

    public func sha256(of file: String, of id: RecordingID, machine: VirtualMachineID) throws -> String {
        guard let data = self.data(file, of: id) else { throw Failure(description: "no file \(file)") }
        return AuditDigest.sha256Hex(data)
    }

    public func size(of file: String, of id: RecordingID, machine: VirtualMachineID) throws -> UInt64 {
        guard let data = self.data(file, of: id) else { throw Failure(description: "no file \(file)") }
        return UInt64(data.count)
    }

    public func list() throws -> [StoredRecording] {
        if let reason = state.withLock({ $0.listingFailure }) { throw Failure(description: reason) }
        return state.withLock { state in
            state.folders.sorted().compactMap { folder -> StoredRecording? in
                let parts = folder.split(separator: "/").map(String.init)
                guard parts.count == 2, let machine = VirtualMachineID(parts[0]), let id = RecordingID(parts[1])
                else { return nil }
                let files = state.files.filter { $0.key.hasPrefix(folder + "/") }
                let lines = Self.lines(of: files[folder + "/" + RecordingFiles.index] ?? Data())
                let open = lines.first.flatMap { try? RecordingIndexLine.parse($0) }
                let close = lines.last.flatMap { try? RecordingIndexLine.parse($0) }
                return StoredRecording(
                    id: id, machine: machine, bytes: files.values.reduce(UInt64(0)) { $0 + UInt64($1.count) },
                    open: open?.type == .open ? open : nil, close: close?.type == .close ? close : nil,
                    modified: state.modified[folder] ?? .distantPast)
            }
        }
    }

    private static func lines(of data: Data) -> [Data] {
        Array(data.split(separator: 0x0A, omittingEmptySubsequences: false).map { Data($0) }.dropLast())
    }

    public func index(of id: RecordingID, after: Int, limit: Int, maxBytes: Int) throws -> RecordingIndexPage {
        guard let recording = try list().first(where: { $0.id == id }) else {
            throw ServiceError.noSuchRecording(id.description)
        }
        let lines = Self.lines(of: data(RecordingFiles.index, of: id) ?? Data())
        var page: [Data] = []
        var bytes = 0
        for line in lines.dropFirst(after) {
            if !page.isEmpty, page.count >= limit || bytes + line.count > maxBytes {
                break
            }
            page.append(line)
            bytes += line.count
        }
        return RecordingIndexPage(
            lines: page, folder: folder(of: id, machine: recording.machine), isOpen: recording.close == nil,
            next: after + page.count < lines.count ? after + page.count : nil)
    }

    public func remove(_ id: RecordingID, machine: VirtualMachineID) throws {
        try check()
        state.withLock { state in
            let folder = Self.key(id, machine)
            state.folders.remove(folder)
            state.files = state.files.filter { !$0.key.hasPrefix(folder + "/") }
        }
    }

    public func availableRoom() -> UInt64? {
        state.withLock { $0.room }
    }

    // MARK: - For tests

    public var ids: [RecordingID] {
        (try? list().map(\.id)) ?? []
    }

    public func data(_ file: String, of id: RecordingID) -> Data? {
        state.withLock { state in
            state.files.first { $0.key.hasSuffix("/\(id)/\(file)") }?.value
        }
    }

    public func setData(_ data: Data, of file: String, of id: RecordingID) {
        state.withLock { state in
            guard let key = state.files.keys.first(where: { $0.hasSuffix("/\(id)/\(file)") }) else { return }
            state.files[key] = data
        }
    }

    // A recording's files by their path in its folder.
    public func files(of id: RecordingID) -> [String] {
        state.withLock { state in
            state.files.keys.compactMap { key in
                key.range(of: "/\(id)/").map { String(key[$0.upperBound...]) }
            }
            .sorted()
        }
    }

    public func lines(of id: RecordingID) -> [RecordingIndexLine] {
        Self.lines(of: data(RecordingFiles.index, of: id) ?? Data()).compactMap { try? RecordingIndexLine.parse($0) }
    }

    // A recording as an earlier osmatesd left it.
    public func seed(_ id: RecordingID, machine: VirtualMachineID, files: [String: Data], modified: Date = .now) {
        state.withLock { state in
            let folder = Self.key(id, machine)
            state.folders.insert(folder)
            state.modified[folder] = modified
            for (file, data) in files {
                state.files[folder + "/" + file] = data
            }
        }
    }
}
