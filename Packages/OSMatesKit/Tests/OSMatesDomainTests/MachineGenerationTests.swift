import Foundation
import OSMatesDomain
import Testing

@Suite struct MachineGenerationTests {
    @Test func holdsOnlyOnTheVolumeItWasGivenOn() {
        let generation = MachineGeneration.random(onVolume: "A")
        #expect(generation.holds(onVolume: "A"))
        #expect(!generation.holds(onVolume: "B"))
        #expect(!generation.holds(onVolume: nil))
        #expect(MachineGeneration.random(onVolume: nil).holds(onVolume: nil), "a volume without a UUID cannot tell")
    }

    @Test func isNewEachTime() {
        #expect(MachineGeneration.random(onVolume: "A").value != MachineGeneration.random(onVolume: "A").value)
    }

    @Test func goesFromTheConfigurationIntoTheSpec() throws {
        let generation = MachineGeneration.random(onVolume: "A")
        let machine = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, account: GuestAccount(user: "dat"), generation: generation)
        let bundle = MachineBundle(library: URL(filePath: "/library"), id: machine.id)
        #expect(machine.spec(in: bundle).generation == generation)
        let decoded = try MachineConfiguration.decode(machine.encoded())
        #expect(decoded.generation == generation)
    }

    // The worker gets it with the spec, over XPC.
    @Test func goesWithTheSpec() throws {
        let generation = MachineGeneration.random(onVolume: "A")
        let spec = VirtualMachineSpec(
            name: "win", cpuCount: 4, memorySize: 8 << 30,
            boot: .firmware(FirmwareBoot(code: URL(filePath: "/firmware.fd"), variables: URL(filePath: "/nvram.bin"))),
            savedState: .snapshot(URL(filePath: "/snapshot", directoryHint: .isDirectory)), generation: generation)
        let decoded = try JSONDecoder().decode(VirtualMachineSpec.self, from: JSONEncoder().encode(spec))
        #expect(decoded.generation == generation)
        #expect(decoded.savedState == spec.savedState)
    }

    @Test func namesTheFilesOfASavedState() {
        let files = SavedStateFiles(
            url: URL(filePath: "/library/win.osmatesvm/snapshots/x", directoryHint: .isDirectory))
        #expect(files.memory.lastPathComponent == "memory.bin")
        #expect(files.machineState.lastPathComponent == "machine.plist")
        #expect(files.virtualizationState.lastPathComponent == "state.vzvmsave")
        #expect(SavedStateFiles.spaceNeeded(forMemory: 8 << 30) == 9 << 30)
    }
}
