import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A due scheduled snapshot waits while the Mac is hot or short of memory, up to half an hour past its time
// (ADR-0170).
@Suite(.timeLimit(.minutes(1))) struct AutomaticSnapshotsHostTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let control = FakeMachineControl()
    let host = Locked(HostCondition.calm)
    let lines = Locked<[String]>([])
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let automatic: AutomaticSnapshots

    init() {
        library = .fake(store: store)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(),
            processIdentifier: 1, version: "1", timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
        let (host, lines) = (host, lines)
        automatic = AutomaticSnapshots(
            supervisor: supervisor, library: library, condition: { host.value },
            log: { line in lines.withLock { $0.append(line) } })
    }

    func running(schedule: SnapshotSchedule) async throws -> MachineConfiguration {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        var policy = SnapshotPolicy.standard
        policy.schedule = schedule
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: "dev")
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        return machine
    }

    func scheduled() async throws -> Int {
        try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).filter {
            $0.record.origin.kind == .schedule
        }.count
    }

    @Test(arguments: [
        HostCondition(memory: .normal, thermal: .serious), HostCondition(memory: .normal, thermal: .critical),
        HostCondition(memory: .critical, thermal: .nominal),
    ])
    func waitsWhileTheMacIsHotOrShortOfMemory(_ condition: HostCondition) async throws {
        _ = try await running(schedule: .hourly)
        let start = Date.now
        await automatic.check(now: start)
        host.withLock { $0 = condition }

        await automatic.check(now: start + 3600)
        await automatic.check(now: start + 3600 + 600)
        #expect(try await scheduled() == 0)
        #expect(lines.value == ["The scheduled snapshot of dev waits: \(condition.reason ?? "")"], "logged once")

        host.withLock { $0 = .calm }
        await automatic.check(now: start + 3600 + 660)
        #expect(try await scheduled() == 1, "taken once the Mac is calm")
    }

    @Test(arguments: [
        HostCondition(memory: .warning, thermal: .fair), HostCondition(memory: .normal, thermal: .nominal),
    ])
    func aWarmOrBusyMacTakesItOnTime(_ condition: HostCondition) async throws {
        _ = try await running(schedule: .hourly)
        let start = Date.now
        await automatic.check(now: start)
        host.withLock { $0 = condition }
        await automatic.check(now: start + 3600)
        #expect(try await scheduled() == 1)
        #expect(lines.value.isEmpty)
    }

    @Test func takesItHalfAnHourPastItsTimeWhateverTheMac() async throws {
        _ = try await running(schedule: .hourly)
        let start = Date.now
        await automatic.check(now: start)
        host.withLock { $0 = HostCondition(memory: .critical, thermal: .critical) }

        await automatic.check(now: start + 3600 + 1799)
        #expect(try await scheduled() == 0)
        await automatic.check(now: start + 3600 + 1800)
        #expect(try await scheduled() == 1, "half an hour past its time")
    }
}
