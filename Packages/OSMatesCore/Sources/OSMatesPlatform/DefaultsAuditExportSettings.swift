import Foundation
import OSMatesApplication
import OSMatesDomain

// The person's daily export and its progress in osmatesd's own defaults, each one JSON value: one that cannot be read
// is no setting, and no progress, so the next export starts from the trail's first record (ADR-0196).
extension DefaultsLibrarySettings: AuditExportSettings {
    public static let auditExportKey = "AuditExport"
    public static let auditExportProgressKey = "AuditExportProgress"

    public var auditExport: AuditExportSetting? {
        value(forKey: Self.auditExportKey)
    }

    public func setAuditExport(_ setting: AuditExportSetting?) {
        set(setting, forKey: Self.auditExportKey)
    }

    public var auditExportProgress: AuditExportProgress {
        value(forKey: Self.auditExportProgressKey) ?? AuditExportProgress()
    }

    public func setAuditExportProgress(_ progress: AuditExportProgress) {
        set(progress, forKey: Self.auditExportProgressKey)
    }

    private func value<Value: Decodable>(forKey key: String) -> Value? {
        guard let data = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    private func set(_ value: (some Encodable)?, forKey key: String) {
        guard let value else {
            defaults?.removeObject(forKey: key)
            return
        }
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults?.set(data, forKey: key)
    }
}
