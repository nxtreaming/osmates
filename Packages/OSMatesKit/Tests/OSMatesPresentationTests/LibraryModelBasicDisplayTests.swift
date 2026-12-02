import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0114: Start with Basic Display, Start's Option alternate, for a stopped Windows machine on the engine.
extension LibraryModelTests {
    func windows(_ name: String) async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: name, operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1600, height: 900), account: GuestAccount(user: "me"))
        try await store.update(machine)
        return machine
    }

    @Test func startsAStoppedWindowsMachineOnItsBasicDisplay() async throws {
        let win = try await windows("win")
        _ = try await machine("dev", display: DisplaySpec(width: 1280, height: 800))
        let model = makeModel()
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { item(model, "win") != nil }

        #expect(item(model, "win")?.canStartWithBasicDisplay == true)
        #expect(item(model, "dev")?.canStartWithBasicDisplay == false, "a Linux machine")
        await model.startWithBasicDisplay(try #require(item(model, "dev")))
        #expect(launcher.launched.isEmpty)

        await model.startWithBasicDisplay(try #require(item(model, "win")))
        #expect(launcher.launched == [win.id])
        let assignment = try await supervisor.checkIn(win.id, worker: 7, control: control)
        #expect(assignment.spec.basicDisplay == true)
        try await supervisor.report(.running, detail: nil, for: win.id)
        try await eventually(timeout: .seconds(3)) { item(model, "win")?.state == .running }
        #expect(item(model, "win")?.canStartWithBasicDisplay == false, "a running machine")
        running.cancel()
    }
}
