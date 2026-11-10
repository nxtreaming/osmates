import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0078: starts and runs say what the worker found of the guest's network and clock, and a network that does not
// start fails the job with the host's reason.
extension JobQueueTests {
    static let hung = HostNetworkProblem(step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000))

    func launchedClone(of source: MachineConfiguration) async throws -> VirtualMachineID {
        for _ in 0..<500 {
            if let clone = launcher.launched.first(where: { $0 != source.id }) { return clone }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw TestFailure()
    }

    @Test func aStartWithOptionsPassesThemAndReturnsTheReadiness() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let job = try await jobs.startJob(
            .startMachine(name: "dev", readiness: .agent, options: StartOptions(withoutNetwork: true)))
        while launcher.launched.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let assignment = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        control.readiness = GuestReadiness(network: .off, clock: .synced(offset: .milliseconds(4)))
        let status = try await finished(job)

        #expect(assignment.spec.network == nil)
        #expect(status.summary == "Start dev without its network and wait until agent")
        guard case .started(_, let guest, let readiness) = status.result else {
            Issue.record("\(status)")
            return
        }
        #expect(guest != nil && readiness?.network == .off)
    }

    @Test func aStartWhoseNetworkFailedNamesTheProblem() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let job = try await jobs.startJob(.startMachine(name: "dev", readiness: .running, options: StartOptions()))
        while launcher.launched.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: control)
        try await supervisor.report(
            .failed, detail: Self.hung.description, startFailure: .network(Self.hung), for: machine.id)
        let status = try await finished(job)

        #expect(status.state == .failed)
        #expect(status.failure?.explanation == ServiceError.networkUnavailable(machine: "dev", Self.hung).explanation)
    }

    @Test func aRunGoesOnInAnIsolatedCloneAndSaysSo() async throws {
        let source = try await supervisor.createMachine(
            MachineRequest(name: "base", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        control.readiness = GuestReadiness(network: .isolated(reason: "x"), clock: .synced(offset: .milliseconds(1)))
        let job = try await jobs.startJob(.run(RunRequest(source: "base", process: GuestProcessRequest(["echo"]))))
        let clone = try await launchedClone(of: source)
        _ = try await supervisor.checkIn(clone, worker: 21, control: control)
        try await supervisor.report(.running, detail: nil, for: clone)
        let status = try await finished(job)
        try await supervisor.report(.stopped, detail: nil, for: clone)
        launcher.exit(21)

        guard case .run(let run) = status.result else {
            Issue.record("\(status)")
            return
        }
        #expect(run.readiness?.network == .isolated(reason: "x"))
        #expect(run.readiness?.warning?.description.hasPrefix("Warning: the guest's network: no internet: x") == true)
    }

    @Test func aRunWhoseCloneGotNoNetworkFailsWithTheProblem() async throws {
        let source = try await supervisor.createMachine(
            MachineRequest(name: "base", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let job = try await jobs.startJob(.run(RunRequest(source: "base", process: GuestProcessRequest(["echo"]))))
        let clone = try await launchedClone(of: source)
        _ = try await supervisor.checkIn(clone, worker: 21, control: control)
        try await supervisor.report(
            .failed, detail: Self.hung.description, startFailure: .network(Self.hung), for: clone)
        let status = try await finished(job)
        launcher.exit(21)

        #expect(status.state == .failed)
        let words = Self.hung.explanation(machine: nil).problem.description
        #expect(status.failure?.explanation.problem.description.contains(words) == true)
    }

    // osmatesd deletes the clone once its worker has gone, which can be before the run looks again.
    @Test func aRunWhoseCloneWentAtOnceStillSaysWhy() async throws {
        let source = try await supervisor.createMachine(
            MachineRequest(name: "base", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let job = try await jobs.startJob(.run(RunRequest(source: "base", process: GuestProcessRequest(["echo"]))))
        let clone = try await launchedClone(of: source)
        _ = try await supervisor.checkIn(clone, worker: 21, control: control)
        try await supervisor.report(
            .failed, detail: Self.hung.description, startFailure: .network(Self.hung), for: clone)
        launcher.exit(21)
        let status = try await finished(job)

        #expect(status.state == .failed)
        #expect(status.failure?.description.contains(Self.hung.explanation(machine: nil).problem.description) == true)
    }

    // A verdict ends the wait at once, whatever it is; without one the wait lasts its time.
    @Test func aReadyGuestReturnsWithAnyVerdict() async throws {
        let machine = try await runningMachine()
        control.readiness = GuestReadiness(network: .noAddress, clock: .synced(offset: .milliseconds(0)))
        let started = ContinuousClock.now
        let ready = try await supervisor.readyGuest(machine.id, timeout: .seconds(5))
        #expect(ready.readiness?.network == .noAddress)
        #expect(ContinuousClock.now - started < .seconds(4))

        control.readiness = nil
        let waited = ContinuousClock.now
        let latest = try await supervisor.readyGuest(machine.id, timeout: .milliseconds(600))
        #expect(latest.readiness == nil && latest.info.addresses == FakeGuestAgent.info.addresses)
        #expect(ContinuousClock.now - waited >= .milliseconds(600))
    }

    @Test func aReadyGuestWaitsWhileThereIsNoVerdict() async throws {
        let machine = try await runningMachine()
        control.readiness = nil
        let ready = Task { try await supervisor.readyGuest(machine.id, timeout: .seconds(10)) }
        try await Task.sleep(for: .milliseconds(700))
        control.readiness = GuestReadiness(network: .connected, clock: .synced(offset: .milliseconds(0)))
        #expect(try await ready.value.readiness?.network == .connected)
    }
}
