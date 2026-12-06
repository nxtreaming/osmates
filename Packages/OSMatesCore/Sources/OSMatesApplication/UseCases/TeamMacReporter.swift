import CryptoKit
import Foundation
import OSMatesDomain

// What the official account calls to send a Mac's report to its team, and what Settings and the command line read. The
// report is built and kept here, under MIT; the private package only carries it (ADR-0239 point 13).
public protocol TeamMacReporting: TeamMacReportReading {
    func namedTeam() async throws -> AccountTeamID?
    // A new report from this Mac's records now, only for the team that approved this install. It replaces the kept
    // report, and is what goes.
    func prepare(for team: AccountTeamID) async throws -> TeamMacReport
    // The kept report while the service hasn't taken it, exactly as it goes.
    func pending() async throws -> TeamMacReport?
    func state() async throws -> TeamMacReportState?
    // The service's standing for the team, after a request, a status or a report. Removed forgets the team's key and
    // report, and the install asks the team again only after the next sign-in.
    func answered(_ answer: TeamMacAnswer, for team: AccountTeamID, named name: String?) async throws
    func refused(_ refusal: TeamMacReportState.Refusal, for team: AccountTeamID, named name: String?) async throws
    // The install stopped reporting to the team, as it withdrew or the key no longer names it: its key, report and
    // state go.
    func withdrew(from team: AccountTeamID) async throws
    // The report and the state go, and each team's key stays.
    func signedOut() async throws
}

// What the service answered: `waiting`, `active` or `removed`, and when to report next.
public struct TeamMacAnswer: Hashable, Sendable {
    public var status: TeamMacReportState.Status
    public var nextReportAfter: TimeInterval?
    // The report the service took, by its `id`.
    public var sent: String?
    // The notice the request carried.
    public var noticeVersion: String?

    public init(
        status: TeamMacReportState.Status, nextReportAfter: TimeInterval? = nil, sent: String? = nil,
        noticeVersion: String? = nil
    ) {
        self.status = status
        self.nextReportAfter = nextReportAfter
        self.sent = sent
        self.noticeVersion = noticeVersion
    }
}

public enum TeamMacReporterProblem: Error, Hashable, Sendable, CustomStringConvertible {
    // osmatesd hasn't connected the reporter's sources yet.
    case notReady
    // The service last said the team hasn't approved this install, or it isn't this team's.
    case notApproved

    public var description: String {
        switch self {
        case .notReady: "osmatesd isn't ready to make a report to the team yet."
        case .notApproved: "The team hasn't approved this Mac's report."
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

    public func namedTeam() async throws -> AccountTeamID? {
        guard let sources else { throw TeamMacReporterProblem.notReady }
        return try await sources.namedTeam()
    }

    public func prepare(for team: AccountTeamID) async throws -> TeamMacReport {
        guard let state = try store.state(), state.team == team, state.isApproved else {
            throw TeamMacReporterProblem.notApproved
        }
        let report = try await make(key: try store.key(for: team))
        try store.setReport(report)
        return report
    }

    public func pending() throws -> TeamMacReport? {
        guard let report = try store.report(), report.id != (try store.state())?.sentReport else { return nil }
        return report
    }

    public func state() throws -> TeamMacReportState? {
        try store.state()
    }

    // The kept report while it is the named team's, else one made now that is neither kept nor sent. A preview's
    // machine IDs come from a key of its own, so it writes no team's key.
    public func teamReport() async throws -> TeamMacReportView {
        let team = try? await namedTeam()
        let state = try store.state()
        if let team, let state, state.team == team, let report = try store.report() {
            return TeamMacReportView(
                team: team, state: state, report: report, kind: report.id == state.sentReport ? .sent : .pending)
        }
        guard let team else { return TeamMacReportView(state: state) }
        let preview = try? await make(key: SymmetricKey(size: .bits256))
        return TeamMacReportView(team: team, state: state, report: preview, kind: .preview)
    }

    public func answered(_ answer: TeamMacAnswer, for team: AccountTeamID, named name: String?) throws {
        let earlier = try held(for: team)
        if answer.status == .removed {
            try store.forget(team)
            try store.setState(
                TeamMacReportState(
                    team: team, teamName: name ?? earlier?.teamName, status: .removed,
                    noticeVersion: earlier?.noticeVersion))
            return
        }
        let time = now()
        var state = earlier ?? TeamMacReportState(team: team, status: answer.status)
        state.status = answer.status
        state.refusal = nil
        state.teamName = name.map { String($0.prefix(100)) } ?? state.teamName
        state.noticeVersion = answer.noticeVersion ?? state.noticeVersion
        if let sent = answer.sent, try store.report()?.id == sent {
            state.sentReport = sent
            state.lastReport = MachineConfiguration.wholeSeconds(time)
        }
        state.nextReport = answer.nextReportAfter.map { after in
            let held = min(max(after, Self.nextReport.lowerBound), Self.nextReport.upperBound)
            return MachineConfiguration.wholeSeconds(time.addingTimeInterval(held))
        }
        try store.setState(state)
    }

    public func refused(_ refusal: TeamMacReportState.Refusal, for team: AccountTeamID, named name: String?) throws {
        var state = try held(for: team) ?? TeamMacReportState(team: team, status: .refused)
        state.status = .refused
        state.refusal = refusal
        state.teamName = name.map { String($0.prefix(100)) } ?? state.teamName
        state.nextReport = nil
        try store.setState(state)
    }

    public func withdrew(from team: AccountTeamID) throws {
        try store.forget(team)
    }

    public func signedOut() throws {
        try store.setReport(nil)
        try store.setState(nil)
    }

    // The team's state; another team's goes with its report and its key, which that team alone was to get.
    private func held(for team: AccountTeamID) throws -> TeamMacReportState? {
        guard let state = try store.state() else { return nil }
        guard state.team == team else {
            try store.forget(state.team)
            return nil
        }
        return state
    }

    private func make(key: SymmetricKey) async throws -> TeamMacReport {
        guard let sources else { throw TeamMacReporterProblem.notReady }
        let report = TeamMacReport.make(from: try await sources.records(at: now()), key: key)
        try report.check()
        return report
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

    public func namedTeam() async throws -> AccountTeamID? {
        try await policy.managedPolicy().organizationTeam
    }

    public func records(at now: Date) async throws -> TeamMacReport.Records {
        TeamMacReport.Records(
            now: now, build: build, entitlement: try await edition.entitlement(), host: host.facts(),
            libraryFree: await libraryFree(), secureEnclave: secureEnclave, policy: try await policy.managedPolicy(),
            auditExport: try? await auditExport.auditExportSchedule(), machines: try await machines())
    }
}
