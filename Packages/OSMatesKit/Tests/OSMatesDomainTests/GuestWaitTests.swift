import Foundation
import OSMatesDomain
import Testing

// How long a caller waits for a silent agent, by what the guest does meanwhile (ADR-0071).
@Suite struct GuestWaitTests {
    func silence(
        agent: Duration, write: Duration? = nil, quiet: Duration? = nil, answered: Bool = true, held: String? = nil,
        problem: String? = nil
    ) -> GuestSilence {
        GuestSilence(
            agentSilentFor: agent, sinceWrite: write, quietFor: quiet ?? agent, answeredSinceStart: answered,
            held: held, problem: problem)
    }

    @Test func followingStallsAfterTenQuietMinutesAndCapsAfterAnHour() {
        let rule = GuestWait.following
        #expect(rule.verdict(silence(agent: .seconds(599))) == .wait)
        #expect(rule.verdict(silence(agent: .seconds(600))) == .stalled)
        #expect(rule.verdict(silence(agent: .seconds(3599), write: .zero, quiet: .zero)) == .wait)
        #expect(rule.verdict(silence(agent: .seconds(3600), write: .zero, quiet: .zero)) == .capped)
    }

    @Test func readinessCountsWritesOnlyUntilTheAgentFirstAnswers() {
        let rule = GuestWait.readiness(.seconds(60))
        #expect(
            rule.verdict(silence(agent: .seconds(300), write: .seconds(2), quiet: .seconds(2), answered: false))
                == .wait)
        #expect(rule.verdict(silence(agent: .seconds(60), answered: false)) == .stalled)
        #expect(rule.verdict(silence(agent: .seconds(59), write: .seconds(1), quiet: .seconds(1))) == .wait)
        #expect(rule.verdict(silence(agent: .seconds(60), write: .seconds(1), quiet: .seconds(1))) == .stalled)
        #expect(rule.verdict(silence(agent: .seconds(600), write: .zero, quiet: .zero, answered: false)) == .capped)
        #expect(GuestWait.readiness(.seconds(900)).cap == .seconds(900))
    }

    // A booted guest whose agent is gone writes to its disks as a booting one does.
    @Test func execWaitsForAFirstAnswerNinetySecondsFromTheStart() {
        let rule = GuestWait.exec
        #expect(
            rule.verdict(silence(agent: .seconds(89), write: .seconds(1), quiet: .seconds(1), answered: false))
                == .wait)
        #expect(
            rule.verdict(silence(agent: .seconds(90), write: .seconds(1), quiet: .seconds(1), answered: false))
                == .capped)
        #expect(rule.verdict(silence(agent: .seconds(60), answered: false)) == .stalled)
        #expect(rule.verdict(silence(agent: .seconds(60), write: .zero, quiet: .zero)) == .stalled)
    }

    @Test func saysHowLongTheWaitCanLast() {
        let booting = silence(agent: .seconds(80), write: .seconds(1), quiet: .seconds(1), answered: false)
        #expect(GuestWait.exec.timeLeft(booting) == .seconds(10))
        #expect(GuestWait.exec.timeLeft(silence(agent: .seconds(20), answered: false)) == .seconds(40))
        let writing = silence(agent: .seconds(3000), write: .seconds(100), quiet: .seconds(100))
        #expect(GuestWait.following.timeLeft(writing) == .seconds(500))
        #expect(
            GuestWait.following.timeLeft(silence(agent: .seconds(3500), write: .zero, quiet: .zero)) == .seconds(100))
    }

    @Test func saysWhatTheGuestDoes() {
        #expect(
            silence(agent: .seconds(42), write: .seconds(1)).description
                == "The guest agent has not answered for 42 seconds; the guest wrote to its disks 1 second ago.")
        #expect(
            silence(agent: .seconds(185), answered: false).description
                == "The guest agent has not answered since the guest started 3 minutes, 5 seconds ago.")
        let held = silence(agent: .seconds(3720), held: "the volume holding /m/disk.img is full")
        #expect(
            held.description
                == "The guest agent has not answered for 1 hour, 2 minutes. The machine is paused: the volume holding "
                + "/m/disk.img is full; the wait stands still meanwhile.")
        let refused = silence(agent: .seconds(120), answered: false, problem: "nothing listens on the port")
        #expect(refused.description.hasSuffix("The last connection to the agent failed: nothing listens on the port."))
        #expect(Duration.milliseconds(900).spoken == "900 milliseconds")
        #expect(Duration.milliseconds(1900).spoken == "1 second")
        #expect(Duration.seconds(120).spoken == "2 minutes")
    }
}
