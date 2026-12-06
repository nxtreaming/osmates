import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Testing

// `osmates account` names the team the organization asks this Mac to report to and where the Mac stands with it, and
// `osmates account report` prints the report exactly as it goes (ADR-0239 points 4 and 15).
@Suite(.timeLimit(.minutes(1))) struct TeamReportTextTests {
    struct Reports: TeamMacReportReading {
        var view: TeamMacReportView

        func teamReport() -> TeamMacReportView { view }
    }

    static let team = TeamMacReportSamples.team

    static func view(_ state: TeamMacReportState?, kind: TeamMacReportView.Kind = .sent) -> TeamMacReportView {
        TeamMacReportView(team: team, state: state, report: TeamMacReportSamples.full, kind: kind)
    }

    static func lines(_ view: TeamMacReportView, _ status: AccountStatus = FakeAccountService.signedIn) -> [String] {
        AccountText.lines(AccountOverview(account: status, entitlement: .free(.account), team: view))
    }

    @Test func eachStandingHasItsLine() {
        let day = Date(timeIntervalSince1970: 1_796_600_000)
        let cases: [(TeamMacReportState?, String)] = [
            (nil, "Your organization asks this Mac to report to its team at the next check."),
            (
                .init(team: Self.team, teamName: "Acme", status: .waiting),
                "Reports to Acme: waiting for your team's approval."
            ),
            (.init(team: Self.team, teamName: "Acme", status: .active), "Reports to Acme. Last report: not yet"),
            (
                .init(team: Self.team, teamName: "Acme", status: .active, lastReport: day),
                "Reports to Acme. Last report: 2026-12-06"
            ),
            (
                .init(team: Self.team, teamName: "Acme", status: .removed),
                "Acme removed this Mac from its Macs. It asks again after the next sign-in."
            ),
            (
                .init(team: Self.team, status: .refused, refusal: .service),
                "The account service doesn't take reports from Macs yet."
            ),
            (.init(team: Self.team, status: .refused, refusal: .team), "Your team doesn't take reports from its Macs."),
            (
                .init(team: Self.team, status: .refused, refusal: .seat),
                "Your account holds no seat in the team your organization names."
            ),
            (
                .init(team: Self.team, teamName: "Acme", status: .refused, refusal: .plan),
                "The plan of Acme doesn't include its Macs."
            ),
        ]
        for (state, line) in cases {
            let lines = Self.lines(Self.view(state))
            #expect(lines.contains(line), "\(lines)")
            #expect(lines.last == "To see the report this Mac sends its team: osmates account report")
        }
    }

    @Test func signedOutAsksForTheSignInAndAnotherTeamsStateCountsForNothing() {
        let other = TeamMacReportState(
            team: AccountTeamID("team_01jbvh7pn9e3sv4bzq4rqk4kzj")!, teamName: "Lab", status: .active)
        #expect(
            Self.lines(Self.view(other), FakeAccountService.signedOut).contains(
                "Your organization asks this Mac to report to its team after you sign in."))
        #expect(
            Self.lines(Self.view(other)).contains(
                "Your organization asks this Mac to report to its team at the next check."))
    }

    // The service names the team, so a name that carries escapes reaches the terminal escaped.
    @Test func theTeamsNameIsEscaped() {
        let state = TeamMacReportState(team: Self.team, teamName: "Acme\u{1B}[31m", status: .waiting)
        #expect(!Self.lines(Self.view(state)).joined().contains("\u{1B}"))
    }

    @Test func noTeamAndNoAccountShowNothing() {
        let none = AccountText.lines(
            AccountOverview(account: FakeAccountService.signedIn, entitlement: .free(.account)))
        #expect(!none.contains { $0.contains("team") })
        let build = AccountText.lines(
            AccountOverview(account: .notInThisBuild, entitlement: .free(.builtFromSource), team: Self.view(nil)))
        #expect(!build.contains { $0.contains("report") })
    }

    @Test func theReportPrintsAsItGoes() throws {
        let state = TeamMacReportState(
            team: Self.team, teamName: "Acme", status: .active, lastReport: Date(timeIntervalSince1970: 1_796_600_000),
            sentReport: TeamMacReportSamples.full.id)
        let lines = try AccountText.report(Self.view(state))
        #expect(lines.first == "This Mac's last report to Acme, sent 2026-12-06:")
        #expect(lines.last == String(decoding: try TeamMacReportSamples.full.encoded(), as: UTF8.self))
        #expect(
            try AccountText.report(Self.view(nil, kind: .preview)).first
                == "What a report to your team holds now; nothing was sent:")
    }

    @Test func theCommandLineReadsTheReportAndSaysWhenNoTeamIsNamed() async throws {
        let account = FakeAccountService()
        let named = AccountCommandLine(account: account, edition: account, teamReports: Reports(view: Self.view(nil)))
        #expect(try await named.overview().team == Self.view(nil))
        #expect(try await named.teamReport() == Self.view(nil))
        let unnamed = AccountCommandLine(account: account, edition: account, teamReports: Reports(view: .none))
        #expect(try await unnamed.overview().team == nil)
        await #expect(throws: CommandLineFailure.self) { try await unnamed.teamReport() }
    }
}
