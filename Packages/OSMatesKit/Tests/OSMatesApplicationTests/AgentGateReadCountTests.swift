import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// What an agent's request reads of the library: a request that names a machine by its identifier reads that machine's
// configuration, and only a delete's question counts its snapshots (ADR-0074 point 14).
@Suite(.timeLimit(.minutes(1))) struct AgentGateReadCountTests {
    let world = AgentWorld()

    struct Reads: Equatable, CustomStringConvertible {
        var listings = 0
        var configurations = 0
        var snapshots = 0

        var description: String {
            "\(listings) listings, \(configurations) configurations, \(snapshots) snapshot listings"
        }
    }

    func reads() async -> Reads {
        Reads(
            listings: await world.store.listings, configurations: await world.store.configurationReads,
            snapshots: await world.store.snapshotListings)
    }

    func added(by body: () async throws -> Void) async throws -> Reads {
        let before = await reads()
        try await body()
        let after = await reads()
        return Reads(
            listings: after.listings - before.listings, configurations: after.configurations - before.configurations,
            snapshots: after.snapshots - before.snapshots)
    }

    // A running library machine "dev", and a session whose input took its lease.
    func heldLibraryMachine(_ scopes: Set<AgentScope> = [.input]) async throws -> (MachineConfiguration, AgentGate) {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.grant(scopes, on: .machine("dev"))
        let gate = world.gate(try await world.session())
        try await gate.perform([.press(Keystroke(.shift))], on: machine.id, by: .agent, frame: nil)
        return (machine, gate)
    }

    @Test func anInputOnAHeldLeaseReadsOneConfiguration() async throws {
        let (machine, gate) = try await heldLibraryMachine()
        let begun = world.control.begunControls.count
        let performed = world.control.performers.count

        let added = try await added {
            try await gate.perform([.press(Keystroke(.shift))], on: machine.id, by: .agent, frame: nil)
        }

        #expect(added == Reads(configurations: 1))
        #expect(world.control.performers.count == performed + 1)
        #expect(world.control.begunControls.count == begun)
    }

    @Test func observingReadsOneConfiguration() async throws {
        let (machine, gate) = try await heldLibraryMachine([.input, .observe])

        let state = try await added { _ = try await gate.displayState(of: machine.id) }
        let wait = try await added {
            _ = try await gate.waitForDisplay(of: machine.id, until: .stable(quiet: .milliseconds(50)), timeout: .zero)
        }

        #expect(state == Reads(configurations: 1))
        #expect(wait == Reads(configurations: 1))
    }

    // The session's snapshot was taken, so the start reads the machine and its snapshots, not the library.
    @Test func aLeasesStartReadsTheMachineAndItsSnapshotsOnce() async throws {
        let (machine, gate) = try await heldLibraryMachine()
        try await gate.releaseControl(of: "dev")
        let begun = world.control.begunControls.count
        let performed = world.control.performers.count

        let added = try await added {
            try await gate.perform([.press(Keystroke(.shift))], on: machine.id, by: .agent, frame: nil)
        }

        #expect(added == Reads(configurations: 2, snapshots: 1))
        #expect(world.control.begunControls.count == begun + 1)
        #expect(world.control.performers.count == performed + 1)
    }

    // The gate's read and the lease's start each find no bundle.
    @Test func aSpecFilesMachineListsNoLibrary() async throws {
        var spec = VirtualMachineSpec(
            name: "dev", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")),
            display: DisplaySpec(width: 1024, height: 768))
        spec.id = VirtualMachineID()
        _ = try await world.supervisor.start(spec)
        _ = try await world.supervisor.checkIn(spec.id, worker: 7, control: world.control)
        try await world.supervisor.report(.running, detail: nil, for: spec.id)
        try await world.grant([.input], on: .machine("dev"))
        let gate = world.gate(try await world.session())

        let added = try await added {
            try await gate.perform([.press(Keystroke(.shift))], on: spec.id, by: .agent, frame: nil)
        }

        #expect(added == Reads(configurations: 2))
        #expect(world.control.begunControls.count == 1)
        #expect(world.control.performers.count == 1)
    }

    // The clone's scopes are its origin's, which the grants read by its identifier too.
    @Test func anAgentsCloneReadsItsOriginByIdentifier() async throws {
        _ = try await world.machine()
        try await world.grant([.input, .lifecycle], on: .machine("dev"))
        try await world.grant([.lifecycle], on: .newMachines)
        let gate = world.gate(try await world.session())
        let clone = try await gate.cloneMachine(CloneRequest(source: "dev", name: "copy"))
        try await world.run(clone)
        try await gate.perform([.press(Keystroke(.shift))], on: clone.id, by: .agent, frame: nil)

        let added = try await added {
            try await gate.perform([.press(Keystroke(.shift))], on: clone.id, by: .agent, frame: nil)
        }

        #expect(added == Reads(configurations: 2))
    }

    // The person made "dev", so its delete asks them, naming the snapshots that go with it.
    @Test func onlyADeleteCountsSnapshots() async throws {
        let (machine, gate) = try await heldLibraryMachine([.input, .observe, .lifecycle])
        let snapshots = try await world.supervisor.snapshots(of: "dev", includingReclaimableBytes: false).count
        #expect(snapshots == 1, "the session's")

        let info = try await added { _ = try await gate.info(of: "dev") }
        let stop = try await added {
            _ = try await gate.stop(machine.id, force: false, workspace: .take, discardingMemory: false)
        }
        var ticket: ApprovalTicket?
        let delete = try await added { ticket = try await world.ticket { try await gate.deleteMachine(named: "dev") } }

        #expect(info.snapshots == 1, "\(info)")
        #expect(stop.snapshots == 0, "\(stop)")
        #expect(delete.snapshots == 1, "\(delete)")
        #expect(
            try await world.question(try #require(ticket)).subject
                == .deleteMachine(machine: machine.id, name: "dev", snapshots: snapshots))
    }

    // `vm_delete` runs as a job, whose question names the snapshots too.
    @Test func aDeleteJobCountsSnapshots() async throws {
        let (machine, gate) = try await heldLibraryMachine([.input, .observe, .lifecycle])
        let snapshots = try await world.supervisor.snapshots(of: "dev", includingReclaimableBytes: false).count
        #expect(snapshots == 1, "the session's")

        var ticket: ApprovalTicket?
        let delete = try await added {
            ticket = try await world.ticket { _ = try await gate.startJob(.deleteMachine("dev"), media: nil) }
        }

        #expect(delete.snapshots == 1, "\(delete)")
        #expect(
            try await world.question(try #require(ticket)).subject
                == .deleteMachine(machine: machine.id, name: "dev", snapshots: snapshots))
    }
}
