import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0195: every start runs within the organization's keys, a change they forbid is refused by its key, new machines
// take network access within them, and a policy that arrives later reaches running machines. The configuration keeps
// the person's settings throughout.
@Suite(.timeLimit(.minutes(1))) struct SupervisorManagedPolicyTests {
    static let share = SharedFolder(name: "src", folder: URL(filePath: "/Users/ana/src"))
    static let other = SharedFolder(name: "docs", folder: URL(filePath: "/Users/ana/docs"))
    static let rule = try! EgressRule("preset:packages")

    let source = FakeManagedPolicySource()
    let world: UpdateWorld

    init() {
        world = UpdateWorld(policy: .over(source))
    }

    // A machine the person set with a share, the clipboard both ways and open network access.
    @discardableResult
    func machine(_ name: String = "dev") async throws -> MachineConfiguration {
        var machine = try await world.createMachine(name)
        machine.shares = [Self.share]
        machine.clipboard = .both
        machine.egress = nil
        try await world.store.update(machine)
        return machine
    }

    // The spec the machine's worker gets at its check-in.
    func started(_ machine: MachineConfiguration, control: FakeMachineControl = FakeMachineControl()) async throws
        -> VirtualMachineSpec
    {
        _ = try await world.supervisor.startMachine(named: machine.name, options: StartOptions())
        return try await world.supervisor.checkIn(machine.id, worker: 7, control: control).spec
    }

    func stored(_ name: String = "dev") async throws -> MachineConfiguration {
        try await world.library.machine(named: name)
    }

    @Test func absentKeysLeaveTheRunAsTheMachineIs() async throws {
        let machine = try await machine()

        let spec = try await started(machine)

        #expect(spec.shares == [Self.share])
        #expect(spec.clipboard == .both)
        #expect(spec.egress == nil)
        #expect(source.reads > 0)
    }

    @Test func everyStartRunsWithinTheKeysAndTheConfigurationKeepsThePersonsSettings() async throws {
        let machine = try await machine()
        source.set(ManagedPolicy(shares: false, clipboard: false, requiredEgress: .blocked))

        let spec = try await started(machine)

        #expect(spec.shares == nil)
        #expect(spec.clipboard == .off)
        #expect(spec.egress?.mode == .blocked)
        let kept = try await stored()
        #expect(kept.shares == [Self.share])
        #expect(kept.clipboard == .both)
        #expect(kept.egress == nil)
    }

    @Test func theKeysApplyWhateverTheEdition() async throws {
        let free = FakeEditionSource(.free(.account))
        let world = UpdateWorld(editions: .over(free), policy: .over(source))
        var machine = try await world.createMachine("dev")
        machine.shares = [Self.share]
        try await world.store.update(machine)
        source.set(ManagedPolicy(shares: false))

        _ = try await world.supervisor.startMachine(named: "dev", options: StartOptions())
        let spec = try await world.supervisor.checkIn(machine.id, worker: 7, control: FakeMachineControl()).spec

        #expect(spec.shares == nil)
    }

    @Test func aChangeAKeyForbidsIsRefusedByItsKey() async throws {
        try await machine()
        let policy = ManagedPolicy(shares: false, clipboard: false, requiredEgress: .allowlist)
        source.set(policy)

        await #expect(throws: ServiceError.managed(.allowClipboard, policy)) {
            try await world.supervisor.change(.clipboard(.toGuest), of: "dev")
        }
        await #expect(throws: ServiceError.managed(.allowShares, policy)) {
            try await world.supervisor.change(.share(Self.other), of: "dev")
        }
        await #expect(throws: ServiceError.managed(.allowShares, policy)) {
            try await world.supervisor.change(.shareReadOnly(name: "src", readOnly: false), of: "dev")
        }
        // Turning off and narrowing are never refused.
        _ = try await world.supervisor.change(.clipboard(.off), of: "dev")
        _ = try await world.supervisor.change(.unshare(name: "src"), of: "dev")
        _ = try await world.supervisor.change(.egress(.mode(.blocked)), of: "dev")
        await #expect(throws: ServiceError.managed(.requiredEgress, policy)) {
            try await world.supervisor.change(.egress(.mode(.open)), of: "dev")
        }
        let kept = try await stored()
        #expect(kept.clipboard == .off && kept.shares.isEmpty && kept.egress == .blocked)
    }

    @Test func aRefusalSaysTheKeyOnEverySurface() {
        let explanation = ServiceError.managed(.allowClipboard, ManagedPolicy(clipboard: false)).explanation
        #expect(explanation.code == "managedByOrganization")
        #expect(explanation.kind == .failed)
        #expect(explanation.actions.isEmpty)
        #expect(explanation.problem.description.contains("AllowClipboard"))
    }

    @Test func newMachinesTakeNetworkAccessWithinTheKeys() async throws {
        let policy = ManagedPolicy(requiredEgress: .allowlist, egressRules: [Self.rule])
        source.set(policy)

        let made = try await world.createMachine("new")

        #expect(made.egress == EgressPolicy(mode: .allowlist, rules: [Self.rule]))
        await #expect(throws: ServiceError.managed(.requiredEgress, policy)) {
            try await world.supervisor.createMachine(
                MachineRequest(
                    name: "wide", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                    egress: .open))
        }
    }

    @Test func aCloneIsANewMachineWithinTheKeys() async throws {
        try await machine()
        let policy = ManagedPolicy(shares: false, requiredEgress: .blocked)
        source.set(policy)

        let clone = try await world.supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))

        #expect(clone.egress == EgressPolicy.blocked)
        await #expect(throws: ServiceError.managed(.allowShares, policy)) {
            try await world.supervisor.cloneMachine(CloneRequest(source: "dev", name: "shared", shares: [Self.other]))
        }
        await #expect(throws: ServiceError.managed(.requiredEgress, policy)) {
            try await world.supervisor.cloneMachine(CloneRequest(source: "dev", name: "open", egress: .open))
        }
        #expect(try await stored().egress == nil, "the source keeps its own")
    }

    @Test func aPolicyThatArrivesWhileAMachineRunsReachesItsWorker() async throws {
        let machine = try await machine()
        let control = FakeMachineControl()
        _ = try await world.run(machine, control: control)
        let policy = ManagedPolicy(shares: false, clipboard: false, requiredEgress: .blocked)
        source.set(policy)

        let failures = await world.supervisor.followManagedPolicy(policy)

        #expect(failures.isEmpty)
        #expect(control.appliedChanges == [.clipboard(.off), .unshare(name: "src")])
        #expect(control.appliedEgress.last?.mode == .blocked)
        #expect(try await world.supervisor.egressPolicy(of: "dev").mode == .blocked)
        let kept = try await stored()
        #expect(kept.shares == [Self.share] && kept.clipboard == .both && kept.egress == nil)
        // The same policy again asks nothing more of the worker.
        _ = await world.supervisor.followManagedPolicy(policy)
        #expect(control.appliedChanges.count == 2)
    }

    @Test func followingAnUnmanagedPolicyLeavesRunningMachinesAlone() async throws {
        let machine = try await machine()
        let control = FakeMachineControl()
        _ = try await world.run(machine, control: control)

        #expect(await world.supervisor.followManagedPolicy(.unmanaged).isEmpty)
        #expect(control.appliedChanges.isEmpty)
        #expect(control.appliedEgress.isEmpty)
    }

    @Test func thePolicyIsFollowedAtEachIntervalAndHandedOnOnlyWhenItChanges() async throws {
        let clock = ManualClock()
        let handed = Locked<[ManagedPolicy]>([])
        let follow = Task {
            await OrganizationPolicy.over(source).follow(from: .unmanaged, every: .seconds(30), clock: clock) {
                policy in handed.withLock { $0.append(policy) }
            }
        }
        defer { follow.cancel() }
        let closed = ManagedPolicy(clipboard: false)

        try await eventually(timeout: .seconds(20)) { clock.sleepers == 1 }
        clock.advance(by: .seconds(30))
        try await eventually(timeout: .seconds(20)) { clock.sleepers == 1 && source.reads == 1 }
        #expect(handed.value.isEmpty)
        source.set(closed)
        clock.advance(by: .seconds(30))
        try await eventually(timeout: .seconds(20)) { handed.value == [closed] }
        clock.advance(by: .seconds(30))
        try await eventually(timeout: .seconds(20)) { source.reads == 3 && clock.sleepers == 1 }
        #expect(handed.value == [closed])
    }
}
