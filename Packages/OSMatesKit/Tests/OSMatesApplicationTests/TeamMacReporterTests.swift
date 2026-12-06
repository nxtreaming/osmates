import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The reporter keeps the last report until the service takes it, remembers a team that removed the Mac, keeps each
// team's key across sign-ins, and shows what goes (ADR-0239 points 8, 11 and 15).
@Suite struct TeamMacReporterTests {
    static let now = Date(timeIntervalSince1970: 1_796_600_000)
    static let team = TeamMacReportSamples.team
    static let other = AccountTeamID("team_01jbvh7pn9e3sv4bzq4rqk4kzj")

    let store = FakeTeamMacReportStore()
    let sources = FakeTeamMacReportSources(
        TeamMacReport.Records(
            now: now, build: EditionBuild(version: "0.4.0", channel: nil, released: nil),
            entitlement: Entitlement(edition: .team, basis: .account, features: []),
            host: HostDescription(
                model: "Mac16,10", chip: "Apple M4", memory: 16 << 30, performanceCores: 4, efficiencyCores: 6,
                macOS: "27.0.1", macOSBuild: "26A434", locale: "en_US", hypervisorSupport: true,
                virtualizationVersion: nil, isAdministrator: false),
            libraryFree: 50_000_000_000, secureEnclave: true, policy: .unmanaged, auditExport: nil,
            machines: [
                MachineConfiguration(
                    name: "dev", cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30, network: nil,
                    source: ImageSource(image: "debian-13"), account: GuestAccount(user: "me"))
            ]))

    func reporter() -> TeamMacReporter {
        TeamMacReporter(store: store, sources: sources, now: { Self.now })
    }

    @Test func waitsForItsSources() async throws {
        let reporter = TeamMacReporter(store: store)
        try await reporter.answered(TeamMacAnswer(status: .active), for: Self.team, named: nil)
        await #expect(throws: TeamMacReporterProblem.notReady) { try await reporter.prepare(for: Self.team) }
        await #expect(throws: TeamMacReporterProblem.notReady) { try await reporter.namedTeam() }
        await reporter.connect(sources)
        #expect(try await reporter.prepare(for: Self.team).machines.count == 1)
        #expect(try await reporter.namedTeam() == Self.team)
    }

    @Test func keepsTheReportUntilTheServiceTakesIt() async throws {
        let reporter = reporter()
        try await reporter.answered(TeamMacAnswer(status: .active), for: Self.team, named: "Acme")
        let first = try await reporter.prepare(for: Self.team)
        let second = try await reporter.prepare(for: Self.team)
        #expect(first.id != second.id)
        #expect(try await reporter.pending() == second)
        try await reporter.answered(TeamMacAnswer(status: .active, sent: first.id), for: Self.team, named: nil)
        #expect(try await reporter.pending() == second)
        #expect(try await reporter.state()?.lastReport == nil)
        try await reporter.answered(
            TeamMacAnswer(status: .active, nextReportAfter: 7200, sent: second.id), for: Self.team, named: nil)
        #expect(try await reporter.pending() == nil)
        let state = try #require(try await reporter.state())
        #expect(state.isApproved)
        #expect(state.teamName == "Acme")
        #expect(state.sentReport == second.id)
        #expect(state.lastReport == Self.now)
        #expect(state.nextReport == Self.now.addingTimeInterval(7200))
        let view = try await reporter.teamReport()
        #expect(view.report == second && view.kind == .sent && view.team == Self.team)
    }

    @Test func holdsTheNextReportWithinAnHourAndADay() async throws {
        let reporter = reporter()
        try await reporter.answered(TeamMacAnswer(status: .active, nextReportAfter: 5), for: Self.team, named: nil)
        #expect(try await reporter.state()?.nextReport == Self.now.addingTimeInterval(3600))
        try await reporter.answered(
            TeamMacAnswer(status: .active, nextReportAfter: 30 * 86400), for: Self.team, named: nil)
        #expect(try await reporter.state()?.nextReport == Self.now.addingTimeInterval(86400))
    }

    @Test func aRemovalForgetsTheKeyAndTheReportAndIsRemembered() async throws {
        let reporter = reporter()
        try await reporter.answered(
            TeamMacAnswer(status: .active, noticeVersion: TeamMacReport.noticeVersion), for: Self.team, named: "Acme")
        _ = try await reporter.prepare(for: Self.team)
        try await reporter.answered(TeamMacAnswer(status: .removed), for: Self.team, named: nil)
        #expect(try await reporter.pending() == nil)
        #expect(
            try await reporter.state()
                == TeamMacReportState(
                    team: Self.team, teamName: "Acme", status: .removed, noticeVersion: TeamMacReport.noticeVersion))
        #expect(store.keys.isEmpty)
    }

    @Test func aRefusalSaysWhyAndKeepsTheTeamsName() async throws {
        let reporter = reporter()
        try await reporter.answered(TeamMacAnswer(status: .waiting), for: Self.team, named: "Acme")
        try await reporter.refused(.plan, for: Self.team, named: nil)
        let state = try #require(try await reporter.state())
        #expect(state.status == .refused && state.refusal == .plan && state.teamName == "Acme")
        try await reporter.answered(TeamMacAnswer(status: .waiting), for: Self.team, named: nil)
        #expect(try await reporter.state()?.refusal == nil)
    }

    @Test func aMachineKeepsItsIdentifierAcrossASignOutAndNotAcrossTeams() async throws {
        let reporter = reporter()
        try await reporter.answered(TeamMacAnswer(status: .active), for: Self.team, named: nil)
        let before = try await reporter.prepare(for: Self.team)
        try await reporter.signedOut()
        #expect(try await reporter.pending() == nil)
        #expect(try await reporter.state() == nil)
        try await reporter.answered(TeamMacAnswer(status: .active), for: Self.team, named: nil)
        let after = try await reporter.prepare(for: Self.team)
        #expect(after.machines.map(\.id) == before.machines.map(\.id))
        let other = try #require(Self.other)
        try await reporter.answered(TeamMacAnswer(status: .active), for: other, named: nil)
        let elsewhere = try await reporter.prepare(for: other)
        #expect(elsewhere.machines.map(\.id) != before.machines.map(\.id))
    }

    // No report is made, and no team's key, before the team approved this install (ADR-0239 point 3).
    @Test func noReportIsMadeForATeamThatHasntApproved() async throws {
        let reporter = reporter()
        await #expect(throws: TeamMacReporterProblem.notApproved) { try await reporter.prepare(for: Self.team) }
        for status in [TeamMacReportState.Status.waiting, .removed] {
            try await reporter.answered(TeamMacAnswer(status: status), for: Self.team, named: nil)
            await #expect(throws: TeamMacReporterProblem.notApproved) { try await reporter.prepare(for: Self.team) }
        }
        try await reporter.refused(.seat, for: Self.team, named: nil)
        await #expect(throws: TeamMacReporterProblem.notApproved) { try await reporter.prepare(for: Self.team) }
        let other = try #require(Self.other)
        try await reporter.answered(TeamMacAnswer(status: .active), for: other, named: nil)
        await #expect(throws: TeamMacReporterProblem.notApproved) { try await reporter.prepare(for: Self.team) }
        #expect(store.keys.isEmpty)
        #expect(try await reporter.pending() == nil)
    }

    // Another team's report and key go when the install answers to a new team, which they weren't made for.
    @Test func anotherTeamsAnswerDropsTheReportAndKeyMadeBefore() async throws {
        let reporter = reporter()
        try await reporter.answered(TeamMacAnswer(status: .active), for: Self.team, named: nil)
        _ = try await reporter.prepare(for: Self.team)
        let other = try #require(Self.other)
        try await reporter.answered(TeamMacAnswer(status: .waiting), for: other, named: "Lab")
        #expect(try await reporter.pending() == nil)
        #expect(try await reporter.state() == TeamMacReportState(team: other, teamName: "Lab", status: .waiting))
        #expect(store.keys.isEmpty)
    }

    @Test func withdrawingForgetsTheTeam() async throws {
        let reporter = reporter()
        try await reporter.answered(TeamMacAnswer(status: .active), for: Self.team, named: nil)
        _ = try await reporter.prepare(for: Self.team)
        try await reporter.withdrew(from: Self.team)
        #expect(try await reporter.state() == nil)
        #expect(try await reporter.pending() == nil)
        #expect(store.keys.isEmpty)
    }

    // Before any report, Show Report has one made now, from a key of its own, which nothing keeps.
    @Test func aPreviewIsMadeNowAndKeptNowhere() async throws {
        let reporter = reporter()
        let view = try await reporter.teamReport()
        #expect(view.team == Self.team && view.kind == .preview && view.state == nil)
        #expect(view.report?.machines.count == 1)
        #expect(store.keys.isEmpty)
        #expect(store.report() == nil)
        sources.name(nil)
        #expect(try await reporter.teamReport() == .none)
    }

    @Test func aReportMadeAndNotSentShowsAsPending() async throws {
        let reporter = reporter()
        try await reporter.answered(TeamMacAnswer(status: .active), for: Self.team, named: nil)
        let report = try await reporter.prepare(for: Self.team)
        let view = try await reporter.teamReport()
        #expect(view.report == report && view.kind == .pending)
    }
}
