import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// `osmatesd --login`: once per login session, recorded before the library is read, and osmatesd is asked only when a
// machine starts at login (ADR-0123 points 4 and 5).
@Suite(.timeLimit(.minutes(1))) struct LoginJobTests {
    static let session = LoginSession(
        session: 100_007, booted: Date(timeIntervalSince1970: 1_790_000_000),
        loggedIn: Date(timeIntervalSince1970: 1_790_000_090))
    static let earlier = LoginSession(
        session: 100_003, booted: Date(timeIntervalSince1970: 1_789_000_000),
        loggedIn: Date(timeIntervalSince1970: 1_789_000_090))

    static func machine(_ name: String, startsAtLogin: Bool) -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "me"))
        machine.startsAtLogin = startsAtLogin ? true : nil
        return machine
    }

    final class Calls: @unchecked Sendable {
        var reads = 0
        var asks = 0
        var recordedAtAsk: LoginSession?
    }

    let calls = Calls()

    func run(
        _ sessions: FakeLoginSessions, machines: [MachineConfiguration] = [machine("dev", startsAtLogin: true)],
        teamApproved: Bool = false, ask: (@Sendable () throws -> Void)? = nil
    ) async -> LoginJob.Outcome {
        let calls = calls
        return await LoginJob.run(
            sessions: sessions,
            machines: {
                calls.reads += 1
                return machines
            },
            teamApproved: { teamApproved },
            ask: {
                calls.asks += 1
                calls.recordedAtAsk = sessions.recordedSession
                try ask?()
            })
    }

    @Test func alreadyRanInThisSession() async {
        let sessions = FakeLoginSessions(current: Self.session, recorded: Self.session)

        let outcome = await run(sessions)

        #expect(outcome == .alreadyRan && outcome.exitCode == 0)
        #expect(outcome.description.contains("already ran in this login session"))
        #expect(calls.reads == 0 && calls.asks == 0, "it reads nothing else")
        #expect(sessions.calls == ["current", "recorded"])
    }

    @Test func recordsBeforeAsking() async {
        let sessions = FakeLoginSessions(current: Self.session, recorded: Self.earlier)

        let outcome = await run(sessions)

        #expect(outcome == .asked(machines: ["dev"]) && outcome.exitCode == 0)
        #expect(calls.recordedAtAsk == Self.session)
        #expect(sessions.calls == ["current", "recorded", "record"])
    }

    // osmatesd runs the daily round of the report to the team, so an install the team approved starts it (ADR-0239).
    @Test func anApprovedTeamStartsTheDaemonWithNoMachine() async {
        let sessions = FakeLoginSessions(current: Self.session)

        let outcome = await run(sessions, machines: [Self.machine("dev", startsAtLogin: false)], teamApproved: true)

        #expect(outcome == .askedForTheTeam && outcome.exitCode == 0)
        #expect(outcome.description.contains("report to its team"))
        #expect(calls.asks == 1)
        #expect(await run(FakeLoginSessions(current: Self.session), teamApproved: true) == .asked(machines: ["dev"]))
    }

    @Test func nothingSetStartsNoDaemon() async {
        let sessions = FakeLoginSessions(current: Self.session)

        let outcome = await run(
            sessions, machines: [Self.machine("dev", startsAtLogin: false), Self.machine("ci", startsAtLogin: false)])

        #expect(outcome == .nothingSet && outcome.exitCode == 0)
        #expect(calls.reads == 1 && calls.asks == 0)
        #expect(sessions.recordedSession == Self.session)
    }

    @Test func asksOnce() async {
        let sessions = FakeLoginSessions(current: Self.session)
        let machines = [Self.machine("b", startsAtLogin: true), Self.machine("a", startsAtLogin: true)]

        #expect(await run(sessions, machines: machines) == .asked(machines: ["a", "b"]))
        #expect(calls.asks == 1)
        #expect(await run(sessions, machines: machines) == .alreadyRan, "a registration later in the session")
        #expect(calls.asks == 1)
    }

    @Test func notAnsweredKeepsTheSession() async {
        let sessions = FakeLoginSessions(current: Self.session)

        let outcome = await run(sessions) { throw ServiceError.controlFailed("the lookup of the login service failed") }

        guard case .notAnswered = outcome else {
            Issue.record("\(outcome)")
            return
        }
        #expect(outcome.exitCode == 1)
        #expect(sessions.recordedSession == Self.session, "each session gets one try")
        #expect(await run(sessions) == .alreadyRan)
    }

    @Test func anotherBuildStartsNothingAndExitsZero() async {
        let sessions = FakeLoginSessions(current: Self.session)
        let identity = ServiceIdentity(
            build: AppBuild(version: "0.2.99", signature: "bbbb2222"), application: "/Applications/OSMates.app",
            processIdentifier: 512, phase: .outdated)

        let outcome = await run(sessions) { throw ServiceError.otherBuild(identity) }

        guard case .otherBuild = outcome else {
            Issue.record("\(outcome)")
            return
        }
        #expect(outcome.exitCode == 0)
    }

    @Test func anUnreadableRecordIsAnotherSession() async {
        let sessions = FakeLoginSessions(current: Self.session, recorded: nil)

        #expect(await run(sessions) == .asked(machines: ["dev"]))
        #expect(sessions.recordedSession == Self.session)
    }

    // A session that cannot be read or recorded could be a registration's, so nothing starts.
    @Test func aSessionItCannotTellStartsNothing() async {
        let unreadable = FakeLoginSessions(current: Self.session)
        unreadable.failCurrent(with: .invalidInput("SessionGetInfo failed"))
        let unrecorded = FakeLoginSessions(current: Self.session)
        unrecorded.failRecord(with: .invalidInput("read-only volume"))

        for sessions in [unreadable, unrecorded] {
            let outcome = await run(sessions)
            guard case .cannotTell = outcome else {
                Issue.record("\(outcome)")
                continue
            }
            #expect(outcome.exitCode == 1)
        }
        #expect(calls.reads == 0 && calls.asks == 0)
    }
}
