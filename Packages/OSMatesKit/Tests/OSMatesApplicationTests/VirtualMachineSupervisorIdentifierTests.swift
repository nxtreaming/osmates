import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0176: osmatesd starts no macOS machine while another with the same machine identifier holds a macOS place, and
// its refusal names that machine: macOS would give the second copy a new identity. Such a start never waits in line.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorIdentifierTests {
    let world = UpdateWorld()
    static let identifier = Data([0x62, 0x70, 0x6C, 0x69, 0x73, 0x74, 0x30, 0x30])

    @discardableResult
    func macOS(_ name: String, identifier: Data? = Self.identifier) async throws -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"))
        machine.lastBuild = FakeInstalledApp.a
        try await world.store.update(machine)
        world.store.setMachineIdentifier(identifier, of: machine.id)
        return machine
    }

    func start(_ name: String, queue: Bool = false) async throws -> VirtualMachineStatus {
        try await world.supervisor.startMachine(named: name, options: StartOptions(queue: queue))
    }

    func status(_ name: String) async throws -> VirtualMachineStatus {
        try await world.supervisor.info(of: name).status
    }

    func launches(of machine: MachineConfiguration) -> Int {
        world.launcher.launched.filter { $0 == machine.id }.count
    }

    @Test func aCopyIsRefusedWhileTheOtherRunsAndStartsOnceItStopped() async throws {
        let mac = try await macOS("mac")
        _ = try await world.run(mac, worker: 7)
        let copy = try await macOS("mac-copy")

        await #expect(throws: ServiceError.machineIdentifierInUse(machine: "mac-copy", running: "mac")) {
            try await start("mac-copy")
        }
        await #expect(throws: ServiceError.machineIdentifierInUse(machine: "mac-copy", running: "mac")) {
            try await start("mac-copy", queue: true)
        }

        #expect(launches(of: copy) == 0)
        let refused = try await status("mac-copy")
        #expect(refused.state == .stopped && refused.startWait == nil, "not in the line")
        try await world.supervisor.report(.stopped, detail: nil, for: mac.id)
        #expect(try await start("mac-copy").state == .starting)
        #expect(launches(of: copy) == 1)
    }

    @Test func machinesWithTheirOwnIdentifiersRunTogether() async throws {
        let mac = try await macOS("mac")
        _ = try await world.run(mac, worker: 7)
        let other = try await macOS("other", identifier: Data([1, 2, 3]))
        let fresh = try await macOS("fresh", identifier: nil)

        #expect(try await start("other").state == .starting)
        #expect(launches(of: other) == 1)
        try await world.supervisor.report(.stopped, detail: nil, for: mac.id)
        _ = try await world.supervisor.checkIn(other.id, worker: 8, control: FakeMachineControl())
        try await world.supervisor.report(.running, detail: nil, for: other.id)
        #expect(try await start("fresh").state == .starting, "a first start makes its own")
        #expect(launches(of: fresh) == 1)
    }

    // A start the line hands a place to runs its whole start again, and the copy's refusal fails it.
    @Test func aStartTheLineHandsOnIsRefusedToo() async throws {
        let (mac1, mac2) = (try await macOS("mac1", identifier: Data([1])), try await macOS("mac2"))
        _ = try await world.run(mac1, worker: 7)
        _ = try await world.run(mac2, worker: 8)
        let mac3 = try await macOS("mac3", identifier: nil)
        _ = try await start("mac3", queue: true)
        #expect(try await status("mac3").startWait != nil)
        world.store.setMachineIdentifier(Self.identifier, of: mac3.id)

        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)

        try await eventually(timeout: .seconds(20)) { try await status("mac3").state == .failed }
        #expect(try await status("mac3").failure?.code == "machineIdentifierInUse")
        #expect(try await status("mac3").failure?.problem.description.contains("while mac2 runs") == true)
        #expect(launches(of: mac3) == 0)
    }

    @Test func aRevertThatBootsACopyIsRefusedBeforeItSaves() async throws {
        let mac = try await macOS("mac")
        _ = try await world.run(mac, worker: 7)
        let copy = try await macOS("mac-copy")
        let warm = SnapshotRecord(
            name: "warm", includesMemory: true, hostBuild: "26A434", hardware: copy.hardware, networkPath: .direct)
        try await world.store.commitSnapshot(warm, screen: nil, of: copy.id)

        await #expect(throws: ServiceError.machineIdentifierInUse(machine: "mac-copy", running: "mac")) {
            try await world.supervisor.revert("mac-copy", to: "warm")
        }

        #expect(await world.store.reverts.isEmpty)
        #expect(launches(of: copy) == 0)
    }

    @Test func theRefusalNamesTheOtherAndOffersItsShutDown() {
        let explanation = ServiceError.machineIdentifierInUse(machine: "mac-copy", running: "mac").explanation
        #expect(
            explanation.text.description
                == "mac-copy can't start while mac runs: they have the same machine identifier, and a second copy "
                + "running at once would get a new identity. Shut down mac, then start mac-copy.")
        #expect(explanation.kind == .temporary)
        #expect(explanation.actions == [.shutDown(machine: "mac")])
    }
}
