import Foundation
import OSMatesDomain
import Testing

// ADR-0132: Apple's iCloud needs a macOS machine installed from 15 or later, and a clone may ask for the Apple Account
// again; the agent's sentence says only the person can answer.
@Suite struct MacICloudTests {
    static func macOS(_ name: String = "mac2", version: String?, isEphemeral: Bool = false) -> MachineConfiguration {
        MachineConfiguration(
            name: name, operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 2880, height: 1800, scale: 2),
            source: ImageSource(
                image: RestoreImage.catalogID, build: "26A434", version: version, installedOn: "27.0.1 (26A434)"),
            account: GuestAccount(user: "ana"), isEphemeral: isEphemeral)
    }

    @Test(arguments: [nil, "15.0", "27.0.1"]) func aMachineFrom15OnHasICloud(version: String?) {
        #expect(MacICloud.hasICloud(ImageSource(image: RestoreImage.catalogID, version: version)))
    }

    @Test(arguments: ["14.6.1", "12.7"]) func anOlderMachineHasNone(version: String) {
        #expect(!MacICloud.hasICloud(ImageSource(image: RestoreImage.catalogID, version: version)))
    }

    @Test func aMachineWithoutASourceCounts() {
        #expect(MacICloud.hasICloud(nil))
    }

    @Test(arguments: ["27.0.1", nil]) func aCloneSaysICloudMayAsk(version: String?) {
        let clone = Self.macOS(version: version)
        #expect(MacICloud.cloneNote(clone, forAgent: false) == "iCloud in mac2 may ask for your Apple Account again.")
        #expect(
            MacICloud.cloneNote(clone, forAgent: true)
                == "iCloud in mac2 may ask the person for their Apple Account again.")
    }

    @Test func noNoteForALinuxAnOlderOrAnEphemeralClone() {
        var linux = Self.macOS(version: nil)
        linux.operatingSystem = .linux
        let older = Self.macOS(version: "14.6.1")
        let ephemeral = Self.macOS(version: "27.0.1", isEphemeral: true)
        for clone in [linux, older, ephemeral] {
            #expect(MacICloud.cloneNote(clone, forAgent: false) == nil, "\(clone)")
            #expect(MacICloud.cloneNote(clone, forAgent: true) == nil, "\(clone)")
        }
    }
}
