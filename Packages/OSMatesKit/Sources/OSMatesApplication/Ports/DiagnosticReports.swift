import Foundation
import OSMatesDomain

// macOS's report folders: the person's and the system's (ADR-0100 point 5).
public protocol DiagnosticReports: Sendable {
    func list(changedSince date: Date) -> DiagnosticReportListing
    // Refuses a file over `limit` bytes.
    func read(_ file: DiagnosticReportFile, limit: Int) throws -> String
}

public struct DiagnosticReportFile: Hashable, Sendable {
    public enum Folder: String, Hashable, Sendable {
        case user
        case system
    }

    public var folder: Folder
    public var name: String
    public var modified: Date
    public var size: Int

    public init(folder: Folder, name: String, modified: Date, size: Int) {
        self.folder = folder
        self.name = name
        self.modified = modified
        self.size = size
    }
}

public struct DiagnosticReportListing: Hashable, Sendable {
    public var files: [DiagnosticReportFile]
    // A folder that could not be read, and why.
    public var unreadable: [DiagnosticReportFile.Folder: String]

    public init(files: [DiagnosticReportFile] = [], unreadable: [DiagnosticReportFile.Folder: String] = [:]) {
        self.files = files
        self.unreadable = unreadable
    }
}
