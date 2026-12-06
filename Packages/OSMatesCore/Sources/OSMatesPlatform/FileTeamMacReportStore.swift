import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// ~/Library/Application Support/OSMates/TeamReport, 0700: `report.json`, the pending report; `state.json`; and
// `<team>.key`, each team's 32 bytes. Each file is 0600, written whole beside its name and renamed over it, and a link
// is never followed (ADR-0239 point 8).
public struct FileTeamMacReportStore: TeamMacReportStore {
    public static let defaultFolder = URL.applicationSupportDirectory.appending(
        path: "OSMates/TeamReport", directoryHint: .isDirectory)
    static let keyBytes = 32
    static let stateBytes = 4096

    public let folder: URL

    public init(folder: URL = Self.defaultFolder) {
        self.folder = folder
    }

    var reportFile: URL { folder.appending(path: "report.json") }
    var stateFile: URL { folder.appending(path: "state.json") }

    func keyFile(_ team: AccountTeamID) -> URL {
        folder.appending(path: "\(team.rawValue).key")
    }

    public func key(for team: AccountTeamID) throws -> SymmetricKey {
        let file = keyFile(team)
        if let data = try Self.read(file, upTo: Self.keyBytes + 1) {
            if data.count == Self.keyBytes { return SymmetricKey(data: data) }
            try Self.delete(file)
        }
        let key = SymmetricKey(size: .bits256)
        try write(key.withUnsafeBytes { Data($0) }, to: file)
        return key
    }

    public func pending() throws -> TeamMacReport? {
        guard let data = try Self.read(reportFile, upTo: TeamMacReport.maximumBytes + 1) else { return nil }
        guard let report = try? TeamMacReport.decode(data) else {
            try Self.delete(reportFile)
            return nil
        }
        return report
    }

    public func setPending(_ report: TeamMacReport?) throws {
        guard let report else { return try Self.delete(reportFile) }
        try write(try report.encoded(), to: reportFile)
    }

    public func state() throws -> TeamMacReportState? {
        guard let data = try Self.read(stateFile, upTo: Self.stateBytes) else { return nil }
        guard let state = try? JSONDecoder().decode(TeamMacReportState.self, from: data) else {
            try Self.delete(stateFile)
            return nil
        }
        return state
    }

    public func setState(_ state: TeamMacReportState?) throws {
        guard let state else { return try Self.delete(stateFile) }
        try write(try JSONEncoder.sorted().encode(state), to: stateFile)
    }

    public func forget(_ team: AccountTeamID) throws {
        try Self.delete(keyFile(team))
        if try pending()?.team == team {
            try Self.delete(reportFile)
        }
        if try state()?.team == team {
            try Self.delete(stateFile)
        }
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = folder.appending(path: ".\(url.lastPathComponent).\(UUID().uuidString)").path(
            percentEncoded: false)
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

    // Nil when there is no file; a link or a file past the size is refused.
    static func read(_ url: URL, upTo limit: Int) throws -> Data? {
        let descriptor = open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let data = try handle.read(upToCount: limit) ?? Data()
        return data.count < limit ? data : nil
    }

    static func delete(_ url: URL) throws {
        guard unlink(url.path(percentEncoded: false)) == 0 || errno == ENOENT else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
