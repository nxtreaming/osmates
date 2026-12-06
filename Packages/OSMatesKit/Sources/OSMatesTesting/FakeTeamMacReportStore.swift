import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain

// A team's report, state and keys in memory, as FileTeamMacReportStore keeps them in files (ADR-0239).
public final class FakeTeamMacReportStore: TeamMacReportStore {
    private struct State {
        var keys: [AccountTeamID: Data] = [:]
        var pending: TeamMacReport?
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

    public func pending() -> TeamMacReport? {
        held.value.pending
    }

    public func setPending(_ report: TeamMacReport?) {
        held.withLock { $0.pending = report }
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
            if held.pending?.team == team { held.pending = nil }
            if held.state?.team == team { held.state = nil }
        }
    }
}

// Records a test sets, as osmatesd reads them anew for each report.
public final class FakeTeamMacReportSources: TeamMacReportSources {
    private let held: Locked<TeamMacReport.Records>

    public init(_ records: TeamMacReport.Records) {
        held = Locked(records)
    }

    public func set(_ change: (inout TeamMacReport.Records) -> Void) {
        held.withLock { change(&$0) }
    }

    public func records(for team: AccountTeamID, at now: Date) -> TeamMacReport.Records {
        var records = held.value
        records.team = team
        records.now = now
        return records
    }
}
