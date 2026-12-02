import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// A program's requests through the worker, as osmatesd forwards them.
struct RunnerChannel: GuestProcessChannel {
    let runner: VirtualMachineRunner
    let process: String

    func writeInput(_ data: Data, at offset: UInt64, closing: Bool, waiting wait: Duration) async throws -> UInt64 {
        let request = GuestRequest.writeInput(
            process: process, data: data, offset: offset, closing: closing, wait: wait)
        guard case .taken(let taken) = try await runner.guest(request) else { throw ServiceError.controlFailed("") }
        return taken
    }

    func readOutput(_ stream: GuestOutputStream, at offset: UInt64, length: Int, waiting wait: Duration) async throws
        -> GuestOutputChunk
    {
        let request = GuestRequest.readOutput(
            process: process, stream: stream, offset: offset, length: length, wait: wait)
        guard case .output(let chunk) = try await runner.guest(request) else { throw ServiceError.controlFailed("") }
        return chunk
    }

    func wait(upTo wait: Duration) async throws -> GuestProcessState {
        guard case .processState(let state) = try await runner.guest(.waitForProcess(process: process, wait: wait))
        else { throw ServiceError.controlFailed("") }
        return state
    }

    func signal(_ signal: GuestSignal) async throws {
        _ = try await runner.guest(.signalProcess(process: process, signal: signal))
    }

    func release() async throws {
        _ = try await runner.guest(.releaseProcess(process: process))
    }
}

// The time the runner stamps a program's start and the asks about it with.
final class ProgramClock: Sendable {
    let time = Mutex(SuspendingClock.now)
}

// Programs followed through a slow or silent agent, and the worker's account of programs it lost (ADR-0071).
extension VirtualMachineRunnerTests {
    // As startFollowing does: the start goes again while the agent does not answer.
    func follow(_ request: GuestProcessRequest, on runner: VirtualMachineRunner, rule: GuestWait = .following)
        async throws -> FollowedProcess
    {
        let id = GuestProcessID.makeProcess()
        var again = false
        while true {
            do {
                guard case .process(let started) = try await runner.guest(.startProcess(request, id: id, again: again))
                else { throw ServiceError.controlFailed("no start") }
                return FollowedProcess(
                    channel: RunnerChannel(runner: runner, process: id), machine: "alpine",
                    program: request.arguments[0], pid: started.pid, rule: rule)
            } catch ServiceError.guestAgentSilent {
                again = true
            }
        }
    }

    func output(of followed: FollowedProcess) async throws -> (Data, GuestProcessState) {
        var output = Data()
        try await followed.receiveOutput(.standardOutput) { output.append($0) }
        return (output, try await followed.waitForExit())
    }

    // One heartbeat waits for its reply at a time, and one that runs out its deadline opens no gap for other
    // requests, so a silence many deadlines long leaves the connection as it was.
    @Test func keepsTheConnectionThroughALongSilence() async throws {
        let deadline = Duration.milliseconds(300)
        let (runner, machine, run, coordinator) = try await runningMachine(
            heartbeatReplyDeadline: deadline, answerWait: .milliseconds(300))
        machine.guest.endless = ["count"]
        try await eventually { machine.guest.answered.contains("session/state") }
        let followers = try await (0..<3).asyncMap { _ in try await follow(GuestProcessRequest(["count"]), on: runner) }
        let reads = followers.map { followed in Task { try await output(of: followed) } }
        try await Task.sleep(for: .milliseconds(50))

        let silent = ContinuousClock.now
        machine.guest.answering = .silent
        try await eventually { coordinator.events.contains(.agentLost) }
        // Past the heartbeat's 200 ms window nothing but heartbeats goes in, also after one runs out its deadline.
        try await Task.sleep(for: .milliseconds(300))
        let beforeProbes = machine.guest.sentWhileSilent.count
        let process = machine.guest.startedProcesses[0]
        let probes = Task {
            while !Task.isCancelled {
                _ = try? await runner.guest(.waitForProcess(process: process, wait: .zero))
            }
        }
        try await Task.sleep(for: .seconds(2))
        probes.cancel()
        for process in machine.guest.startedProcesses {
            machine.guest.end(process, exitCode: 7, output: Data("done\n".utf8))
        }
        let silence = ContinuousClock.now - silent
        machine.guest.answerAgain()
        await probes.value

        for read in reads {
            let (output, exit) = try await read.value
            #expect(output == Data("done\n".utf8))
            #expect(exit.exitCode == 7)
        }
        #expect(machine.guest.mostHeartbeatsInFlight == 1)
        #expect(machine.guestAgentConnections == 1)
        #expect(machine.guest.isConnected)
        let sent = machine.guest.sentWhileSilent
        #expect(sent.dropFirst(beforeProbes).allSatisfy { $0 == "session/state" }, "\(sent)")
        let beats = sent.filter { $0 == "session/state" }.count
        #expect(beats >= 2 && beats <= Int(silence / deadline) + 1, "\(beats) in \(silence)")
        try await eventually {
            coordinator.events.filter { $0 == .agentConnected(agent: "0.2.0 (aaaaaaaa)") }.count == 2
        }
        machine.finish(with: .stopped)
        await run.value
    }

    // Every answer comes later than the heartbeat's window and the worker's wait: the followers ask again and still
    // get it all, in order, and nothing stalls.
    @Test func aSlowAgentStillAnswers() async throws {
        let (runner, machine, run, _) = try await runningMachine(answerWait: .milliseconds(300))
        machine.guest.endless = ["count"]
        let followers = try await (0..<3).asyncMap { _ in try await follow(GuestProcessRequest(["count"]), on: runner) }
        machine.guest.answering = .late(.milliseconds(600))
        let reads = followers.map { followed in Task { try await output(of: followed) } }
        for process in machine.guest.startedProcesses {
            machine.guest.write(Data("1\n".utf8), from: process)
        }
        try await Task.sleep(for: .milliseconds(400))
        for process in machine.guest.startedProcesses {
            machine.guest.end(process, exitCode: 0, output: Data("2\n".utf8))
        }

        for read in reads {
            let (output, exit) = try await read.value
            #expect(output == Data("1\n2\n".utf8))
            #expect(exit.exitCode == 0)
        }
        machine.guest.answering = .atOnce
        machine.finish(with: .stopped)
        await run.value
    }

    // A request about a program goes only to an agent that answers; it says what the guest does instead.
    @Test func repeatableRequestsWaitForASilentAgent() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine(answerWait: .milliseconds(300))
        try await agentServes(runner)
        machine.guest.endless = ["cat"]
        let process = GuestProcessID.makeProcess()
        _ = try await runner.guest(.startProcess(GuestProcessRequest(["cat"]), id: process, again: false))
        // The agent counts as lost only once it has answered a heartbeat. The worker's readiness check has read the
        // guest's address before it asks for its network (ADR-0078).
        try await eventually { machine.guest.answered.contains("session/state") }
        try await eventually { machine.guest.networkChecks.count == 1 }

        machine.guest.answering = .silent
        try await eventually { coordinator.events.contains(.agentLost) }
        let read = GuestRequest.readOutput(
            process: process, stream: .standardOutput, offset: 0, length: 16, wait: .zero)
        let started = ContinuousClock.now
        await #expect {
            try await runner.guest(read)
        } throws: { error in
            guard case .guestAgentSilent(let silence) = error as? ServiceError else { return false }
            return silence.agentSilentFor > .zero && silence.answeredSinceStart
        }
        #expect(ContinuousClock.now - started >= .milliseconds(300))
        #expect(
            machine.guest.sentWhileSilent.allSatisfy { $0 == "session/state" }, "\(machine.guest.sentWhileSilent)")

        machine.guest.answerAgain()
        try await eventually { (try? await runner.guest(read)) != nil }
        machine.finish(with: .stopped)
        await run.value
    }

    // The start's answer was lost and the agent restarted: the start sent again starts nothing.
    @Test func neverStartsAProgramTwice() async throws {
        let (runner, machine, run, _) = try await runningMachine(answerWait: .milliseconds(300))
        try await agentServes(runner)
        machine.guest.loseAnswers(of: "process/start")
        let id = GuestProcessID.makeProcess()
        let request = GuestProcessRequest(["dism.exe", "/online"])

        await #expect {
            try await runner.guest(.startProcess(request, id: id, again: false))
        } throws: { error in
            if case .guestAgentSilent = error as? ServiceError { true } else { false }
        }
        machine.guest.restartAgent()
        try await eventually { machine.guestAgentConnections >= 2 }
        try await agentServes(runner)

        await #expect {
            try await runner.guest(.startProcess(request, id: id, again: true))
        } throws: { error in
            guard case .guestProcessLost(let reason) = error as? ServiceError else { return false }
            return reason.contains("nothing was started twice") && reason.contains("dism.exe")
        }
        #expect(machine.guest.spawns == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func refusesAStartWithAnIdInUse() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        let id = GuestProcessID.makeProcess()
        _ = try await runner.guest(.startProcess(GuestProcessRequest(["true"]), id: id, again: false))

        await #expect(throws: ServiceError.invalidGuestRequest("Program id \(id) is in use.")) {
            try await runner.guest(.startProcess(GuestProcessRequest(["true"]), id: id, again: false))
        }
        #expect(machine.guest.spawns == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func refusesARepeatWithAnotherRequest() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        let id = GuestProcessID.makeProcess()
        _ = try await runner.guest(.startProcess(GuestProcessRequest(["true"]), id: id, again: false))

        await #expect(throws: ServiceError.invalidGuestRequest("Program \(id) was started with another request.")) {
            try await runner.guest(.startProcess(GuestProcessRequest(["rm", "-rf", "/"]), id: id, again: true))
        }
        let repeated = try await runner.guest(.startProcess(GuestProcessRequest(["true"]), id: id, again: true))
        #expect(repeated == .process(GuestProcessStart(process: id, pid: 1001)))
        #expect(machine.guest.spawns == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    // Why the agent no longer holds a program: its restart, by the guest's system, the guest's restart, or nothing
    // the worker saw. Virtualization.framework does not tell the agent's restart from the guest's.
    @Test(arguments: [
        (GuestOperatingSystem.linux, VirtualMachineEngineKind.hypervisor), (.windows, .hypervisor),
        (.linux, .virtualization), (.macOS, .virtualization),
    ])
    func namesWhyAProgramIsLostWhenTheAgentRestarts(system: GuestOperatingSystem, engine: VirtualMachineEngineKind)
        async throws
    {
        var spec = spec
        spec.guestSystem = system
        if engine == .hypervisor {
            spec.boot = .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/machine/nvram.bin"),
                    processor: .standard))
        }
        let (runner, machine, run, _) = try await runningMachine(spec) {
            $0.identity = FakeGuestAgent.identity(system: system)
        }
        machine.guest.endless = ["sleep"]
        let process = GuestProcessID.makeProcess()
        _ = try await runner.guest(.startProcess(GuestProcessRequest(["sleep", "300"]), id: process, again: false))
        machine.guest.restartAgent()
        try await eventually { machine.guestAgentConnections >= 2 }

        await #expect {
            try await runner.guest(.waitForProcess(process: process, wait: .zero))
        } throws: { error in
            guard case .guestProcessLost(let reason) = error as? ServiceError else { return false }
            let fate =
                switch (engine, system) {
                case (.hypervisor, .linux): "it restarted, and systemd ends its programs with it"
                case (.hypervisor, _): "it restarted, so sleep (PID 1001) may still run, but no agent follows it"
                case (_, .linux): "it or the guest restarted, either of which ends"
                default: "it or the guest restarted, so sleep (PID 1001) may have ended"
                }
            return reason.contains("connected again") && reason.contains(fate) && reason.contains("sleep (PID 1001)")
        }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func namesTheGuestsRestartAndAnUnknownLoss() async throws {
        let (runner, machine, run, _) = try await runningMachine()
        machine.guest.endless = ["sleep"]
        let first = GuestProcessID.makeProcess()
        let second = GuestProcessID.makeProcess()
        _ = try await runner.guest(.startProcess(GuestProcessRequest(["sleep", "1"]), id: first, again: false))
        try await machine.guest.releaseProcess(first)

        await #expect {
            try await runner.guest(.waitForProcess(process: first, wait: .zero))
        } throws: { error in
            guard case .guestProcessLost(let reason) = error as? ServiceError else { return false }
            return reason == "The guest agent no longer holds sleep (PID 1001)."
        }

        _ = try await runner.guest(.startProcess(GuestProcessRequest(["sleep", "2"]), id: second, again: false))
        machine.emit(.restarted(lastScreen: nil))
        try await Task.sleep(for: .milliseconds(50))
        try await machine.guest.releaseProcess(second)
        await #expect {
            try await runner.guest(.waitForProcess(process: second, wait: .zero))
        } throws: { error in
            guard case .guestProcessLost(let reason) = error as? ServiceError else { return false }
            return reason.hasPrefix("The guest restarted at ") && reason.hasSuffix("which ended sleep (PID 1002).")
        }
        machine.finish(with: .stopped)
        await run.value
    }

    // A program nobody asked about for the agent's keep time is forgotten, so its loss names only its id.
    @Test func forgetsAProgramNobodyAsksAbout() async throws {
        let clock = ProgramClock()
        let (runner, machine, run, _) = try await runningMachine(
            startedProcessKept: .seconds(60), programClock: { clock.time.withLock { $0 } })
        machine.guest.endless = ["sleep"]
        let kept = GuestProcessID.makeProcess()
        let forgotten = GuestProcessID.makeProcess()
        _ = try await runner.guest(.startProcess(GuestProcessRequest(["sleep", "1"]), id: kept, again: false))
        _ = try await runner.guest(.startProcess(GuestProcessRequest(["sleep", "2"]), id: forgotten, again: false))
        for _ in 0..<2 {
            clock.time.withLock { $0 += .seconds(40) }
            _ = try await runner.guest(.waitForProcess(process: kept, wait: .zero))
        }
        try await machine.guest.releaseProcess(kept)
        try await machine.guest.releaseProcess(forgotten)

        await #expect(throws: ServiceError.guestProcessLost("The guest agent no longer holds sleep (PID 1001).")) {
            try await runner.guest(.waitForProcess(process: kept, wait: .zero))
        }
        await #expect(throws: ServiceError.guestProcessLost("The guest agent no longer holds program \(forgotten).")) {
            try await runner.guest(.waitForProcess(process: forgotten, wait: .zero))
        }
        machine.finish(with: .stopped)
        await run.value
    }

    // Until the agent first answers, the wait says what the guest writes; then the agent.
    @Test func waitsForTheAgentWithProgress() async throws {
        let clock = Locked(SuspendingClock.now)
        let (runner, machine, run, _) = try await runningMachine(
            before: { $0.isReachable = false }, guestClock: { clock.value })
        clock.withLock { $0 += .seconds(2) }
        let writes = Task {
            var count: UInt64 = 0
            while !Task.isCancelled {
                count += 1
                machine.setDiskWrites(count)
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { writes.cancel() }
        try await eventually { await runner.silence().sinceWrite != nil }

        let silent = try await runner.waitForAgent(upTo: .milliseconds(300))
        #expect(silent.agent == nil)
        #expect(!silent.silence.answeredSinceStart)
        #expect(silent.silence.agentSilentFor == .seconds(2))
        #expect(silent.silence.sinceWrite == .zero)
        #expect(silent.silence.problem != nil)

        machine.guest.isReachable = true
        try await eventually { (try? await runner.waitForAgent(upTo: .zero))?.agent != nil }
        let answered = try await runner.waitForAgent(upTo: .seconds(1))
        #expect(answered.agent == FakeGuestAgent.identity())
        #expect(answered.silence.answeredSinceStart)
        machine.finish(with: .stopped)
        await run.value
    }
}

extension Sequence {
    func asyncMap<Value>(_ transform: (Element) async throws -> Value) async rethrows -> [Value] {
        var values: [Value] = []
        for element in self {
            values.append(try await transform(element))
        }
        return values
    }
}
