import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// Linux installed by hand from an ISO: an empty disk and the OSMATES disc with the Linux agent, and no seed, whose
// cloud-init would change the person's system (ADR-0204).
extension FileMachineStoreTests {
    @Test func stagesLinuxInstalledByHandWithTheAgentDiscAndNoSeed() async throws {
        let agent = root.appending(path: "osmates-agent-linux-arm64")
        let executable = Data("\u{7F}ELF a recognisable executable".utf8)
        try executable.write(to: agent)
        let store = FileMachineStore(
            library: library, sshConfiguration: root.appending(path: "SSH/config"), guestAgent: agent)
        var machine = configuration(name: "kde")
        machine.source = ImageSource(image: MachineTemplate.linuxISOID, location: "kde.iso")
        try await store.beginCreation(
            MachineCreation(id: machine.id, request: MachineRequest(template: .linuxISO, name: "kde")))

        try await store.stageInstalledByHand(machine, firmware: nil)
        try await store.commitStaged(machine.id)

        let bundle = store.bundle(for: machine.id)
        let size = try FileManager.default.attributesOfItem(atPath: bundle.rootDisk.path)[.size] as? UInt64
        #expect(size == machine.diskSize)
        let disc = try Data(contentsOf: bundle.agentDisc)
        #expect(disc.range(of: Data(AgentDisc.volumeName.utf8)) != nil)
        #expect(disc.range(of: executable) != nil)
        for (_, contents) in AgentDisc.scripts {
            #expect(disc.range(of: contents) != nil)
        }
        #expect(!FileManager.default.fileExists(atPath: bundle.seed.path))
        #expect(try await store.machines().map(\.id) == [machine.id])
    }
}
