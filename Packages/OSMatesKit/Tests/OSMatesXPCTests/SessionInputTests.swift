import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesXPC

// A client session's end reaches osmatesd once its last input request has replied (ADR-0074).
@Suite(.timeLimit(.minutes(1))) struct SessionInputTests {
    let sessions = FakeClientSessions()

    @Test func endsOnceTheLastReplyIsIn() async {
        let input = SessionInput(sessions: sessions)
        input.began()
        input.began()

        await input.ended()
        #expect(sessions.endedSessions.isEmpty)
        await input.replied()
        #expect(sessions.endedSessions.isEmpty)
        await input.replied()

        #expect(sessions.endedSessions == [input.caller])
    }

    @Test func aSessionWithNothingInFlightEndsAtOnce() async {
        let input = SessionInput(sessions: sessions)
        input.began()
        await input.replied()
        #expect(sessions.endedSessions.isEmpty, "the session goes on")

        await input.ended()

        #expect(sessions.endedSessions == [input.caller])
    }

    // XPC does not say that a session's messages come before its end.
    @Test func aRequestAfterTheEndIsReleasedToo() async {
        let input = SessionInput(sessions: sessions)
        await input.ended()

        input.began()
        await input.replied()

        #expect(sessions.endedSessions == [input.caller, input.caller])
    }

    @Test func eachSessionHasACallerOfItsOwn() {
        let first = SessionInput(sessions: sessions)
        let second = SessionInput(sessions: sessions)

        #expect(first.caller != second.caller)
        guard case .client = first.caller else {
            Issue.record("\(first.caller)")
            return
        }
    }
}
