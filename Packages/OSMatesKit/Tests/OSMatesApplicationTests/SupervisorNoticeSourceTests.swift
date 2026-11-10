import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// What `Notices` reads of the supervisor's machines and the library: library machines and installations with who
// made them, never a spec file's machine (ADR-0110 points 7 and 8).
@Suite(.timeLimit(.minutes(1))) struct SupervisorNoticeSourceTests {
    let world = VirtualMachineSupervisorTests()

    func source(_ supervisor: VirtualMachineSupervisor, free: UInt64? = nil) -> SupervisorNoticeSource {
        SupervisorNoticeSource(supervisor: supervisor, library: world.library, freeOverride: { free })
    }

    func request(_ name: String, display: DisplaySpec? = nil, creator: String? = nil) -> MachineRequest {
        MachineRequest(
            name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: display,
            creator: creator)
    }

    @Test func leavesOutAMachineFromASpecFile() async throws {
        let supervisor = world.makeSupervisor()
        _ = try await supervisor.start(Fixtures.spec())

        #expect(try await supervisor.virtualMachines().map(\.state) == [.starting])
        #expect(await source(supervisor).machines().isEmpty)
    }

    @Test func aLibraryMachineCarriesItsCreatorDisplayAndWorker() async throws {
        let supervisor = world.makeSupervisor()
        let mine = try await supervisor.createMachine(request("dev", display: DisplaySpec(width: 1280, height: 800)))
        let agents = try await supervisor.createMachine(request("clone", creator: "claude"))
        _ = try await supervisor.createMachine(request("idle"))
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(mine.id, worker: 7, control: world.control)
        try await supervisor.report(.running, detail: nil, for: mine.id)
        _ = try await supervisor.startMachine(named: "clone")

        let read = Dictionary(uniqueKeysWithValues: await source(supervisor).machines().map { ($0.id, $0) })

        #expect(Set(read.keys) == [mine.id, agents.id], "a stopped machine's worker does not run")
        #expect(read[mine.id]?.creator == nil && read[agents.id]?.creator == "claude")
        #expect(read[mine.id]?.hasDisplay == true && read[agents.id]?.hasDisplay == false)
        #expect(read[mine.id]?.state == .running && read[mine.id]?.worker == 7)
        #expect(read.values.allSatisfy { !$0.isInstalling })
        #expect(read[mine.id]?.memorySize == mine.memorySize, "the Mac's memory notice names it (ADR-0170)")
    }

    @Test func anInstallationIsListedWithItsRequestsCreatorAndTemplate() async throws {
        let supervisor = world.makeSupervisor(workerExit: .milliseconds(10))
        var windows = VirtualMachineSupervisorTests.windowsRequest
        windows.creator = "claude"
        let media = try VirtualMachineSupervisorTests.windowsMedia()
        let creation = Task { try await supervisor.createMachine(windows, media: media) }
        let id = try await world.launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: world.control)
        try await supervisor.report(.running, detail: nil, for: id)
        let source = source(supervisor)

        let read = await source.machines()
        #expect(read.map(\.id) == [id])
        #expect(read.first?.isInstalling == true && read.first?.creator == "claude")
        #expect(read.first?.memorySize == nil, "an installation holds no memory the person can give back")
        let creations = await source.creations()
        #expect(creations.map(\.id) == [id] && creations.first?.name == "win")
        #expect(creations.first?.creator == "claude")
        #expect(creations.first?.system == .windows && creations.first?.file == .iso)

        creation.cancel()
        world.launcher.exit(9)
        _ = try? await creation.value
    }

    @Test func aFreeSpaceOverrideReplacesOnlyTheFigure() async throws {
        let supervisor = world.makeSupervisor()
        await world.store.setVolume(LibraryVolume(name: "Data", available: 1 << 40, free: 20 << 30))

        #expect(try await source(supervisor).freeSpace() == VolumeSpace(name: "Data", free: 20 << 30))
        #expect(try await source(supervisor, free: 12 << 30).freeSpace() == VolumeSpace(name: "Data", free: 12 << 30))
    }
}
