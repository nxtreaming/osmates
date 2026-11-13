import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The command line and MCP show the refusal in these words.
@Suite(.timeLimit(.minutes(1))) struct NestedVirtualizationRefusalTests {
    let world = UpdateWorld()

    @Test(arguments: [true, false])
    func aMacOSMachineRefusesItInApplesWords(_ on: Bool) async throws {
        let mac = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"))
        try await world.store.update(mac)

        await #expect(
            throws: ServiceError.settingOutOfRange("Apple offers no nested virtualization for macOS machines.")
        ) {
            _ = try await world.supervisor.change(.nestedVirtualization(on), of: "mac")
        }
        #expect(try await world.library.machine(named: "mac").nestedVirtualization == nil)
    }
}
