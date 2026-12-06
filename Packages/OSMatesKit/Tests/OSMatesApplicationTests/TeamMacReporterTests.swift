import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The reporter keeps one pending report until the service takes it, forgets a team that removed the Mac, and keeps each
// team's key across sign-ins (ADR-0239 points 8 and 11).
@Suite struct TeamMacReporterTests {
    static let now = Date(timeIntervalSince1970: 1_796_600_000)
    static let team = TeamMacReportSamples.team
    static let other = AccountTeamID("team_01jbvh7pn9e3sv4bzq4rqk4kzj")

    let store = FakeTeamMacReportStore()
    let sources = FakeTeamMacReportSources(
        TeamMacReport.Records(
            team: TeamMacReportSamples.team, now: now,
            build: EditionBuild(version: "0.4.0", channel: nil, released: nil),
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
        await #expect(throws: TeamMacReporterProblem.notReady) {
            try await reporter.prepare(for: TeamMacReportSamples.team)
        }
        await reporter.connect(sources)
        #expect(try await reporter.prepare(for: TeamMacReportSamples.team).machines.count == 1)
    }

    @Test func keepsOnePendingReportUntilTheServiceTakesIt() async throws {
        let reporter = reporter()
        let first = try await reporter.prepare(for: TeamMacReportSamples.team)
        #expect(try await reporter.state() == TeamMacReportState(team: TeamMacReportSamples.team, status: .waiting))
        let second = try await reporter.prepare(for: TeamMacReportSamples.team)
        #expect(first.id != second.id)
        #expect(try await reporter.pending() == second)
        try await reporter.answered(.waiting, for: Self.team, nextReportAfter: nil, sent: nil)
        #expect(try await reporter.pending() == second)
        try await reporter.answered(.active, for: Self.team, nextReportAfter: 7200, sent: first.id)
        #expect(try await reporter.pending() == second)
        try await reporter.answered(.active, for: Self.team, nextReportAfter: 7200, sent: second.id)
        #expect(try await reporter.pending() == nil)
        let state = try #require(try await reporter.state())
        #expect(state.isApproved)
        #expect(state.lastReport == Self.now)
        #expect(state.nextReport == Self.now.addingTimeInterval(7200))
    }

    @Test func holdsTheNextReportWithinAnHourAndADay() async throws {
        let reporter = reporter()
        _ = try await reporter.prepare(for: TeamMacReportSamples.team)
        try await reporter.answered(.active, for: Self.team, nextReportAfter: 5, sent: nil)
        #expect(try await reporter.state()?.nextReport == Self.now.addingTimeInterval(3600))
        try await reporter.answered(.active, for: Self.team, nextReportAfter: 30 * 86400, sent: nil)
        #expect(try await reporter.state()?.nextReport == Self.now.addingTimeInterval(86400))
    }

    @Test func aRemovalForgetsTheTeam() async throws {
        let reporter = reporter()
        _ = try await reporter.prepare(for: TeamMacReportSamples.team)
        try await reporter.answered(.removed, for: Self.team, nextReportAfter: nil, sent: nil)
        #expect(try await reporter.pending() == nil)
        #expect(try await reporter.state() == nil)
        #expect(store.keys.isEmpty)
    }

    @Test func aMachineKeepsItsIdentifierAcrossASignOutAndNotAcrossTeams() async throws {
        let reporter = reporter()
        let before = try await reporter.prepare(for: TeamMacReportSamples.team)
        try await reporter.signedOut()
        #expect(try await reporter.pending() == nil)
        #expect(try await reporter.state() == nil)
        let after = try await reporter.prepare(for: TeamMacReportSamples.team)
        #expect(after.machines.map(\.id) == before.machines.map(\.id))
        let other = try #require(Self.other)
        let elsewhere = try await reporter.prepare(for: other)
        #expect(elsewhere.team == other)
        #expect(elsewhere.machines.map(\.id) != before.machines.map(\.id))
        #expect(try await reporter.state() == TeamMacReportState(team: other, status: .waiting))
    }

    // The request's answer comes before any report: the install waits for the team's approval.
    @Test func anAnswerBeforeAnyReportRecordsTheTeam() async throws {
        let reporter = reporter()
        try await reporter.answered(.waiting, for: Self.team, nextReportAfter: 86400, sent: nil)
        #expect(
            try await reporter.state()
                == TeamMacReportState(team: Self.team, status: .waiting, nextReport: Self.now.addingTimeInterval(86400))
        )
        #expect(try await reporter.pending() == nil)
    }
}
