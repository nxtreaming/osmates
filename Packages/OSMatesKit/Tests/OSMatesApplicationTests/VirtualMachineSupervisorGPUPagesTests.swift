import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0193 point 7: osmatesd records the pages a Linux guest's 3D driver needs, which the machine's next start takes,
// and an event says so only when the record changed.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorGPUPagesTests {
    let world = UpdateWorld()

    func pages(_ name: String) async throws -> [Bool] {
        try await world.supervisor.events(after: nil, of: name, waiting: .zero).compactMap {
            if case .gpuPages(let fourKiB) = $0.kind { fourKiB } else { nil }
        }
    }

    @Test func recordsThePagesForTheNextStartAndGivesThemBack() async throws {
        let dev = try await world.createMachine()
        _ = try await world.run(dev)

        try await world.supervisor.record(.gpuPages(fourKiB: true), for: dev.id)
        try await world.supervisor.record(.gpuPages(fourKiB: true), for: dev.id)

        #expect(try await world.library.machine(named: "dev").fourKiBPages == true)
        #expect(try await pages("dev") == [true], "the second changed nothing")
        #expect(try await world.supervisor.info(of: "dev").fourKiBPagesThisRun == false, "the run keeps its pages")
        try await world.supervisor.report(.stopped, detail: nil, for: dev.id)
        #expect(try await world.supervisor.info(of: "dev").fourKiBPagesThisRun == nil)
        _ = try await world.supervisor.startMachine(named: "dev")
        let next = try await world.supervisor.checkIn(dev.id, worker: 8, control: FakeMachineControl())
        #expect(next.spec.fourKiBPages == true)
        try await world.supervisor.report(.running, detail: nil, for: dev.id)
        #expect(try await world.supervisor.info(of: "dev").fourKiBPagesThisRun == true)

        try await world.supervisor.record(.gpuPages(fourKiB: false), for: dev.id)

        #expect(try await world.library.machine(named: "dev").fourKiBPages == nil)
        #expect(try await pages("dev") == [true, false])
        #expect(try await world.supervisor.info(of: "dev").configuration?.fourKiBPages == nil)
    }

    // A clone has its source's guest, so its driver's pages too.
    @Test func aCloneKeepsTheRecord() async throws {
        var dev = try await world.createMachine()
        dev.fourKiBPages = true
        try await world.store.update(dev)

        _ = try await world.supervisor.clone(CloneRequest(source: "dev", name: "copy"))

        #expect(try await world.library.machine(named: "copy").fourKiBPages == true)
    }

    // A spec file's machine starts again from its file, so nothing is recorded or told.
    @Test func aSpecFilesMachineRecordsNothing() async throws {
        let spec = Fixtures.spec(name: "file")
        _ = try await world.supervisor.start(spec)
        _ = try await world.supervisor.checkIn(spec.id, worker: 7, control: FakeMachineControl())
        try await world.supervisor.report(.running, detail: nil, for: spec.id)

        try await world.supervisor.record(.gpuPages(fourKiB: true), for: spec.id)

        #expect(try await pages("file").isEmpty)
    }

    // A creation's staged machine takes it from its set-up boot.
    @Test func aCreationsStagedMachineTakesTheRecord() async throws {
        let staged = MachineConfiguration(
            name: "desk", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "ana"))
        _ = try await world.store.stage(staged)

        #expect(try await world.library.recordFourKiBPages(true, of: staged.id))
        #expect(try await !world.library.recordFourKiBPages(true, of: staged.id), "nothing changed")
        #expect(try await world.store.stagedConfiguration(of: staged.id).fourKiBPages == true)
        #expect(try await !world.library.recordFourKiBPages(true, of: VirtualMachineID()), "no such machine")
    }
}
