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

    static func copy(version: String?, isEphemeral: Bool = false) -> MachineConfiguration {
        var clone = macOS(version: version, isEphemeral: isEphemeral)
        clone.origin = MachineOrigin(machine: VirtualMachineID(), name: "mac1", keptIdentifier: true)
        return clone
    }

    // ADR-0176: a clone that keeps the identifier is a copy, ephemeral or of an older macOS too, and says so in place of
    // the note that iCloud may ask.
    @Test func aCloneThatKeptTheIdentifierSaysOnlyOneRuns() {
        let person =
            "mac2 keeps the machine identifier of mac1, so only one machine with it runs at a time. A second copy "
            + "running at once would get a new identity, and iCloud in it would ask you to sign in again."
        for clone in [Self.copy(version: "27.0.1"), Self.copy(version: "27.0.1", isEphemeral: true)] {
            #expect(MacICloud.cloneNote(clone, forAgent: false) == person)
            #expect(MacICloud.copyNote(clone, forAgent: false) == person)
            #expect(
                MacICloud.cloneNote(clone, forAgent: true)
                    == person.replacingOccurrences(of: "ask you", with: "ask the person"))
        }
        #expect(
            MacICloud.cloneNote(Self.copy(version: "14.6.1"), forAgent: false)
                == "mac2 keeps the machine identifier of mac1, so only one machine with it runs at a time.")
        #expect(MacICloud.copyNote(name: "mac2", source: "mac1") == person)
    }

    @Test func aCloneWithANewIdentifierIsNoCopy() {
        var clone = Self.macOS(version: "27.0.1")
        clone.origin = MachineOrigin(machine: VirtualMachineID(), name: "mac1")
        #expect(MacICloud.copyNote(clone, forAgent: false) == nil)
        #expect(MacICloud.cloneNote(clone, forAgent: false) == MacICloud.cloneNote(name: "mac2"))
        var linux = Self.copy(version: nil)
        linux.operatingSystem = .linux
        #expect(MacICloud.copyNote(linux, forAgent: false) == nil)
    }
}
