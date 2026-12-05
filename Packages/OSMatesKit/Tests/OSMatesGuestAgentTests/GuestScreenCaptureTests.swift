import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// The worker's end of a capture connection against an agent played on a socket pair (ADR-0174).
@Suite(.timeLimit(.minutes(1))) struct GuestScreenCaptureTests {
    @Test func helloThenOpenThenFramesAgainstCredits() async throws {
        let (connection, agent) = PlayedAgent.pair()
        async let agentSide: Void = PlayedAgent.play {
            let hello = agent.request()
            #expect(hello["method"] as? String == "hello")
            agent.answer(#"{"jsonrpc":"2.0","id":1,"result":{"version":2}}"#)
            let open = agent.request()
            #expect(open["method"] as? String == "capture/open")
            let params = open["params"] as? [String: Any]
            #expect(params?["interval_ms"] as? Int == 33 && params?["max_pixels"] as? Int == 5_184_000)
            #expect(params?["formats"] as? [String] == ["420v", "BGRA"])
            agent.answer(#"{"jsonrpc":"2.0","id":2,"result":{}}"#)
            // The worker's credits and full request, then a format and a full frame.
            #expect(agent.read(6) == CaptureMessage.want(credits: 2).encoded)
            #expect(agent.read(13) == CaptureMessage.full(token: 1).encoded)
            agent.write(
                CaptureFramesFuzz.format(64, 64).encoded + CaptureFramesFuzz.rect(0, 0, 64, 64).encoded
                    + CaptureFramesFuzz.end(1, full: true, token: 1).encoded)
        }
        let capture = try await GuestScreenCapture.open(over: connection)
        try capture.give(2)
        #expect(capture.askFull() == 1)
        var events: [CaptureEvent] = []
        for try await event in capture.events {
            events.append(event)
            if case .frame = event { break }
        }
        await agentSide
        #expect(events.count == 3)
        #expect(capture.credits == 1)
        #expect(throws: GuestScreenCapture.Failure.self) { try capture.give(2) }
        capture.close()
    }

    @Test func anAgentWithoutTheMethodIsTooOld() async {
        let (connection, agent) = PlayedAgent.pair()
        async let agentSide: Void = PlayedAgent.play {
            _ = agent.request()
            agent.answer(#"{"jsonrpc":"2.0","id":1,"result":{"version":2}}"#)
            _ = agent.request()
            agent.answer(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"there is no method"}}"#)
        }
        await #expect(throws: GuestScreenCapture.Failure.agentTooOld) {
            _ = try await GuestScreenCapture.open(over: connection)
        }
        await agentSide
    }

    @Test func aFrameWithoutACreditClosesTheConnectionWithWhy() async throws {
        let (connection, agent) = PlayedAgent.pair()
        async let agentSide: Void = PlayedAgent.play {
            _ = agent.request()
            agent.answer(#"{"jsonrpc":"2.0","id":1,"result":{"version":2}}"#)
            _ = agent.request()
            agent.answer(#"{"jsonrpc":"2.0","id":2,"result":{}}"#)
            agent.write(CaptureFramesFuzz.format(64, 64).encoded + CaptureFramesFuzz.rect(0, 0, 64, 64).encoded)
        }
        let capture = try await GuestScreenCapture.open(over: connection)
        await agentSide
        await #expect(throws: GuestScreenCapture.Failure.violation(CaptureViolation.noCredit.description)) {
            for try await _ in capture.events {}
        }
        agent.close()
    }

    @Test func anAgentThatSaysNothingIsGivenUpOn() async {
        let (connection, agent) = PlayedAgent.pair()
        await #expect(throws: GuestScreenCapture.Failure.self) {
            _ = try await GuestScreenCapture.open(over: connection, replyTimeout: .milliseconds(200))
        }
        agent.close()
    }
}
