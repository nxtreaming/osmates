import Foundation

// The daily export of the trail into a folder, which the person or the organization names (ADR-0196).
public struct AuditExportSetting: Codable, Hashable, Sendable {
    public static let defaultKeep = 30
    public static let keepRange = 1...3650

    // An absolute path.
    public var folder: String
    // The newest exports the folder keeps; older ones OSMates wrote go.
    public var keep: Int

    public init(folder: String, keep: Int = defaultKeep) {
        self.folder = folder
        self.keep = keep
    }

    // `~` and `~/` expanded against `home`; nil for a relative path or one with `..`.
    public static func folder(_ text: String, home: String) -> String? {
        var path = text
        if path == "~" || path.hasPrefix("~/") {
            path = home + path.dropFirst()
        }
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        let standard = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL.path(percentEncoded: false)
        return standard.count > 1 && standard.hasSuffix("/") ? String(standard.dropLast()) : standard
    }

    // The organization's keys win over the person's setting, each on its own.
    public static func effective(person: AuditExportSetting?, managed: ManagedAuditExport) -> AuditExportSetting? {
        guard let folder = managed.folder ?? person?.folder else { return nil }
        return AuditExportSetting(folder: folder, keep: managed.keep ?? person?.keep ?? defaultKeep)
    }
}

// What the organization set for the daily export in OSMates' managed domain (ADR-0195), with `~` expanded.
public struct ManagedAuditExport: Hashable, Sendable {
    public var folder: String?
    public var keep: Int?

    public init(folder: String? = nil, keep: Int? = nil) {
        self.folder = folder
        self.keep = keep
    }

    public init(_ policy: ManagedPolicy, home: String) {
        self.init(
            folder: policy.auditExportFolder.flatMap { AuditExportSetting.folder($0, home: home) },
            keep: policy.auditExportKeep)
    }

    // The keys in force, which the person can't change.
    public var keys: [ManagedKey] {
        [folder.map { _ in ManagedKey.auditExportFolder }, keep.map { _ in ManagedKey.auditExportKeep }].compactMap(
            \.self)
    }
}

// How an export the schedule ran ended.
public struct AuditExportRun: Codable, Hashable, Sendable {
    public enum Outcome: String, Codable, Hashable, Sendable, CaseIterable {
        case exported
        // The edition leaves exports out.
        case refused
        case failed
    }

    public var time: Date
    public var outcome: Outcome
    public var folder: String
    // The file it wrote.
    public var file: String?
    public var records: Int?
    public var chain: AuditChainSummary?
    // Why it was refused or failed.
    public var reason: String?
    // The older exports it removed past the folder's count.
    public var removed: [String]?

    public init(
        time: Date, outcome: Outcome, folder: String, file: String? = nil, records: Int? = nil,
        chain: AuditChainSummary? = nil, reason: String? = nil, removed: [String]? = nil
    ) {
        self.time = time
        self.outcome = outcome
        self.folder = folder
        self.file = file
        self.records = records
        self.chain = chain
        self.reason = reason
        self.removed = removed
    }
}

// What osmatesd keeps between runs: the last run, and where the trail's chain stood at the end of the last export to
// the folder, which the next one goes on from.
public struct AuditExportProgress: Codable, Hashable, Sendable {
    public var last: AuditExportRun?
    public var folder: String?
    public var exported: AuditChainPoint?

    public init(last: AuditExportRun? = nil, folder: String? = nil, exported: AuditChainPoint? = nil) {
        self.last = last
        self.folder = folder
        self.exported = exported
    }

    // A day after the last run, an hour after one that failed, and at once when there is none or the clock went back
    // past it.
    public func due(now: Date, every interval: TimeInterval, retry: TimeInterval) -> Date {
        guard let last else { return now }
        let next = last.time.addingTimeInterval(last.outcome == .failed ? retry : interval)
        return last.time > now ? now : next
    }

    // A folder the person or the organization changed starts again from the trail's first record.
    public func start(in folder: String) -> AuditChainPoint? {
        folder == self.folder ? exported : nil
    }
}

// The schedule as `osmates audit schedule` shows it.
public struct AuditExportScheduleStatus: Codable, Hashable, Sendable {
    // Nil while no folder is set: no export runs.
    public var folder: String?
    public var keep: Int
    // The keys of OSMates' managed domain the organization set for it, which the person can't change.
    public var managed: [ManagedKey]
    public var last: AuditExportRun?
    public var next: Date?

    public init(
        folder: String?, keep: Int, managed: [ManagedKey] = [], last: AuditExportRun? = nil, next: Date? = nil
    ) {
        self.folder = folder
        self.keep = keep
        self.managed = managed
        self.last = last
        self.next = next
    }
}

extension AuditDetail {
    // A daily export: its folder and file, the records it holds and what the chain check found.
    public static func export(_ run: AuditExportRun) -> Detail {
        var detail: Detail = ["folder": AuditValue(run.folder)]
        if let file = run.file {
            detail["file"] = AuditValue(file)
        }
        if let records = run.records {
            detail["records"] = AuditValue(records)
        }
        if let chain = run.chain {
            if let first = chain.first, let last = chain.last {
                detail["first"] = AuditValue(first)
                detail["last"] = AuditValue(last)
            }
            if let hash = chain.hash {
                detail["hash"] = AuditValue(hash)
            }
            detail["problems"] = AuditValue(chain.problems)
            if let problem = chain.problem {
                detail["problem"] = AuditValue(problem.description)
            }
        }
        if let removed = run.removed {
            detail["removed"] = .texts(removed)
        }
        return detail
    }
}
