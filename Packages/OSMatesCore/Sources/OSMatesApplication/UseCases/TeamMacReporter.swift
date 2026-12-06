import CryptoKit
import Foundation
import OSMatesDomain

// What the official account calls to send a Mac's report to its team, and what Settings and the command line read. The
// report is built and kept here, under MIT; the private package only carries it (ADR-0239 point 13).
public protocol TeamMacReporting: Sendable {
    // A new report for the team from this Mac's records now. It replaces the pending report until it is sent.
    func prepare(for team: AccountTeamID) async throws -> TeamMacReport
    // The report waiting to be sent, exactly as it goes.
    func pending() async throws -> TeamMacReport?
    func state() async throws -> TeamMacReportState?
    // The service's answer to the team's request or report: `sent` names the report it took, which is no longer
    // pending, and `removed` forgets the team.
    func answered(
        _ status: TeamMacReportState.Status, for team: AccountTeamID, nextReportAfter: TimeInterval?, sent: String?
    ) async throws
    // The person signed out: the pending report and the state go, and each team's key stays.
    func signedOut() async throws
}

public enum TeamMacReporterProblem: Error, Hashable, Sendable, CustomStringConvertible {
    // osmatesd hasn't connected the reporter's sources yet.
    case notReady

    public var description: String {
        switch self {
        case .notReady: "osmatesd isn't ready to make a report to the team yet."
        }
    }
}

public actor TeamMacReporter: TeamMacReporting {
    // The service's next_report_after, from an hour to a day (ADR-0239 point 11).
    public static let nextReport: ClosedRange<TimeInterval> = 3600...86400

    private let store: any TeamMacReportStore
    private let now: @Sendable () -> Date
    private var sources: (any TeamMacReportSources)?

    public init(
        store: any TeamMacReportStore, sources: (any TeamMacReportSources)? = nil,
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.store = store
        self.sources = sources
        self.now = now
    }

    // osmatesd composes the account before the library's and the policy's services exist.
    public func connect(_ sources: any TeamMacReportSources) {
        self.sources = sources
    }

    public func prepare(for team: AccountTeamID) async throws -> TeamMacReport {
        guard let sources else { throw TeamMacReporterProblem.notReady }
        let records = try await sources.records(for: team, at: now())
        let report = TeamMacReport.make(from: records, key: try store.key(for: team))
        try report.check()
        try store.setPending(report)
        if try store.state()?.team != team {
            try store.setState(TeamMacReportState(team: team, status: .waiting))
        }
        return report
    }

    public func pending() throws -> TeamMacReport? {
        try store.pending()
    }

    public func state() throws -> TeamMacReportState? {
        try store.state()
    }

    public func answered(
        _ status: TeamMacReportState.Status, for team: AccountTeamID, nextReportAfter: TimeInterval?, sent: String?
    ) throws {
        if status == .removed {
            try store.forget(team)
            return
        }
        let time = now()
        var state =
            try store.state().flatMap { $0.team == team ? $0 : nil } ?? TeamMacReportState(team: team, status: status)
        state.status = status
        if let sent, let pending = try store.pending(), pending.team == team, pending.id == sent {
            try store.setPending(nil)
            state.lastReport = MachineConfiguration.wholeSeconds(time)
        }
        state.nextReport = nextReportAfter.map { after in
            let held = min(max(after, Self.nextReport.lowerBound), Self.nextReport.upperBound)
            return MachineConfiguration.wholeSeconds(time.addingTimeInterval(held))
        }
        try store.setState(state)
    }

    public func signedOut() throws {
        try store.setPending(nil)
        try store.setState(nil)
    }
}

// osmatesd's records: the library's machines, the organization's policy, the audit export's schedule, the edition and
// the Mac.
public struct TeamMacReportInputs: TeamMacReportSources {
    public var build: EditionBuild
    public var edition: any EditionSource
    public var policy: any ManagedPolicySource
    public var host: any HostFacts
    public var auditExport: any AuditExportService
    public var secureEnclave: Bool
    public var machines: @Sendable () async throws -> [MachineConfiguration]
    public var libraryFree: @Sendable () async -> UInt64?

    public init(
        build: EditionBuild, edition: any EditionSource, policy: any ManagedPolicySource, host: any HostFacts,
        auditExport: any AuditExportService, secureEnclave: Bool,
        machines: @escaping @Sendable () async throws -> [MachineConfiguration],
        libraryFree: @escaping @Sendable () async -> UInt64?
    ) {
        self.build = build
        self.edition = edition
        self.policy = policy
        self.host = host
        self.auditExport = auditExport
        self.secureEnclave = secureEnclave
        self.machines = machines
        self.libraryFree = libraryFree
    }

    public func records(for team: AccountTeamID, at now: Date) async throws -> TeamMacReport.Records {
        TeamMacReport.Records(
            team: team, now: now, build: build, entitlement: try await edition.entitlement(), host: host.facts(),
            libraryFree: await libraryFree(), secureEnclave: secureEnclave, policy: try await policy.managedPolicy(),
            auditExport: try? await auditExport.auditExportSchedule(), machines: try await machines())
    }
}
