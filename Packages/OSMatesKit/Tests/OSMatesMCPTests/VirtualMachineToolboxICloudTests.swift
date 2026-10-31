import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// ADR-0132: vm_clone says that iCloud in a macOS clone may ask the person for their Apple Account again, since an
// agent never handles one.
extension VirtualMachineToolboxTests {
    static let iCloud = "iCloud in"

    func cloneText(of source: MachineConfiguration, _ arguments: [String: JSONValue] = [:]) async throws -> String {
        let store = FakeMachineStore()
        try await store.update(source)
        let harness = Harness(store: store)
        var call: [String: JSONValue] = ["source": .string(source.name), "name": "mac2"]
        call.merge(arguments) { _, new in new }
        let result = try await harness.callTool("vm_clone", .object(call))
        #expect(result["isError"] != true, "\(text(result))")
        return text(result)
    }

    static func macOS(version: String?) -> MachineConfiguration {
        MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 2880, height: 1800, scale: 2),
            source: ImageSource(
                image: RestoreImage.catalogID, build: "26A434", version: version, installedOn: "27.0.1 (26A434)"),
            account: GuestAccount(user: "ana"))
    }

    @Test func aMacOSCloneSaysICloudMayAskThePerson() async throws {
        let text = try await cloneText(of: Self.macOS(version: "27.0.1"))

        #expect(text.hasSuffix("iCloud in mac2 may ask the person for their Apple Account again."), "\(text)")
        #expect(!text.contains("your Apple Account"))
    }

    @Test func anEphemeralCloneSaysNothingOfICloud() async throws {
        let text = try await cloneText(of: Self.macOS(version: "27.0.1"), ["ephemeral": true])

        #expect(text.contains("It is deleted when it stops.") && !text.contains(Self.iCloud), "\(text)")
    }

    @Test func aCloneOfAnOlderMacOSSaysNothingOfICloud() async throws {
        let text = try await cloneText(of: Self.macOS(version: "14.6.1"))

        #expect(!text.contains(Self.iCloud), "\(text)")
    }

    @Test func aLinuxCloneSaysNothingOfICloud() async throws {
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))

        let result = try await harness.callTool("vm_clone", ["source": "dev", "name": "scratch"])

        #expect(result["isError"] != true && !text(result).contains(Self.iCloud), "\(text(result))")
    }
}
