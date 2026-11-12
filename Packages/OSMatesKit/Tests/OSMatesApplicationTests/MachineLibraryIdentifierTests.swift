import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0176: a macOS clone gets a new machine identifier unless it keeps its source's, which only a macOS source that
// has started has.
extension MachineLibraryTests {
    static let identifier = Data([0x62, 0x70, 0x6C, 0x69, 0x73, 0x74, 0x30, 0x30])

    func macOS(_ name: String = "mac") async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: name, operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2),
            source: ImageSource(image: RestoreImage.catalogID, build: "26A434", version: "27.0.1"),
            account: GuestAccount(user: "ana"))
        try await store.update(machine)
        return machine
    }

    @Test func aMacOSCloneKeepsTheIdentifierOnlyWhenAsked() async throws {
        let source = try await macOS()
        store.setMachineIdentifier(Self.identifier, of: source.id)

        let kept = try await library.clone(
            source, files: nil, snapshot: nil, as: "kept", isEphemeral: false, owner: nil, keepsIdentifier: true)
        let new = try await library.clone(source, files: nil, snapshot: nil, as: "new", isEphemeral: false, owner: nil)

        #expect(kept.origin == MachineOrigin(machine: source.id, name: source.name, keptIdentifier: true))
        #expect(store.machineIdentifier(of: kept.id) == Self.identifier)
        #expect(kept.network?.macAddress != source.network?.macAddress, "a new MAC address all the same")
        #expect(new.origin?.keptIdentifier == nil)
        #expect(store.machineIdentifier(of: new.id) == nil, "its first start makes one")
    }

    @Test func aCloneOfASnapshotKeepsTheMachinesIdentifier() async throws {
        let source = try await macOS()
        store.setMachineIdentifier(Self.identifier, of: source.id)
        let clean = SnapshotRecord(name: "clean", includesMemory: false, hardware: source.hardware)

        let kept = try await library.clone(
            source, files: library.snapshotFiles(clean, of: source), snapshot: clean, as: "kept", isEphemeral: true,
            owner: nil, keepsIdentifier: true)

        #expect(kept.origin?.keptIdentifier == true && kept.origin?.snapshot == "clean")
        #expect(store.machineIdentifier(of: kept.id) == Self.identifier)
    }

    @Test func onlyAMacOSMachineThatStartedHasOneToKeep() async throws {
        let linux = try await create(request())
        store.setMachineIdentifier(Self.identifier, of: linux.id)
        let fresh = try await macOS("fresh")

        await #expect(throws: ServiceError.identifierNotKept("dev", reason: .notMacOS)) {
            try await library.clone(
                linux, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil, keepsIdentifier: true)
        }
        await #expect(throws: ServiceError.identifierNotKept("fresh", reason: .notMadeYet)) {
            try await library.clone(
                fresh, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil, keepsIdentifier: true)
        }
        #expect(await store.clones.isEmpty, "nothing was made")
    }

    @Test func theRefusalsSayWhatToDo() {
        let notMacOS = ServiceError.identifierNotKept("dev", reason: .notMacOS).explanation
        #expect(
            notMacOS.text.description
                == "dev isn't a macOS machine: only a macOS clone keeps its source's machine identifier. Clone it with "
                + "a new identifier.")
        #expect(notMacOS.kind == .wrongInput && notMacOS.actions.isEmpty)
        let notMadeYet = ServiceError.identifierNotKept("fresh", reason: .notMadeYet).explanation
        #expect(
            notMadeYet.text.description
                == "fresh has no machine identifier yet: its first start makes one. Start fresh once and shut it "
                + "down, then clone it.")
        #expect(notMadeYet.actions == [.start(machine: "fresh", withoutNetwork: false, queue: false)])
    }
}
