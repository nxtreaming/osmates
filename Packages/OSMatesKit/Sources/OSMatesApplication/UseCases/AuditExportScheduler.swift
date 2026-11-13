import Foundation
import OSMatesDomain

// osmatesd's daily export into the folder the person or the organization names, keeping the newest exports there
// (ADR-0196). Each export goes on from where the last one into the same folder ended, so the folder's exports chain
// to each other as the trail's records do.
public actor AuditExportScheduler: AuditExportService {
    public struct Timing: Sendable {
        public var interval: Duration
        // After a run that failed, as when the folder's volume is not attached.
        public var retry: Duration
        // At most this long between looks at the settings, which a configuration profile changes unannounced.
        public var check: Duration
        // Before the first look, while the trail opens.
        public var delay: Duration

        public init(
            interval: Duration = .seconds(24 * 60 * 60), retry: Duration = .seconds(60 * 60),
            check: Duration = .seconds(60 * 60), delay: Duration = .seconds(60)
        ) {
            self.interval = interval
            self.retry = retry
            self.check = check
            self.delay = delay
        }
    }

    private let exporter: AuditExporter
    private let files: any AuditExportFiles
    private let settings: any AuditExportSettings
    // The one policy service, whose keys win over the person's setting.
    private let policy: any ManagedPolicySource
    // Against which a managed folder's `~` is expanded.
    private let home: String
    private let editions: any EditionSource
    private let recorder: (any AuditRecorder)?
    // Folders an export may not go in: OSMates' own.
    private let forbidden: [String]
    private let timing: Timing
    private let clock: any Clock<Duration>
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private var loop: Task<Void, Never>?
    // The wait between two looks, which a change of the person's setting cuts short.
    private var napping: Task<Void, Never>?
    private var woken = false
    private var exporting = false

    public init(
        exporter: AuditExporter, files: any AuditExportFiles, settings: any AuditExportSettings,
        policy: any ManagedPolicySource, home: String, editions: any EditionSource,
        recorder: (any AuditRecorder)? = nil, forbidden: [String] = [], timing: Timing = Timing(),
        clock: any Clock<Duration> = ContinuousClock(), now: @escaping @Sendable () -> Date = { .now },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.exporter = exporter
        self.files = files
        self.settings = settings
        self.policy = policy
        self.home = home
        self.editions = editions
        self.recorder = recorder
        self.forbidden = forbidden.map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        self.timing = timing
        self.clock = clock
        self.now = now
        self.log = log
    }

    public func start() {
        stop()
        loop = Task {
            await nap(for: timing.delay)
            while !Task.isCancelled {
                await nap(for: await tick())
            }
        }
    }

    public func stop() {
        loop?.cancel()
        napping?.cancel()
        loop = nil
    }

    private func nap(for wait: Duration) async {
        guard !woken else {
            woken = false
            return
        }
        let clock = clock
        let task = Task { _ = try? await clock.sleep(for: wait) }
        napping = task
        await task.value
        woken = false
    }

    // An export under way goes on; the next look comes at once after it.
    private func wake() {
        woken = true
        napping?.cancel()
    }

    // Runs an export when one is due, and says how long to wait before looking again.
    func tick() async -> Duration {
        let managed: ManagedAuditExport
        do {
            managed = try await self.managed()
        } catch {
            log("The organization's policy could not be read, so no audit export runs until it can: \(error)")
            return timing.retry
        }
        guard let setting = AuditExportSetting.effective(person: settings.auditExport, managed: managed) else {
            return timing.check
        }
        let due = due(for: setting)
        let left = due.timeIntervalSince(now())
        guard left <= 0 else { return min(timing.check, .seconds(left)) }
        await run(setting)
        return min(timing.check, timing.interval)
    }

    private func managed() async throws -> ManagedAuditExport {
        ManagedAuditExport(try await policy.managedPolicy(), home: home)
    }

    private func due(for setting: AuditExportSetting) -> Date {
        let progress = settings.auditExportProgress
        guard progress.last?.folder == setting.folder else { return now() }
        return progress.due(
            now: now(), every: timing.interval / .seconds(1), retry: timing.retry / .seconds(1))
    }

    // One export into the folder, the oldest exports past the folder's count removed, and the run recorded.
    func run(_ setting: AuditExportSetting) async {
        guard !exporting else { return }
        exporting = true
        defer { exporting = false }
        let started = now()
        var progress = settings.auditExportProgress
        var run: AuditExportRun
        do {
            try await editions.require(.auditExport, .keep)
            // A profile's folder too: OSMates' own takes no export.
            if let own = forbidden.first(where: { setting.folder == $0 || setting.folder.hasPrefix($0 + "/") }) {
                throw ServiceError.invalidInput("\(setting.folder) is in \(own), which OSMates keeps for itself.")
            }
            let after = progress.start(in: setting.folder)
            let writer = try files.create(AuditExport.name(at: started), in: setting.folder, unique: true)
            let result = try await exporter.export(AuditExportRequest(until: started, after: after), to: writer)
            run = AuditExportRun(
                time: started, outcome: .exported, folder: setting.folder,
                file: (result.file as NSString).lastPathComponent, records: result.records, chain: result.chain)
            progress.folder = setting.folder
            progress.exported = result.chain.end ?? after
            do {
                let removed = try prune(setting)
                run.removed = removed.isEmpty ? nil : removed
            } catch {
                log("The older audit exports in \(setting.folder) could not be removed: \(error)")
            }
            if result.chain.problems > 0 {
                log("The audit export \(result.file) found \(result.chain.problems) problems in the trail's chain")
            }
        } catch let error as ServiceError {
            if case .editionRequired = error {
                run = AuditExportRun(
                    time: started, outcome: .refused, folder: setting.folder,
                    reason: error.explanation.problem.description)
            } else {
                run = AuditExportRun(
                    time: started, outcome: .failed, folder: setting.folder, reason: String(describing: error))
                log("The audit export to \(setting.folder) failed: \(error)")
            }
        } catch {
            run = AuditExportRun(
                time: started, outcome: .failed, folder: setting.folder, reason: String(describing: error))
            log("The audit export to \(setting.folder) failed: \(error)")
        }
        progress.last = run
        settings.setAuditExportProgress(progress)
        recorder?.note(.auditExport(run))
    }

    // The newest `keep` exports stay; only names an export takes are touched.
    private func prune(_ setting: AuditExportSetting) throws -> [String] {
        let exports = AuditExport.ordered(try files.exports(in: setting.folder).filter(AuditExport.isExport))
        let old = exports.dropLast(setting.keep)
        var removed: [String] = []
        for name in old {
            try files.remove(name, in: setting.folder)
            removed.append(name)
        }
        return removed
    }

    // MARK: - The person's requests

    public func auditExportSchedule() async throws -> AuditExportScheduleStatus {
        let managed = try await managed()
        let person = settings.auditExport
        let effective = AuditExportSetting.effective(person: person, managed: managed)
        return AuditExportScheduleStatus(
            folder: effective?.folder, keep: effective?.keep ?? person?.keep ?? AuditExportSetting.defaultKeep,
            managed: managed.keys, last: settings.auditExportProgress.last,
            next: effective.map { due(for: $0) })
    }

    // Turning it off needs no edition; a folder or a count does. What the organization set, the person can't change.
    public func changeAuditExportSchedule(_ change: AuditExportChange) async throws -> AuditExportScheduleStatus {
        let managed = try await managed()
        let person = settings.auditExport
        if change.off || change.folder != nil, managed.folder != nil {
            throw ServiceError.managedByOrganization(ManagedRefusal(.auditExportFolder))
        }
        if change.keep != nil, managed.keep != nil {
            throw ServiceError.managedByOrganization(ManagedRefusal(.auditExportKeep))
        }
        if change.off {
            settings.setAuditExport(nil)
            return try await auditExportSchedule()
        }
        try await editions.require(.auditExport, .add)
        if let keep = change.keep, !AuditExportSetting.keepRange.contains(keep) {
            throw ServiceError.invalidInput(
                "An export folder keeps \(AuditExportSetting.keepRange.lowerBound) to "
                    + "\(AuditExportSetting.keepRange.upperBound) exports.")
        }
        var folder = person?.folder
        if let given = change.folder {
            guard given.hasPrefix("/"), let path = AuditExportSetting.folder(given, home: "/") else {
                throw ServiceError.invalidInput("\(given) is not an absolute path.")
            }
            if let own = forbidden.first(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                throw ServiceError.invalidInput("\(path) is in \(own), which OSMates keeps for itself.")
            }
            folder = path
        }
        guard let folder else { throw ServiceError.invalidInput("Name the folder the daily export goes to.") }
        settings.setAuditExport(
            AuditExportSetting(folder: folder, keep: change.keep ?? person?.keep ?? AuditExportSetting.defaultKeep))
        wake()
        return try await auditExportSchedule()
    }
}
