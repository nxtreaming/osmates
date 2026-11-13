import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Export folders in memory: the files each holds by name, a writer's bytes until it finishes, and failures to make.
public final class FakeAuditExportFiles: AuditExportFiles, Sendable {
    private struct State {
        var folders: [String: [String: Data]] = [:]
        var writing: [String: Data] = [:]
        var unwritable: Set<String> = []
        var removals: [String] = []
    }

    private let state = Mutex(State())

    public init() {}

    // A folder whose writes fail, as one on a volume that is not attached.
    public func refuse(_ folder: String) {
        state.withLock { _ = $0.unwritable.insert(folder) }
    }

    public func allow(_ folder: String) {
        state.withLock { _ = $0.unwritable.remove(folder) }
    }

    public func put(_ name: String, _ data: Data = Data(), in folder: String) {
        state.withLock { $0.folders[folder, default: [:]][name] = data }
    }

    public func files(in folder: String) -> [String: Data] {
        state.withLock { $0.folders[folder] ?? [:] }
    }

    public var removals: [String] {
        state.withLock { $0.removals }
    }

    // What the writers still hold, by path.
    public var writing: [String: Data] {
        state.withLock { $0.writing }
    }

    public func create(_ name: String, in folder: String, unique: Bool) throws -> any AuditExportWriter {
        try state.withLock { state in
            guard !state.unwritable.contains(folder) else {
                throw AuditExportFileError.failed("\(folder) cannot be made: it is on no attached volume")
            }
            var taken = name
            var attempt = 1
            while state.folders[folder]?[taken] != nil || state.writing[folder + "/" + taken] != nil {
                guard unique else { throw AuditExportFileError.exists(folder + "/" + taken) }
                attempt += 1
                taken = name.replacingOccurrences(of: AuditExport.suffix, with: "-\(attempt)" + AuditExport.suffix)
            }
            state.folders[folder, default: [:]] = state.folders[folder] ?? [:]
            state.writing[folder + "/" + taken] = Data()
            return Writer(files: self, folder: folder, name: taken)
        }
    }

    public func exports(in folder: String) throws -> [String] {
        try state.withLock { state in
            guard !state.unwritable.contains(folder) else { throw AuditExportFileError.failed("\(folder) is gone") }
            return (state.folders[folder] ?? [:]).keys.filter(AuditExport.isExport).sorted()
        }
    }

    public func remove(_ name: String, in folder: String) throws {
        state.withLock { state in
            state.folders[folder]?[name] = nil
            state.removals.append(name)
        }
    }

    fileprivate func append(_ data: Data, to path: String) throws {
        try state.withLock { state in
            guard state.writing[path] != nil else { throw AuditExportFileError.failed("\(path) is closed") }
            state.writing[path]?.append(data)
        }
    }

    fileprivate func finish(_ folder: String, _ name: String) {
        state.withLock { state in
            let data = state.writing.removeValue(forKey: folder + "/" + name)
            state.folders[folder, default: [:]][name] = data
        }
    }

    fileprivate func discard(_ path: String) {
        state.withLock { _ = $0.writing.removeValue(forKey: path) }
    }

    private final class Writer: AuditExportWriter {
        let files: FakeAuditExportFiles
        let folder: String
        let name: String

        init(files: FakeAuditExportFiles, folder: String, name: String) {
            self.files = files
            self.folder = folder
            self.name = name
        }

        var path: String { folder + "/" + name }

        func write(_ data: Data) throws {
            try files.append(data, to: path)
        }

        func finish() throws {
            files.finish(folder, name)
        }

        func discard() {
            files.discard(path)
        }
    }
}

// A writer that keeps what it was given, as standard output would print it.
public final class FakeAuditExportWriter: AuditExportWriter, Sendable {
    private let state = Mutex((data: Data(), finished: false, discarded: false))
    public let path: String

    public init(path: String = "-") {
        self.path = path
    }

    public var data: Data { state.withLock { $0.data } }
    public var finished: Bool { state.withLock { $0.finished } }
    public var discarded: Bool { state.withLock { $0.discarded } }

    public func write(_ data: Data) throws {
        state.withLock { $0.data.append(data) }
    }

    public func finish() throws {
        state.withLock { $0.finished = true }
    }

    public func discard() {
        state.withLock { $0.discarded = true }
    }
}

// The person's daily export and its progress, in memory.
public final class FakeAuditExportSettings: AuditExportSettings, Sendable {
    private let state: Mutex<(setting: AuditExportSetting?, progress: AuditExportProgress)>

    public init(_ setting: AuditExportSetting? = nil, progress: AuditExportProgress = AuditExportProgress()) {
        state = Mutex((setting, progress))
    }

    public var auditExport: AuditExportSetting? {
        state.withLock { $0.setting }
    }

    public func setAuditExport(_ setting: AuditExportSetting?) {
        state.withLock { $0.setting = setting }
    }

    public var auditExportProgress: AuditExportProgress {
        state.withLock { $0.progress }
    }

    public func setAuditExportProgress(_ progress: AuditExportProgress) {
        state.withLock { $0.progress = progress }
    }
}
