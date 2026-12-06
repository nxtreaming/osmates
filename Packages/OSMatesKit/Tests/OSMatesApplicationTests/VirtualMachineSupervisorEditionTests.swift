import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0164, ADR-0238: the edition sets no limit on machines, and Free keeps the Mac awake and makes sandboxes; Login
// starts on Free are LoginStartsTests'. Only Pro's own settings need the edition, and turning one off never does.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorEditionTests {
    static let ended = Date(timeIntervalSince1970: 1_796_083_200)

    let edition = FakeEditionSource(.free(.account))
    let clock = Locked(Date(timeIntervalSince1970: 1_795_000_000))
    let world: UpdateWorld

    init() {
        let clock = clock
        world = UpdateWorld(editions: .over(edition, now: { clock.value }))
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

    @discardableResult
    func running(_ names: String...) async throws -> [MachineConfiguration] {
        var machines: [MachineConfiguration] = []
        for (index, name) in names.enumerated() {
            let machine = try await world.createMachine(name)
            _ = try await world.run(machine, worker: Int32(7 + index))
            machines.append(machine)
        }
        return machines
    }

    // MARK: - Gates

    @Test func freeRunsAnyNumberOfMachinesAtOnce() async throws {
        try await running("dev1", "dev2", "dev3")
        let dev4 = try await world.createMachine("dev4")

        #expect(try await start("dev4").state == .starting)
        #expect(launches(of: dev4) == 1)
    }

    @Test func turningOnAProSettingIsRefusedAndTurningItOffNeverIs() async throws {
        try await world.createMachine("dev")
        let lapsed = Entitlement.free(.account, lapse: .ended(on: Self.ended))
        edition.set(lapsed)

        await #expect(throws: ServiceError.editionRequired(.watchdog, lapsed)) {
            try await world.supervisor.change(.watchdog(true), of: "dev")
        }
        _ = try await world.supervisor.change(.watchdog(false), of: "dev")
        edition.set(.pro())
        _ = try await world.supervisor.change(.watchdog(true), of: "dev")
        #expect(try await world.library.machine(named: "dev").watchdog == true)
    }

    @Test func aFreeMacKeepsTheMacAwakeAndStartsAtLogin() async throws {
        let dev = try await world.createMachine("dev")
        _ = try await world.supervisor.change(.keepsMacAwake(true), of: "dev")
        _ = try await world.supervisor.change(.startsAtLogin(true), of: "dev")

        _ = try await start("dev")
        let assignment = try await world.supervisor.checkIn(dev.id, worker: 7, control: FakeMachineControl())

        #expect(assignment.spec.keepsMacAwake == true)
        #expect(try await world.library.machine(named: "dev").startsAtLogin == true)
    }

    @Test func theWatchdogRestartsNothingWithoutTheEdition() async throws {
        let lapsed = Entitlement.free(.account, lapse: .unconfirmed(since: Self.ended))
        edition.set(lapsed)
        let dev = try await world.createMachine("dev")
        let control = try await world.run(dev, worker: 7)

        await #expect(throws: ServiceError.editionRequired(.watchdog, lapsed)) {
            _ = try await world.supervisor.restartForWatchdog(dev) {}
        }
        await #expect(throws: ServiceError.editionRequired(.watchdog, lapsed)) {
            try await world.supervisor.stopForWatchdog(dev)
        }
        #expect(control.stopCount == 0)
        #expect(try await status("dev").state == .running)
    }

    @Test func aFreeMacMakesASandbox() async throws {
        try await world.createMachine("dev")

        _ = try await world.supervisor.clone(CloneRequest(source: "dev", name: "dev-sandbox", preset: .agentSandbox))

        #expect(try await world.library.machines().map(\.name).sorted() == ["dev", "dev-sandbox"])
    }
}
