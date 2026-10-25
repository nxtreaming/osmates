import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// A channel to the fake agent that answers `guestAgentSilent` while the test keeps the agent silent, as the worker's
// gate does, and turns a lost answer into the same (ADR-0071).
final class GatedChannel: GuestProcessChannel {
    let agent: FakeGuestAgent
    let process: String
    private let state = Mutex<(silentSince: ContinuousClock.Instant?, sentWhileSilent: Int)>((nil, 0))

    init(agent: FakeGuestAgent, process: String) {
        self.agent = agent
        self.process = process
    }

    func silence() {
        state.withLock { $0.silentSince = .now }
    }

    func answerAgain() {
        state.withLock { $0.silentSince = nil }
    }

    // Requests that reached a silent agent: none should.
    var sentWhileSilent: Int {
        state.withLock { $0.sentWhileSilent }
    }

    private func gate<Value>(_ request: () async throws -> Value) async throws -> Value {
        if let since = state.withLock({ $0.silentSince }) {
            try await Task.sleep(for: .milliseconds(10))
            let quiet = ContinuousClock.now - since
            throw ServiceError.guestAgentSilent(
                GuestSilence(agentSilentFor: quiet, quietFor: quiet, answeredSinceStart: true))
        }
        do {
            return try await request()
        } catch ServiceError.guestAgentUnavailable {
            let quiet = Duration.zero
            throw ServiceError.guestAgentSilent(
                GuestSilence(agentSilentFor: quiet, quietFor: quiet, answeredSinceStart: true))
        }
    }

    func writeInput(_ data: Data, at offset: UInt64, closing: Bool, waiting wait: Duration) async throws -> UInt64 {
        try await gate { try await agent.writeInput(data, at: offset, closing: closing, to: process, waiting: wait) }
    }

    func readOutput(_ stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration) async throws
        -> GuestOutputChunk
    {
        try await gate { try await agent.readOutput(stream, of: process, at: offset, length: length, waiting: wait) }
    }

    func wait(upTo wait: Duration) async throws -> GuestProcessState {
        try await gate { try await agent.waitForProcess(process, upTo: wait) }
    }

    func signal(_ signal: GuestSignal) async throws {
        try await gate { try await agent.signalProcess(process, with: signal) }
    }

    func release() async throws {
        try await gate { try await agent.releaseProcess(process) }
    }
}

final class Notes: Sendable {
    private let notes = Mutex<[GuestSilence?]>([])

    func note(_ silence: GuestSilence?) {
        notes.withLock { $0.append(silence) }
    }

    var all: [GuestSilence?] {
        notes.withLock { $0 }
    }
}

@Suite(.timeLimit(.minutes(1))) struct GuestProcessChannelTests {
    static let rule = GuestWait(stall: .seconds(30), cap: .seconds(60), kind: .following)

    func followed(
        _ agent: FakeGuestAgent, _ request: GuestProcessRequest, rule: GuestWait = Self.rule, notes: Notes = Notes()
    ) async throws -> (FollowedProcess, GatedChannel) {
        let started = try await agent.startProcess(request, id: GuestProcessID.makeProcess(), again: false)
        let channel = GatedChannel(agent: agent, process: started.process)
        let followed = FollowedProcess(
            channel: channel, machine: "dev", program: request.arguments[0], pid: started.pid, rule: rule
        ) { notes.note($0) }
        return (followed, channel)
    }

    @Test func followsThroughSilence() async throws {
        let agent = FakeGuestAgent { _ in GuestCommandResult(exitCode: 7, standardOutput: Data("1\n2\n3\n".utf8)) }
        let notes = Notes()
        let (followed, channel) = try await followed(agent, GuestProcessRequest(["count"]), notes: notes)
        channel.silence()
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            channel.answerAgain()
        }

        var output = Data()
        try await followed.receiveOutput(.standardOutput) { output.append($0) }
        let exit = try await followed.waitForExit()
        await followed.releaseWhenAnswered()

        #expect(output == Data("1\n2\n3\n".utf8))
        #expect(exit.exitCode == 7)
        #expect(notes.all.first??.agentSilentFor != nil)
        #expect(notes.all.last == .some(nil))
        try await eventually { agent.releasedProcesses.count == 1 }
        #expect(agent.signals(of: agent.startedProcesses[0]).isEmpty)
    }

    // Requests that wait at once give one note, and a long silence one each 30 s.
    @Test func notesASilenceOnceForAllItsRequests() async {
        let notes = Notes()
        let silence = { (seconds: Int) in
            GuestSilence(
                agentSilentFor: .seconds(seconds), sinceWrite: nil, quietFor: .seconds(seconds),
                answeredSinceStart: true)
        }
        let follow = SilenceNotes { notes.note($0) }
        await follow.silent(silence(19))
        await follow.silent(silence(19))
        await follow.silent(silence(40))
        await follow.silent(silence(49))
        await follow.answered()
        await follow.answered()
        await follow.silent(silence(5))
        #expect(notes.all.map { $0?.agentSilentFor } == [.seconds(19), .seconds(49), nil, .seconds(5)])
    }

    @Test func stopsFollowingWithoutKilling() async throws {
        let agent = FakeGuestAgent()
        agent.endless = ["sleep"]
        let rule = GuestWait(stall: .milliseconds(200), cap: nil, kind: .following)
        let (followed, channel) = try await followed(agent, GuestProcessRequest(["sleep", "300"]), rule: rule)
        channel.silence()

        await #expect {
            _ = try await followed.waitForExit()
        } throws: { error in
            guard case .guestAgentStalled(let machine, let program, let pid, _, let capped) = error as? ServiceError
            else { return false }
            return machine == "dev" && program == "sleep" && pid == followed.pid && !capped
        }
        #expect(agent.releasedProcesses.isEmpty)
        #expect(agent.signals(of: agent.startedProcesses[0]).isEmpty)
    }

    // The agent took a whole input whose answer was lost; sent again from the same offset, it takes none of it twice.
    @Test func inputSurvivesALostReply() async throws {
        let agent = FakeGuestAgent { command in
            GuestCommandResult(exitCode: 0, standardOutput: command.standardInput ?? Data())
        }
        let (followed, _) = try await followed(agent, GuestProcessRequest(["cat"], takesInput: true))
        let input = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 * 7) })
        agent.loseAnswers(of: "process/input")

        var pending: Data? = input
        try await followed.sendInput {
            defer { pending = nil }
            return pending
        }
        var output = Data()
        try await followed.receiveOutput(.standardOutput) { output.append($0) }

        #expect(agent.commands.last?.standardInput == input)
        #expect(output == input)
    }

    // A cancelled follower's kill and release wait for the agent to answer, in a task of their own.
    @Test func cancelKillsOnceTheAgentAnswers() async throws {
        let agent = FakeGuestAgent()
        agent.endless = ["sleep"]
        let (followed, channel) = try await followed(agent, GuestProcessRequest(["sleep", "300"]))
        let following = Task { try await followed.killingOnCancel { try await followed.waitForExit() } }
        try await Task.sleep(for: .milliseconds(50))
        channel.silence()
        following.cancel()
        try await Task.sleep(for: .milliseconds(100))
        #expect(agent.signals(of: agent.startedProcesses[0]).isEmpty)

        channel.answerAgain()
        try await eventually { agent.releasedProcesses.count == 1 }
        #expect(agent.signals(of: agent.startedProcesses[0]) == [.kill])
        _ = await following.result
    }

    @Test func aHelperIsReleasedWhenTheAgentAnswers() async throws {
        let agent = FakeGuestAgent()
        let (followed, channel) = try await followed(agent, GuestProcessRequest(["tar", "-x"]))
        channel.silence()

        await followed.releaseWhenAnswered()
        try await Task.sleep(for: .milliseconds(100))
        #expect(agent.releasedProcesses.isEmpty)
        channel.answerAgain()

        try await eventually { agent.releasedProcesses.count == 1 }
    }

    // Up to 30 seconds, so that a loaded host passes too; the suite's limit ends a wait for what never comes.
    func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }
}
