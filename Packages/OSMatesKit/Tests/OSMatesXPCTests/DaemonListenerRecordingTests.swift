import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesXPC

// The router tells the recorder of an agent's requests that name a machine, with the seq of the call the trail wrote,
// and keeps recordings from agents (ADR-0101 points 3 and 14).
extension DaemonListenerAuditTests {
    func router(recording: FakeSessionRecording) -> Router {
        var router = router()
        router.recording = recording
        router.recordings = RecordingReader(store: FakeRecordingStore())
        return router
    }

    @Test func asksTheRecorderBeforeAndAfterAnAgentsMachineRequest() async throws {
        try await machine()
        let peer = try await agentPeer()
        let recording = FakeSessionRecording()
        let router = router(recording: recording)
        let tool = try #require(AuditToolCall(name: "input_actions", call: "3"))
        _ = await send(
            .perform(
                [.click(at: DisplayPoint(x: 1, y: 2), button: .left, count: 1, modifiers: [])],
                machine: try await library.machine(named: "dev").id, frame: nil),
            from: peer, tool: tool, router: router)
        guard
            case .call(let call, _, _, let ticket)? = recorder.entries.last(where: {
                if case .call = $0 { true } else { false }
            })
        else {
            Issue.record("\(recorder.entries)")
            return
        }
        let entries = recording.entries
        guard case .willServe(let recorded)? = entries.first, case .served(let seq, _)? = entries.last else {
            Issue.record("\(entries)")
            return
        }
        #expect(entries.count == 2 && recorded.seq == ticket.seq && seq == ticket.seq)
        #expect(
            recorded.tool == tool && recorded.op == call.op && recorded.changesScreen
                && recorded.machine == call.machine)
        #expect(recorded.session.process?.processIdentifier == 500 && recorded.actor.kind == .agent)
        #expect(recorded.pointer == [RecordedPointer(action: .click, x: 1, y: 2, button: .left, count: 1)])
    }

    @Test func neverAsksForThePersonsOrTheAppsRequests() async throws {
        try await machine()
        let recording = FakeSessionRecording()
        let router = router(recording: recording)
        _ = await send(.info(machine: "dev", includingSpace: false), from: peer(.app), router: router)
        _ = await send(
            .createSnapshot(machine: "dev", name: "a", includingMemory: false), from: peer(.commandLine),
            process: 600, router: router)
        #expect(recording.entries.isEmpty)
    }

    @Test func refusesRecordingsToAnAgentAndRecordsTheRefusal() async throws {
        let peer = try await agentPeer()
        let recording = FakeSessionRecording()
        let router = router(recording: recording)
        for request in [
            DaemonRequest.recordings(machine: nil), .recordingIndex(RecordingIndexQuery(id: RecordingID())),
        ] {
            guard case .failure(.notPermitted(let denial)) = await send(request, from: peer, router: router) else {
                Issue.record("\(request) reached an agent's session.")
                continue
            }
            #expect(denial.reason == .personOnly)
        }
        #expect(calls.suffix(2) == ["recordings", "recordingIndex"])
        #expect(recorder.results.suffix(2).allSatisfy { $0.result == .refused })
        guard
            case .recordings(let listed) = await send(.recordings(machine: nil), from: self.peer(.app), router: router)
        else {
            Issue.record("the app reads recordings")
            return
        }
        #expect(listed.isEmpty)
    }

    // A recording ends with the session's process, not with a connection (ADR-0143).
    @Test func endsTheSessionsRecordingsWithItsProcess() async throws {
        let recording = FakeSessionRecording()
        let router = router(recording: recording)
        let peer = try await agentPeer(router: router)
        await peer.connectionEnded()
        #expect(recording.entries.isEmpty, "a connection's end ends nothing")

        await router.agentSessionEnded(try #require(peer.agent.withLock { $0 }?.session))

        guard case .sessionEnded(let session)? = recording.entries.last else {
            Issue.record("\(recording.entries)")
            return
        }
        #expect(session.process?.processIdentifier == 500)
    }
}
