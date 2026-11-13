import Foundation
import OSMatesDomain

// The person's daily export and where the last one left the chain, which osmatesd keeps (ADR-0196).
public protocol AuditExportSettings: Sendable {
    var auditExport: AuditExportSetting? { get }
    func setAuditExport(_ setting: AuditExportSetting?)
    var auditExportProgress: AuditExportProgress { get }
    func setAuditExportProgress(_ progress: AuditExportProgress)
}

// The schedule, for the app and the command line only.
public protocol AuditExportService: Sendable {
    func auditExportSchedule() async throws -> AuditExportScheduleStatus
    func changeAuditExportSchedule(_ change: AuditExportChange) async throws -> AuditExportScheduleStatus
}

// What the person changes: a folder, how many exports it keeps, or the schedule off.
public struct AuditExportChange: Codable, Hashable, Sendable {
    // An absolute path.
    public var folder: String?
    public var keep: Int?
    public var off: Bool

    public init(folder: String? = nil, keep: Int? = nil, off: Bool = false) {
        self.folder = folder
        self.keep = keep
        self.off = off
    }
}
