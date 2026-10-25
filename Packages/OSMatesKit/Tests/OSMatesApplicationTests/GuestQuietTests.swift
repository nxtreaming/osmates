import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesApplication

// When the agent last answered and the guest last wrote, without the host's holds (ADR-0071).
@Suite struct GuestQuietTests {
    let start = SuspendingClock.now

    func at(_ seconds: Int) -> SuspendingClock.Instant {
        start + .seconds(seconds)
    }

    @Test func anAnswerResetsBothAndAWriteOnlyTheQuiet() {
        var quiet = GuestQuiet(startedAt: start)
        quiet.wrote(100, at: at(0))
        quiet.heard(at: at(10))
        #expect(quiet.silence(at: at(30)).agentSilentFor == .seconds(20))
        #expect(quiet.silence(at: at(30)).quietFor == .seconds(20))

        quiet.wrote(200, at: at(25))
        let silence = quiet.silence(at: at(30))
        #expect(silence.agentSilentFor == .seconds(20))
        #expect(silence.quietFor == .seconds(5))
        #expect(silence.sinceWrite == .seconds(5))
        #expect(silence.answeredSinceStart)
    }

    @Test func unchangedAndUnknownWritesAreNoWrites() {
        var quiet = GuestQuiet(startedAt: start)
        quiet.wrote(7, at: at(1))
        quiet.wrote(7, at: at(5))
        quiet.wrote(nil, at: at(6))
        let silence = quiet.silence(at: at(10))
        #expect(silence.sinceWrite == nil)
        #expect(silence.quietFor == .seconds(10))
        #expect(!silence.answeredSinceStart)
    }

    @Test func aHoldLeavesBothStill() {
        var quiet = GuestQuiet(startedAt: start)
        quiet.heard(at: at(0))
        quiet.wrote(1, at: at(0))
        quiet.wrote(2, at: at(1))
        quiet.hold("the person paused it", at: at(5))
        #expect(quiet.silence(at: at(20)).held == "the person paused it")
        quiet.hold(nil, at: at(35))
        let silence = quiet.silence(at: at(40))
        #expect(silence.agentSilentFor == .seconds(10))
        #expect(silence.quietFor == .seconds(9))
        #expect(silence.held == nil)
    }

    // A macOS set-up's bounds leave it out (ADR-0080).
    @Test func addsUpEveryHold() {
        var quiet = GuestQuiet(startedAt: start)
        quiet.hold("the person paused it", at: at(5))
        quiet.hold("Taking a snapshot.", at: at(8))
        #expect(quiet.held(at: at(9)) == .seconds(4))
        quiet.hold(nil, at: at(10))
        quiet.started(at: at(100))
        quiet.heard(at: at(100))
        quiet.hold("the person paused it", at: at(120))
        quiet.hold(nil, at: at(121))

        #expect(quiet.held(at: at(200)) == .seconds(6), "the first hold is no longer kept for the silence")
    }

    @Test func aHeartbeatFiveSecondsOldMakesTheAgentSilentUntilALateReply() {
        var quiet = GuestQuiet(startedAt: start)
        quiet.heard(at: at(0))
        let window = Duration.seconds(5)
        #expect(quiet.isAnswering(heartbeatSentAt: nil, window: window, at: at(100)))
        #expect(quiet.isAnswering(heartbeatSentAt: at(10), window: window, at: at(14)))
        #expect(!quiet.isAnswering(heartbeatSentAt: at(10), window: window, at: at(15)))
        #expect(!quiet.answered(since: at(10)))
        quiet.heard(at: at(40))
        #expect(quiet.isAnswering(heartbeatSentAt: at(10), window: window, at: at(41)))
        #expect(quiet.answered(since: at(10)))
        #expect(!quiet.answered(since: at(41)))
    }

    @Test func aRestartWaitsForANewAnswer() {
        var quiet = GuestQuiet(startedAt: start)
        quiet.heard(at: at(1))
        quiet.started(at: at(10))
        var silence = quiet.silence(at: at(15))
        #expect(!silence.answeredSinceStart)
        #expect(silence.agentSilentFor == .seconds(5))
        quiet.problem = "nothing listens on the port"
        #expect(quiet.silence(at: at(15)).problem == "nothing listens on the port")
        quiet.heard(at: at(12))
        silence = quiet.silence(at: at(15))
        #expect(silence.answeredSinceStart && silence.problem == nil)
    }

    // What a follower says when it gives up, and a worker that does not answer.
    @Test func namesTheProgramItNoLongerFollows() {
        let silence = GuestSilence(
            agentSilentFor: .seconds(610), sinceWrite: .seconds(605), quietFor: .seconds(605),
            answeredSinceStart: true)
        #expect(
            ServiceError.guestAgentStalled(
                machine: "win", program: "dism.exe", pid: 3168, silence: silence, capped: false
            ).description
                == "The guest agent of win has not answered for 10 minutes, 10 seconds, and the guest has written "
                + "nothing to its disks for 10 minutes, 5 seconds. dism.exe may still run in the guest as PID 3168; "
                + "OSMates no longer follows it."
        )
        #expect(
            ServiceError.guestAgentStalled(
                machine: "win", program: "dism.exe", pid: nil, silence: silence, capped: true
            )
            .description
                == "The guest agent of win has not answered for an hour, while the guest kept writing to its disks. "
                + "dism.exe may have started in the guest; OSMates no longer follows it.")
        #expect(
            ServiceError.workerNotAnswering(
                machine: "dev", call: "the input", after: .seconds(31), worker: 4242, isInput: true
            ).description
                == "The worker of dev did not answer the input within 31 seconds, and may still deliver it; its log: log show "
                + "--last 10m --predicate 'processIdentifier == 4242'.")
    }
}
