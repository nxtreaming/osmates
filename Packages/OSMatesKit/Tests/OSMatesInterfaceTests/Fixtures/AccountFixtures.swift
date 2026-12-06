import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// Synthetic accounts and Macs: example.com addresses, made-up team and Mac names, a sample machine ID.
@MainActor
enum AccountFixtures {
    nonisolated static let now = Date(timeIntervalSince1970: 1_800_000_000)
    nonisolated static let held = now.addingTimeInterval(200 * 86_400)

    struct TeamReports: TeamMacReportReading {
        var view: TeamMacReportView

        func teamReport() -> TeamMacReportView { view }
    }

    static func model(
        _ status: AccountStatus, _ entitlement: Entitlement,
        macs: [AccountMac] = [FakeAccountService.thisMac, FakeAccountService.otherMac], team: TeamMacReportView? = nil
    ) async -> AccountModel {
        let service = FakeAccountService(status: status, entitlement: entitlement, macs: macs)
        let model = AccountModel(
            source: service, account: service, teamReports: team.map(TeamReports.init),
            web: FakeWebAuthentication(.open),
            now: { now })
        await model.refresh()
        return model
    }

    // A made-up team, Acme, and the sample report.
    static var teamStates: [(String, AccountStatus, TeamMacReportView)] {
        let team = TeamMacReportSamples.team
        let view = { (state: TeamMacReportState?, kind: TeamMacReportView.Kind) in
            TeamMacReportView(team: team, state: state, report: TeamMacReportSamples.full, kind: kind)
        }
        return [
            ("team-signed-out", FakeAccountService.signedOut, view(nil, .preview)),
            (
                "team-waiting", FakeAccountService.signedIn,
                view(.init(team: team, teamName: "Acme", status: .waiting), .preview)
            ),
            (
                "team-active", FakeAccountService.signedIn,
                view(
                    .init(
                        team: team, teamName: "Acme", status: .active, lastReport: now,
                        sentReport: TeamMacReportSamples.full.id), .sent)
            ),
            (
                "team-no-seat", FakeAccountService.signedIn,
                view(.init(team: team, status: .refused, refusal: .seat), .preview)
            ),
        ]
    }

    static func signedIn(_ change: (inout AccountStatus) -> Void) -> AccountStatus {
        var status = FakeAccountService.signedIn
        change(&status)
        return status
    }

    static var heldOffline: AccountStatus {
        signedIn { $0.thisMac?.offlineUntil = held }
    }

    static var macs: [AccountMac] {
        let attic = AccountMac(
            id: mac("dev_01jbvh7pn9e3sv4bzq4rqk4m01"), name: "Attic", lastSeen: now.addingTimeInterval(-40 * 86_400),
            licensedSince: now.addingTimeInterval(-90 * 86_400), offlineUntil: held)
        let office = AccountMac(
            id: mac("dev_01jbvh7pn9e3sv4bzq4rqk4m02"), name: "Office", lastSeen: now.addingTimeInterval(-3 * 86_400))
        return [FakeAccountService.thisMac, FakeAccountService.otherMac, attic, office]
    }

    static var states: [(String, AccountStatus, Entitlement)] {
        let updates = [
            UpdateWindow(from: now.addingTimeInterval(-65 * 86_400), until: now.addingTimeInterval(300 * 86_400))
        ]
        let renewedLate = [
            UpdateWindow(from: now.addingTimeInterval(-430 * 86_400), until: now.addingTimeInterval(-65 * 86_400)),
            UpdateWindow(from: now.addingTimeInterval(-20 * 86_400), until: now.addingTimeInterval(345 * 86_400)),
        ]
        let confirmed = now.addingTimeInterval(14 * 86_400)
        let pro = Self.pro(validThrough: confirmed, updateWindows: updates)
        let team = Entitlement(
            edition: .team, basis: .account, features: Set(EditionFeature.allCases), validThrough: confirmed)
        let full = signedIn {
            $0.thisMac = nil
            $0.macsInUse = 3
        }
        return [
            ("signed-out", FakeAccountService.signedOut, .free(.account)),
            ("pro", FakeAccountService.signedIn, pro),
            (
                "pro-before-one", FakeAccountService.signedIn,
                Self.pro(validThrough: confirmed, updateWindows: nil, updatesFrom: "1.0.0")
            ),
            ("team", signedIn { $0.teams = ["Acme"] }, team),
            ("signed-in-free", FakeAccountService.signedIn, .free(.account)),
            (
                "renewed-late", FakeAccountService.signedIn,
                Self.pro(validThrough: confirmed, updateWindows: renewedLate)
            ),
            ("held-offline", heldOffline, Self.pro(validThrough: held, updateWindows: updates)),
            ("activated-offline", FakeAccountService.signedOut, Self.pro(validThrough: held, updateWindows: updates)),
            ("ended", FakeAccountService.signedIn, .free(.account, lapse: .ended(on: now))),
            (
                "release-after-updates", FakeAccountService.signedIn,
                .free(.account, lapse: .releaseAfterUpdates(updatesThrough: now))
            ),
            (
                "release-between-updates", FakeAccountService.signedIn,
                .free(
                    .account,
                    lapse: .releaseBetweenUpdates(
                        ended: now.addingTimeInterval(-65 * 86_400), renewed: now.addingTimeInterval(-20 * 86_400)))
            ),
            ("mac-limit", full, .free(.account, lapse: .macLimit(holders: ["Studio", "Attic", "Office"]))),
            (
                "removed", FakeAccountService.signedOut,
                .free(.account, lapse: .removedFromAccount(on: now.addingTimeInterval(-2 * 86_400)))
            ),
            ("locked", FakeAccountService.signedIn, .free(.account, lapse: .accountLocked)),
            (
                "unreachable", signedIn { $0.problem = .unreachable(since: now.addingTimeInterval(-3 * 86_400)) },
                pro
            ),
            ("keychain-unavailable", signedIn { $0.problem = .keychainUnavailable }, pro),
            (
                "revoke-failed",
                AccountStatus(availability: .signedOut, machineID: FakeHostIdentity.sampleID, problem: .revokeFailed),
                .free(.account)
            ),
        ]
    }

    // Pro's own features, since an entitlement with a Team feature is Team.
    static func pro(validThrough: Date, updateWindows: [UpdateWindow]?, updatesFrom: String? = nil) -> Entitlement {
        Entitlement(
            edition: .pro, basis: .account, features: Set(EditionFeature.allCases.filter { $0.edition == .pro }),
            updateWindows: updateWindows, updatesFrom: updatesFrom, validThrough: validThrough)
    }

    private static func mac(_ id: String) -> AccountMacID {
        guard let mac = AccountMacID(id) else { preconditionFailure("A sample Mac's ID.") }
        return mac
    }
}
