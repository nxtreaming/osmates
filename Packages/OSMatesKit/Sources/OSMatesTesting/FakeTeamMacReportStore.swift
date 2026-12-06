import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain

// A team's report, state and keys in memory, as FileTeamMacReportStore keeps them in files (ADR-0239).
public final class FakeTeamMacReportStore: TeamMacReportStore {
    private struct State {
        var keys: [AccountTeamID: Data] = [:]
        var report: TeamMacReport?
        var state: TeamMacReportState?
    }

    private let held = Locked(State())

    public init() {}

    public var keys: [AccountTeamID] {
        Array(held.value.keys.keys)
    }

    public func key(for team: AccountTeamID) -> SymmetricKey {
        held.withLock { held in
            if let key = held.keys[team] { return SymmetricKey(data: key) }
            let key = SymmetricKey(size: .bits256)
            held.keys[team] = key.withUnsafeBytes { Data($0) }
            return key
        }
    }

    public func report() -> TeamMacReport? {
        held.value.report
    }

    public func setReport(_ report: TeamMacReport?) {
        held.withLock { $0.report = report }
    }

    public func state() -> TeamMacReportState? {
        held.value.state
    }

    public func setState(_ state: TeamMacReportState?) {
        held.withLock { $0.state = state }
    }

    public func forget(_ team: AccountTeamID) {
        held.withLock { held in
            held.keys[team] = nil
            guard held.state.map({ $0.team == team }) ?? true else { return }
            held.report = nil
            held.state = nil
        }
    }
}

// Records and a named team a test sets, as osmatesd reads them anew for each report.
public final class FakeTeamMacReportSources: TeamMacReportSources {
    private let held: Locked<(records: TeamMacReport.Records, team: AccountTeamID?)>

    public init(_ records: TeamMacReport.Records, team: AccountTeamID? = TeamMacReportSamples.team) {
        held = Locked((records, team))
    }

    public func set(_ change: (inout TeamMacReport.Records) -> Void) {
        held.withLock { change(&$0.records) }
    }

    public func name(_ team: AccountTeamID?) {
        held.withLock { $0.team = team }
    }

    public func namedTeam() -> AccountTeamID? {
        held.value.team
    }

    public func records(at now: Date) -> TeamMacReport.Records {
        var records = held.value.records
        records.now = now
        return records
    }
}
