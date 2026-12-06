import CryptoKit
import Foundation
import OSMatesDomain

// Where an install keeps its last report to its team, each team's HMAC key and where it stands with the team: the
// person's files, 0600 in a 0700 folder (ADR-0239 point 8).
public protocol TeamMacReportStore: Sendable {
    // Made of 32 random bytes the first time a team's key is asked for, then the same across sign-ins.
    func key(for team: AccountTeamID) throws -> SymmetricKey
    // The last report made, sent or not. A file that isn't exactly a report OSMates wrote is deleted and reads as none.
    func report() throws -> TeamMacReport?
    func setReport(_ report: TeamMacReport?) throws
    func state() throws -> TeamMacReportState?
    func setState(_ state: TeamMacReportState?) throws
    // The team's key, and the report and the state unless the state is another team's.
    func forget(_ team: AccountTeamID) throws
}

// What a report is built from in osmatesd, read anew for each report.
public protocol TeamMacReportSources: Sendable {
    // The team the organization's OrganizationTeam names; nil when it names none.
    func namedTeam() async throws -> AccountTeamID?
    func records(at now: Date) async throws -> TeamMacReport.Records
}

// What the app and the command line read of the report to the team, over osmatesd (ADR-0239 point 15).
public protocol TeamMacReportReading: Sendable {
    func teamReport() async throws -> TeamMacReportView
}
