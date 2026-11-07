import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// ~/Library/Application Support/OSMates/Reports (ADR-0126 point 10): `outbox/` and `sent/` hold one
// `<kind>-<milliseconds>-<id>.json` per report, made or sent at that time, and `state.json` the round's state. The
// folders are 0700, the files 0600 and written whole beside their name before a rename; nothing is created before the
// first write.
public struct FileReportOutbox: ReportOutbox {
    // A state file past it is not the app's.
    static let stateBytes = 1 << 20

    private let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    public static var standard: FileReportOutbox {
        FileReportOutbox(folder: URL.applicationSupportDirectory.appending(path: "OSMates/Reports"))
    }

    private var outbox: URL { folder.appending(path: "outbox") }
    private var sentFolder: URL { folder.appending(path: "sent") }
    private var stateFile: URL { folder.appending(path: "state.json") }

    public func pending() throws -> [OutboxReport] {
        try reports(in: outbox)
    }

    public func contains(id: UUID) throws -> Bool {
        try files(in: outbox).contains { $0.id == id }
    }

    public func add(_ report: OutboxReport) throws {
        try write(report.data, to: outbox.appending(path: Self.name(report)))
    }

    public func remove(id: UUID) throws {
        for file in try files(in: outbox) where file.id == id {
            try Self.delete(file.url)
        }
    }

    public func markSent(_ id: UUID, at date: Date) throws {
        guard let file = try files(in: outbox).first(where: { $0.id == id }) else { return }
        try Self.makeFolder(sentFolder)
        let sent = sentFolder.appending(path: Self.name(kind: file.kind, date: date, id: id))
        guard rename(file.url.path(percentEncoded: false), sent.path(percentEncoded: false)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let kept = try files(in: sentFolder).sorted { $0.date > $1.date }
        for (index, old) in kept.enumerated()
        where index >= ReportLimits.sent || date.timeIntervalSince(old.date) >= ReportLimits.sentAge {
            try Self.delete(old.url)
        }
    }

    public func sent() throws -> [OutboxReport] {
        try reports(in: sentFolder)
    }

    public func state() throws -> ReporterState {
        guard let data = try Self.read(stateFile, limit: Self.stateBytes) else { return ReporterState() }
        return try JSONDecoder().decode(ReporterState.self, from: data)
    }

    public func setState(_ state: ReporterState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try write(try encoder.encode(state), to: stateFile)
    }

    public func clear(kind: ReportKind) throws {
        for file in try files(in: outbox) where file.kind == kind {
            try Self.delete(file.url)
        }
    }

    // MARK: - Files

    private struct File {
        var url: URL
        var kind: ReportKind
        var date: Date
        var id: UUID
    }

    static func name(_ report: OutboxReport) -> String {
        name(kind: report.kind, date: report.date, id: report.id)
    }

    static func name(kind: ReportKind, date: Date, id: UUID) -> String {
        "\(kind.rawValue)-\(Int64((date.timeIntervalSince1970 * 1000).rounded()))-\(id.uuidString).json"
    }

    // Regular files of the folder whose names the outbox gives; none while the folder doesn't exist.
    private func files(in folder: URL) throws -> [File] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return names.compactMap { name in
            guard name.hasSuffix(".json") else { return nil }
            let parts = name.dropLast(".json".count).split(
                separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let kind = ReportKind(rawValue: String(parts[0])), parts[1].isASCIIDigits(),
                let milliseconds = Int64(parts[1]), let id = UUID(uuidString: String(parts[2]))
            else { return nil }
            return File(
                url: folder.appending(path: name), kind: kind,
                date: Date(timeIntervalSince1970: Double(milliseconds) / 1000), id: id)
        }
    }

    // A file past 64 KiB is read to one byte past, which its check refuses. A link, anything but a regular file and a
    // file gone since the listing are not the outbox's; a regular file that can't be read throws, as a folder that
    // can't be listed does, so Show Reports says so instead of leaving it out (ADR-0126 point 12).
    private func reports(in folder: URL) throws -> [OutboxReport] {
        try files(in: folder).compactMap { file in
            let data: Data?
            do {
                data = try Self.read(file.url, limit: ReportLimits.maximumBytes + 1)
            } catch let error as POSIXError where Self.refusals.contains(error.code) {
                return nil
            }
            return data.map { OutboxReport(id: file.id, kind: file.kind, date: file.date, data: $0) }
        }.sorted { $0.date < $1.date }
    }

    // open's for a link under O_NOFOLLOW and for a socket, and read's for anything else but a regular file.
    private static let refusals: Set<POSIXErrorCode> = [.ELOOP, .EOPNOTSUPP, .EFTYPE]

    // Nil for no file; a link or anything but a regular file is refused. Opened without blocking, as a FIFO's open
    // waits for a writer.
    private static func read(_ url: URL, limit: Int) throws -> Data? {
        let descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EFTYPE) }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return try handle.read(upToCount: limit) ?? Data()
    }

    private func write(_ data: Data, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try Self.makeFolder(parent)
        let temporary = parent.appending(path: ".\(UUID().uuidString).tmp").path(percentEncoded: false)
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary, url.path(percentEncoded: false)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            unlink(temporary)
            throw error
        }
    }

    private static func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private static func delete(_ url: URL) throws {
        guard unlink(url.path(percentEncoded: false)) == 0 || errno == ENOENT else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
