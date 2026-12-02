import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesMCP

// The host's sessions for paired Macs' `osmates mcp --mac`, one MCPServer each in stdio's mode (ADR-0151 point 6).
@Suite(.timeLimit(.minutes(1))) struct DeviceMCPSessionsTests {
    let opener = FakeRemoteSessionOpener(profile: .full)
    static let device = RemoteDeviceID("mac-0123456789ab")!
    static let hello = DeviceMCPHello(
        client: AgentClient(key: "cdhash:ab", kind: .adHoc, name: "agent"), profile: .operator)

    final class Lines: Sendable {
        let received = Mutex<[Data]>([])
        let ended = Mutex<[DeviceRefusal?]>([])
        // What osmatesd had kept when each line came.
        let checkpointsSeen = Mutex<[Int]>([])
        let checkpoints: Checkpoints?

        init(checkpoints: Checkpoints? = nil) {
            self.checkpoints = checkpoints
        }

        var peer: DeviceSessionPeer {
            DeviceSessionPeer(
                send: { line in
                    self.checkpointsSeen.withLock { $0.append(self.checkpoints?.kept.count ?? 0) }
                    self.received.withLock { $0.append(line) }
                },
                end: { reason in self.ended.withLock { $0.append(reason) } })
        }

        var ids: [Int] {
            messages.compactMap { $0["id"] as? Int }
        }

        var messages: [[String: Any]] {
            received.withLock { $0 }.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        }

        func errors(_ id: Int) -> Bool {
            messages.contains { $0["id"] as? Int == id && $0["error"] != nil }
        }
    }

    // What the helper hands osmatesd each time a session's lines change.
    final class Checkpoints: Sendable {
        private let state = Mutex<[RemoteDetachedSession]>([])

        var kept: [RemoteDetachedSession] { state.withLock { $0 } }

        func keep(_ session: RemoteDetachedSession) {
            state.withLock { $0.append(session) }
        }
    }

    func sessions(
        _ limits: DeviceMCPSessions.Limits = DeviceMCPSessions.Limits(), activity: @escaping @Sendable () -> Void = {},
        checkpoints: Checkpoints? = nil, toolbox: (any MCPToolbox)? = nil
    )
        -> DeviceMCPSessions
    {
        let makeServer: MCPEndpoint.ServerMaker =
            if let toolbox {
                { _, send in
                    MCPServer(toolbox: toolbox, name: "osmates", version: "1.0", instructions: "", routing: send)
                }
            } else {
                MCPEndpoint.sessionServer(version: "1.0", recognizer: FakeTextRecognizer())
            }
        let checkpoint: DeviceMCPSessions.Checkpoint = { session in checkpoints?.keep(session) }
        return DeviceMCPSessions(
            opener: opener, limits: limits, activity: activity, checkpoint: checkpoint, makeServer: makeServer)
    }

    static func request(_ id: Int, _ method: String, _ params: String = "{}") -> Data {
        Data(#"{"id":\#(id),"jsonrpc":"2.0","method":"\#(method)","params":\#(params)}"#.utf8)
    }

    static let initialize = request(
        1, "initialize", #"{"capabilities":{},"clientInfo":{"name":"t","version":"1"},"protocolVersion":"2025-06-18"}"#)

    static func held(_ id: Int) -> Data {
        request(id, "tools/call", #"{"name":"held","arguments":{}}"#)
    }

    func resuming(_ id: RemoteSessionID) -> DeviceMCPHello {
        var again = Self.hello
        again.resuming = id
        return again
    }

    @Test func eachCommandIsASessionInStdiosModeWithItsOwnProfile() async throws {
        let counted = Mutex(0)
        let sessions = sessions(activity: { counted.withLock { $0 += 1 } })
        let lines = Lines()
        let attachment = try await sessions.open(Self.hello, device: Self.device, address: "192.168.1.20:1")
        await sessions.attach(attachment, peer: lines.peer)
        await sessions.receive(Self.initialize, on: attachment)
        await sessions.receive(Self.request(2, "tools/list"), on: attachment)
        try await eventually(timeout: .seconds(10)) { Set(lines.ids) == [1, 2] }
        #expect(opener.opened.first?.session.profile == .operator && opener.opened.first?.hello.era == .stdio)
        #expect(counted.withLock { $0 } == 2, "each line keeps the Mac awake (ADR-0150 point 10)")

        let other = try await sessions.open(Self.hello, device: Self.device, address: "192.168.1.20:2")
        #expect(other.session != attachment.session && opener.opened.count == 2)
    }

    @Test func endsAfter30MinutesWithoutARequest() async throws {
        let time = Locked(ContinuousClock.now)
        var limits = DeviceMCPSessions.Limits()
        limits.idleClock = { time.value }
        let sessions = sessions(limits)
        let lines = Lines()
        let attachment = try await sessions.open(Self.hello, device: Self.device, address: "a")
        await sessions.attach(attachment, peer: lines.peer)
        time.withLock { $0 += limits.idle - .milliseconds(1) }
        await sessions.sweep()
        #expect(await sessions.count == 1)
        time.withLock { $0 += .milliseconds(1) }
        await sessions.sweep()
        #expect(await sessions.count == 0 && opener.ended == [attachment.session])
        #expect(lines.ended.withLock { $0.first??.code } == "remoteUnavailable")
    }

    // The 2 minutes count on a clock only the test moves.
    @Test func aCutSessionKeepsItsAnswersForTheCommandWithin2Minutes() async throws {
        let clock = ManualClock()
        var limits = DeviceMCPSessions.Limits()
        limits.cutClock = clock
        let sessions = sessions(limits)
        let first = Lines()
        let attachment = try await sessions.open(Self.hello, device: Self.device, address: "a")
        let id = attachment.session
        await sessions.attach(attachment, peer: first.peer)
        await sessions.receive(Self.initialize, on: attachment)
        try await eventually(timeout: .seconds(10)) { first.ids == [1] }
        await sessions.cut(attachment)
        await sessions.receive(Self.request(2, "tools/list"), on: attachment)
        try await eventually(timeout: .seconds(10)) { await sessions.keptCount(of: id) == 1 }

        let other = AgentClient(key: "cdhash:cd", kind: .adHoc, name: "other")
        await #expect(throws: ServiceError.self) {
            _ = try await sessions.open(
                DeviceMCPHello(client: other, profile: .full, resuming: id), device: Self.device, address: "b")
        }
        let again = try await sessions.open(resuming(id), device: Self.device, address: "b")
        #expect(again.session == id && again.number > attachment.number)
        let second = Lines()
        await sessions.attach(again, peer: second.peer)
        try await eventually(timeout: .seconds(10)) { second.ids == [2] }
        #expect(opener.opened.count == 1 && opener.ended.isEmpty)

        await sessions.cut(again)
        try await eventually(timeout: .seconds(10)) { clock.sleepers == 1 }
        clock.advance(by: limits.cut - .milliseconds(1))
        #expect(clock.sleepers == 1 && opener.ended.isEmpty)
        clock.advance(by: .milliseconds(1))
        try await eventually(timeout: .seconds(10)) { opener.ended == [id] }
        await #expect(throws: ServiceError.self) {
            _ = try await sessions.open(resuming(id), device: Self.device, address: "c")
        }
    }

    @Test func aSupersededConnectionNeitherEndsNorCutsTheSession() async throws {
        let sessions = sessions()
        let first = Lines()
        let attachment = try await sessions.open(Self.hello, device: Self.device, address: "a")
        let id = attachment.session
        await sessions.attach(attachment, peer: first.peer)
        await sessions.receive(Self.initialize, on: attachment)
        try await eventually(timeout: .seconds(10)) { first.ids == [1] }

        let again = try await sessions.open(resuming(id), device: Self.device, address: "b")
        #expect(first.ended.withLock { $0.map { $0?.code } } == ["remoteUnavailable"], "the old connection goes")
        let second = Lines()
        await sessions.attach(again, peer: second.peer)
        await sessions.finish(attachment)
        await sessions.cut(attachment)
        await sessions.receive(Self.request(9, "tools/list"), on: attachment)
        await sessions.receive(Self.request(2, "tools/list"), on: again)
        try await eventually(timeout: .seconds(10)) { second.ids == [2] }
        #expect(await sessions.count == 1 && opener.ended.isEmpty && opener.closed.isEmpty)
        #expect(!first.ids.contains(9) && !second.ids.contains(9), "the old connection's lines don't reach the server")

        async let one = sessions.open(resuming(id), device: Self.device, address: "c")
        async let two = sessions.open(resuming(id), device: Self.device, address: "d")
        let (third, fourth) = try await (one, two)
        let (earlier, later) = third.number < fourth.number ? (third, fourth) : (fourth, third)
        let stale = Lines()
        let latest = Lines()
        await sessions.attach(earlier, peer: stale.peer)
        await sessions.attach(later, peer: latest.peer)
        #expect(stale.ended.withLock { $0.count } == 1)
        await sessions.receive(Self.request(3, "tools/list"), on: later)
        try await eventually(timeout: .seconds(10)) { latest.ids == [3] }
        #expect(opener.opened.count == 1, "both took this helper's session")
    }

    @Test func theCommandsEndLetsItsCallsAnswerThenEndsTheSession() async throws {
        let sessions = sessions()
        let lines = Lines()
        let attachment = try await sessions.open(Self.hello, device: Self.device, address: "a")
        await sessions.attach(attachment, peer: lines.peer)
        await sessions.receive(Self.initialize, on: attachment)
        await sessions.finish(attachment)
        #expect(lines.ids == [1] && opener.ended == [attachment.session])
        #expect(lines.ended.withLock { $0 }.count == 1 && lines.ended.withLock { $0.first! } == nil)
    }

    @Test func aSessionPastItsKeptAnswersEndsWithoutWaitingForItsCalls() async throws {
        let toolbox = HeldToolbox()
        let sessions = sessions(DeviceMCPSessions.Limits(kept: 64), toolbox: toolbox)
        let lines = Lines()
        let attachment = try await sessions.open(Self.hello, device: Self.device, address: "a")
        await sessions.attach(attachment, peer: lines.peer)
        await sessions.receive(Self.initialize, on: attachment)
        try await eventually(timeout: .seconds(10)) { lines.ids == [1] }
        await sessions.receive(Self.held(2), on: attachment)
        try await eventually(timeout: .seconds(10)) { toolbox.calls == 1 }
        await sessions.cut(attachment)
        await sessions.receive(Self.request(3, "tools/list"), on: attachment)
        try await eventually(timeout: .seconds(10)) { opener.ended == [attachment.session] }
        try await eventually(timeout: .seconds(10)) { toolbox.endings == ["cancelled"] }
        #expect(await sessions.count == 0)
    }

    @Test func aCutThatRunsOutEndsTheSessionWithoutWaitingForItsCalls() async throws {
        let toolbox = HeldToolbox()
        let clock = ManualClock()
        var limits = DeviceMCPSessions.Limits()
        limits.cutClock = clock
        let sessions = sessions(limits, toolbox: toolbox)
        let lines = Lines()
        let attachment = try await sessions.open(Self.hello, device: Self.device, address: "a")
        await sessions.attach(attachment, peer: lines.peer)
        await sessions.receive(Self.initialize, on: attachment)
        await sessions.receive(Self.held(2), on: attachment)
        try await eventually(timeout: .seconds(10)) { toolbox.calls == 1 }
        await sessions.cut(attachment)
        try await eventually(timeout: .seconds(10)) { clock.sleepers == 1 }
        clock.advance(by: limits.cut)
        try await eventually(timeout: .seconds(10)) {
            opener.ended == [attachment.session] && toolbox.endings == ["cancelled"]
        }
    }

    @Test func drainHandsMCPStateOverAndTheNextHelperResumes() async throws {
        let before = sessions()
        let lines = Lines()
        let attachment = try await before.open(Self.hello, device: Self.device, address: "a")
        let id = attachment.session
        await before.attach(attachment, peer: lines.peer)
        await before.receive(Self.initialize, on: attachment)
        try await eventually(timeout: .seconds(10)) { lines.ids == [1] }
        let handed = await before.drain()
        #expect(handed.map(\.id) == [id] && handed.first?.era == .stdio && handed.first?.handoff != nil)
        #expect(handed.first?.credential == .device(Self.device, client: Self.hello.client.key))
        #expect(opener.closed == [id] && opener.ended.isEmpty)
        await #expect(throws: ServiceError.self) {
            _ = try await before.open(Self.hello, device: Self.device, address: "b")
        }

        let next = sessions()
        await next.keep(open: [id], detached: handed, sequence: 1)
        let again = try await next.open(resuming(id), device: Self.device, address: "b")
        #expect(again.session == id)
        let after = Lines()
        await next.attach(again, peer: after.peer)
        await next.receive(Self.request(2, "tools/list"), on: again)
        try await eventually(timeout: .seconds(10)) { after.ids == [2] }
    }

    @Test func drainSettlesCallsAndHandsOnAnswersTheCommandHasNotHad() async throws {
        let toolbox = HeldToolbox()
        let before = sessions(DeviceMCPSessions.Limits(settle: .milliseconds(100)), toolbox: toolbox)
        let lines = Lines()
        let attachment = try await before.open(Self.hello, device: Self.device, address: "a")
        let id = attachment.session
        await before.attach(attachment, peer: lines.peer)
        await before.receive(Self.initialize, on: attachment)
        try await eventually(timeout: .seconds(10)) { lines.ids == [1] }
        await before.cut(attachment)
        await before.receive(Self.request(2, "tools/list"), on: attachment)
        await before.receive(Self.held(3), on: attachment)
        try await eventually(timeout: .seconds(10)) { toolbox.calls == 1 }
        let handed = await before.drain()
        let handoff = try MCPHandoff.decode(try #require(handed.first?.handoff))
        let replied = handoff.replies.compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
        #expect(replied.compactMap { $0["id"] as? Int } == [2, 3])
        #expect(replied.last?["error"] != nil, "the held call was answered with why")
        // The drain cancels the held call without waiting for it to end.
        try await eventually(timeout: .seconds(10)) { toolbox.endings == ["cancelled"] }

        let next = sessions(toolbox: toolbox)
        await next.keep(open: [id], detached: handed, sequence: 1)
        let again = try await next.open(resuming(id), device: Self.device, address: "b")
        let after = Lines()
        await next.attach(again, peer: after.peer)
        #expect(after.ids == [2, 3] && after.errors(3), "the answers it hadn't had come first")
        await next.receive(Self.request(4, "tools/list"), on: again)
        try await eventually(timeout: .seconds(10)) { after.ids == [2, 3, 4] }
    }

    @Test func aSessionOfAHelperThatWentAtOnceResumesInitialized() async throws {
        let checkpoints = Checkpoints()
        let before = sessions(checkpoints: checkpoints)
        let lines = Lines(checkpoints: checkpoints)
        let attachment = try await before.open(Self.hello, device: Self.device, address: "a")
        let id = attachment.session
        await before.attach(attachment, peer: lines.peer)
        await before.receive(Self.initialize, on: attachment)
        try await eventually(timeout: .seconds(10)) { lines.ids == [1] }
        #expect(lines.checkpointsSeen.withLock { $0 } == [1], "osmatesd kept the lines before the answer went")
        let kept = try #require(checkpoints.kept.last)
        #expect(kept.id == id && kept.credential == .device(Self.device, client: Self.hello.client.key))
        #expect(try MCPHandoff.decode(try #require(kept.handoff)).lines.count == 1)
        await before.receive(Self.request(2, "tools/list"), on: attachment)
        try await eventually(timeout: .seconds(10)) { lines.ids == [1, 2] }
        #expect(checkpoints.kept.count == 1, "lines that didn't change aren't sent again")

        let next = sessions(checkpoints: checkpoints)
        await next.keep(open: [id], detached: [kept], sequence: 1)
        let again = try await next.open(resuming(id), device: Self.device, address: "b")
        let after = Lines()
        await next.attach(again, peer: after.peer)
        await next.receive(Self.request(3, "tools/list"), on: again)
        try await eventually(timeout: .seconds(10)) { after.ids == [3] }
        #expect(!after.errors(3), "not refused as uninitialized")
    }

    // Unpaired, or ended in osmatesd: the Mac's connection closes with why.
    @Test func sessionsOsmatesdNoLongerHasEnd() async throws {
        let sessions = sessions()
        let lines = Lines()
        let attachment = try await sessions.open(Self.hello, device: Self.device, address: "a")
        await sessions.attach(attachment, peer: lines.peer)
        await sessions.keep(open: [], detached: [], sequence: .max)
        #expect(await sessions.count == 0 && opener.closed == [attachment.session])
        let unpaired = try await sessions.open(Self.hello, device: Self.device, address: "b")
        await sessions.attach(unpaired, peer: lines.peer)
        await sessions.endSessions(of: Self.device)
        #expect(lines.ended.withLock { $0.last??.code } == "deviceNotAllowed")
    }
}
