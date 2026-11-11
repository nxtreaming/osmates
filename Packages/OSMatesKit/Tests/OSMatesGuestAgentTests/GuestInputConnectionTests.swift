import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// The worker's end of an input connection against an agent played on a socket pair (ADR-0175).
@Suite(.timeLimit(.minutes(1))) struct GuestInputConnectionTests {
    typealias Agent = GuestScreenCaptureTests.Agent

    func pair() -> (FileHandle, Agent) {
        var sockets: [Int32] = [0, 0]
        _ = socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets)
        var on: Int32 = 1
        setsockopt(sockets[1], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return (FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true), Agent(sockets[1]))
    }

    static func lights(_ lit: [UInt16]) -> Data {
        Data(InputLightsFuzz.lights(lit))
    }

    func opened(_ agent: Agent, lightsAfterTheAnswer: Data = Data()) {
        let hello = agent.request()
        #expect(hello["method"] as? String == "hello")
        #expect((hello["params"] as? [String: Any])?["version"] as? Int == 2)
        agent.answer(#"{"jsonrpc":"2.0","id":1,"result":{"version":2}}"#)
        let open = agent.request()
        #expect(open["method"] as? String == "input/open")
        #expect((open["params"] as? [String: Any])?.isEmpty == true)
        // The answer and the lights in one write, as the agent may send them.
        agent.write(
            GuestAgentChannel.frame(
                GuestAgentChannel.Message(json: Data(#"{"jsonrpc":"2.0","id":2,"result":{}}"#.utf8)))
                + lightsAfterTheAnswer)
    }

    @Test func helloThenOpenThenEventsOutAndLightsBack() async throws {
        let (connection, agent) = pair()
        let agentSide = Task.detached {
            opened(agent, lightsAfterTheAnswer: Self.lights([]))
            let events = agent.read(3 * LinuxInputEvent.size)
            agent.write(Self.lights([LinuxInputDevices.capsLock]))
            return events
        }
        let input = try await GuestInputConnection.open(over: connection)
        try input.send([.key(30, isDown: true), .key(30, isDown: false), .report])
        let sent = await agentSide.value
        #expect(sent == Data([1, 0, 30, 0, 1, 0, 0, 0, 1, 0, 30, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]))
        var changes: [Set<UInt16>] = []
        for try await lit in input.lights {
            changes.append(lit)
            if changes.count == 2 { break }
        }
        #expect(changes == [[], [LinuxInputDevices.capsLock]])
        input.close()
        agent.close()
    }

    @Test func anAgentWithoutTheMethodIsTooOld() async {
        let (connection, agent) = pair()
        let agentSide = Task.detached {
            _ = agent.request()
            agent.answer(#"{"jsonrpc":"2.0","id":1,"result":{"version":2}}"#)
            _ = agent.request()
            agent.answer(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"no such method"}}"#)
        }
        await #expect(throws: GuestInputOpenFailure.agentTooOld) {
            _ = try await GuestInputConnection.open(over: connection)
        }
        await agentSide.value
        agent.close()
    }

    @Test func anAgentsRefusalSaysWhy() async {
        let (connection, agent) = pair()
        let agentSide = Task.detached {
            _ = agent.request()
            agent.answer(#"{"jsonrpc":"2.0","id":1,"result":{"version":2}}"#)
            _ = agent.request()
            agent.answer(
                #"{"jsonrpc":"2.0","id":2,"error":{"code":-32003,"message":"another connection carries the input"}}"#)
        }
        await #expect(throws: GuestInputOpenFailure.refused("another connection carries the input")) {
            _ = try await GuestInputConnection.open(over: connection)
        }
        await agentSide.value
        agent.close()
    }

    // Anything but the lights closes the connection, and the lights end with why.
    @Test func whatIsNotALightClosesTheConnection() async throws {
        let (connection, agent) = pair()
        let agentSide = Task.detached {
            opened(agent)
            agent.write(Data(LinuxInputEvent.key(30, isDown: true).bytes + LinuxInputEvent.report.bytes))
        }
        let input = try await GuestInputConnection.open(over: connection)
        await agentSide.value
        await #expect(throws: GuestInputConnection.Failure.self) {
            for try await _ in input.lights {}
        }
        #expect(throws: GuestInputConnection.Failure.closed) { try input.send([.report]) }
        agent.close()
    }

    @Test func theAgentsCloseEndsTheLights() async throws {
        let (connection, agent) = pair()
        let agentSide = Task.detached { opened(agent) }
        let input = try await GuestInputConnection.open(over: connection)
        await agentSide.value
        agent.close()
        for try await _ in input.lights {}
        #expect(throws: GuestInputConnection.Failure.closed) { try input.send([.report]) }
    }
}

// The lights as the agent reports them: whole events, a change at each SYN_REPORT, nothing else.
@Suite struct GuestInputLightsTests {
    @Test func aChangeIsTheLightsOnAtItsReport() throws {
        var lights = GuestInputLights()
        let bytes = InputLightsFuzz.lights([0, 1]) + InputLightsFuzz.lights([1])
        #expect(try lights.read(Data(bytes.prefix(13))).isEmpty, "part of an event waits")
        #expect(try lights.read(Data(bytes.dropFirst(13))) == [[0, 1], [1]])
    }

    @Test(arguments: [
        LinuxInputEvent.key(30, isDown: true), LinuxInputEvent(type: LinuxInputEvent.ledType, code: 16, value: 1),
        LinuxInputEvent(type: LinuxInputEvent.ledType, code: 1, value: 2),
        LinuxInputEvent(type: LinuxInputEvent.synchronization, code: 3, value: 0),
    ])
    func refusesWhatIsNotALight(_ event: LinuxInputEvent) {
        var lights = GuestInputLights()
        #expect(throws: GuestInputLights.Violation.self) { try lights.read(Data(event.bytes)) }
    }

    @Test func refusesAReportWithoutAChange() {
        var lights = GuestInputLights()
        #expect(throws: GuestInputLights.Violation.self) { try lights.read(Data(LinuxInputEvent.report.bytes)) }
    }
}
