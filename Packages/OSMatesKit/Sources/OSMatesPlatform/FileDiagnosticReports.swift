import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain

// macOS's report folders: the person's, with its Retired, and the system's, which the admin group reads
// (ADR-0100 point 5). The collector opens files on the Mac only here.
public struct FileDiagnosticReports: DiagnosticReports {
    public static let extensions: Set<String> = ["ips", "panic", "diag"]

    private let user: URL
    private let system: URL

    public init(user: URL, system: URL) {
        self.user = user
        self.system = system
    }

    public static var standard: FileDiagnosticReports {
        FileDiagnosticReports(
            user: FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/DiagnosticReports"),
            system: URL(filePath: "/Library/Logs/DiagnosticReports"))
    }

    // A folder with `user/` and `system/`, as DiagnosticsUITests and FileDiagnosticReportsTests lay them out.
    public init(testFolder: URL) {
        self.init(user: testFolder.appending(path: "user"), system: testFolder.appending(path: "system"))
    }

    // What the app and the command line read: in Debug builds the folder OSMATES_TEST_DIAGNOSTIC_REPORTS names, for
    // DiagnosticsUITests.
    public static var forThisBuild: FileDiagnosticReports {
        #if DEBUG
            if let folder = ProcessInfo.processInfo.environment["OSMATES_TEST_DIAGNOSTIC_REPORTS"] {
                return FileDiagnosticReports(testFolder: URL(filePath: folder))
            }
        #endif
        return .standard
    }

    public func list(changedSince date: Date) -> DiagnosticReportListing {
        var listing = DiagnosticReportListing()
        for (folder, url, retired) in [
            (DiagnosticReportFile.Folder.user, user, true), (.system, system, false),
        ] {
            do {
                listing.files += try files(in: url, folder: folder, prefix: "", since: date)
                let retiredFolder = url.appending(path: "Retired")
                if retired, FileManager.default.fileExists(atPath: retiredFolder.path(percentEncoded: false)) {
                    listing.files += try files(in: retiredFolder, folder: folder, prefix: "Retired/", since: date)
                }
            } catch {
                listing.unreadable[folder] = Self.reason(error)
            }
        }
        return listing
    }

    // Regular files with a report's extension, no links.
    private func files(in url: URL, folder: DiagnosticReportFile.Folder, prefix: String, since date: Date) throws
        -> [DiagnosticReportFile]
    {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        return try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ).compactMap { file in
            guard Self.extensions.contains(file.pathExtension),
                let values = try? file.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true,
                values.isRegularFile == true, let modified = values.contentModificationDate, modified >= date
            else { return nil }
            return DiagnosticReportFile(
                folder: folder, name: prefix + file.lastPathComponent, modified: modified, size: values.fileSize ?? 0)
        }
    }

    public func read(_ file: DiagnosticReportFile, limit: Int) throws -> String {
        let (handle, size) = try opened(file)
        guard size <= off_t(limit) else { throw DiagnosticReportsError.tooLarge(limit: limit) }
        return String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
    }

    public func head(_ file: DiagnosticReportFile, limit: Int) throws -> DiagnosticReportHead {
        let (handle, size) = try opened(file)
        let data = try handle.read(upToCount: limit) ?? Data()
        return DiagnosticReportHead(text: String(decoding: data, as: UTF8.self), goesOn: off_t(data.count) < size)
    }

    // A regular file, not a link, with its size.
    private func opened(_ file: DiagnosticReportFile) throws -> (FileHandle, off_t) {
        let folder = file.folder == .user ? user : system
        let path = folder.appending(path: file.name).path(percentEncoded: false)
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard status.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EFTYPE) }
        return (handle, status.st_size)
    }

    static func reason(_ error: any Error) -> String {
        let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
        if let underlying, underlying.domain == NSPOSIXErrorDomain {
            return String(cString: strerror(Int32(underlying.code)))
        }
        if let posix = error as? POSIXError {
            return String(cString: strerror(posix.code.rawValue))
        }
        return (error as NSError).localizedDescription
    }
}

public enum DiagnosticReportsError: Error, Hashable, Sendable, CustomStringConvertible {
    case tooLarge(limit: Int)

    public var description: String {
        switch self {
        case .tooLarge(let limit): "it is larger than \(limit >> 20) MiB"
        }
    }
}
