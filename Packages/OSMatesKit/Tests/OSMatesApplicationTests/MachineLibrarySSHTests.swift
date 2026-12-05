import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// osmatesd keeps OSMates' ssh_config current as the library changes (ADR-0056).
extension MachineLibraryTests {
    func hosts(in text: String?) -> [String] {
        (text ?? "").components(separatedBy: "\n").filter { $0.hasPrefix("Host ") }
    }

    @Test func keepsTheSSHConfiguration() async throws {
        let dev = try await create(request())
        #expect(await store.sshKeys[dev.id] != nil, "a new machine gets its key at once")
        #expect(hosts(in: await store.writtenSSHConfigurations.last) == ["Host dev dev.osmates"])
        #expect(await store.writtenSSHConfigurations.last?.contains(store.bundle(for: dev.id).sshIdentity.path) == true)

        let web = try await library.clone(
            dev, files: nil, snapshot: nil, as: "web", isEphemeral: false, owner: nil)
        let keys = await store.sshKeys
        #expect(keys[web.id] != nil && keys[web.id] != keys[dev.id])
        #expect(
            hosts(in: await store.writtenSSHConfigurations.last) == ["Host dev dev.osmates", "Host web web.osmates"])

        try await library.delete(dev)
        #expect(hosts(in: await store.writtenSSHConfigurations.last) == ["Host web web.osmates"])

        let names = try await library.writeSSHConfiguration()
        #expect(names == [web.id: SSHNames(hostName: "web")])
    }

    @Test func servesANameThePersonUsesQualifiedOnly() async throws {
        let store = FakeMachineStore()
        let library = MachineLibrary.fake(store: store, personSSH: FakePersonSSHConfiguration(["dev*"]))
        let creation = try await library.beginCreation(request("dev1"), file: nil)
        let machine = try await library.finishLinuxCreation(creation) { _ in }

        #expect(hosts(in: await store.writtenSSHConfigurations.last) == ["Host dev1.osmates"])
        #expect(
            try await library.writeSSHConfiguration()
                == [machine.id: SSHNames(hostName: "dev1", withheld: .pattern("dev*"))])
    }

    @Test func givesAnInstalledMachineItsKeyAndHost() async throws {
        let (machine, _) = try await stageMacOS(macOSRequest())
        #expect(await store.sshKeys[machine.id] == nil)

        try await library.commitStaged(machine)

        #expect(await store.sshKeys[machine.id] != nil)
        #expect(hosts(in: await store.writtenSSHConfigurations.last) == ["Host mac mac.osmates"])
    }

    @Test func givesAMachineAnInstallationMadeBeforeARestartItsKeyAndHost() async throws {
        let (staged, _) = try await stageMacOS(macOSRequest())

        let machine = try await library.commitCreation(staged.id)

        #expect(await store.sshKeys[machine.id] != nil)
        #expect(hosts(in: await store.writtenSSHConfigurations.last) == ["Host mac mac.osmates"])
    }

    @Test func writesAgainWhenThePersonTakesAName() async throws {
        let person = FakePersonSSHConfiguration()
        let store = FakeMachineStore()
        let library = MachineLibrary.fake(store: store, personSSH: person)
        let dev = try await library.finishLinuxCreation(library.beginCreation(request(), file: nil)) { _ in }
        let writes = await store.writtenSSHConfigurations.count

        #expect(await library.sshNames(of: [dev]) == [dev.id: SSHNames(hostName: "dev")])
        #expect(await store.writtenSSHConfigurations.count == writes, "the same names are not written again")

        person.patterns = ["dev"]
        #expect(await library.sshNames(of: [dev]) == [dev.id: SSHNames(hostName: "dev", withheld: .pattern("dev"))])
        #expect(hosts(in: await store.writtenSSHConfigurations.last) == ["Host dev.osmates"])
    }

    @Test func anOlderWriteNeverLandsAfterANewerOne() async throws {
        let person = FakePersonSSHConfiguration()
        let store = FakeMachineStore()
        let library = MachineLibrary.fake(store: store, personSSH: person)
        _ = try await library.finishLinuxCreation(library.beginCreation(request(), file: nil)) { _ in }
        await store.holdSSHWrite()

        let older = Task { try await library.writeSSHConfiguration() }
        await store.untilSSHWriteIsHeld()
        person.patterns = ["dev"]
        let newer = Task { try await library.writeSSHConfiguration() }
        // Time for the newer write to reach the store, were it not to wait for the older one.
        try await Task.sleep(for: .milliseconds(100))
        await store.releaseSSHWrite()
        _ = try await (older.value, newer.value)

        #expect(hosts(in: await store.writtenSSHConfigurations.last) == ["Host dev.osmates"])
    }

    @Test func aConfigurationThatCannotBeWrittenFailsNoOperation() async throws {
        let dev = try await create(request())
        await store.setSSHConfigurationFailure(TestFailure())

        let web = try await library.clone(dev, files: nil, snapshot: nil, as: "web", isEphemeral: false, owner: nil)
        #expect(try await library.machine(named: "web") == web)
        await #expect(throws: ServiceError.self) { try await library.writeSSHConfiguration() }
    }

    @Test func keepsSharesOutOfTheSSHConfigurationsFolder() throws {
        let folder = store.sshConfiguration.deletingLastPathComponent()
        #expect(library.protectedFolders.contains(folder))
        #expect(throws: ServiceError.self) {
            try library.checkShares([SharedFolder(name: "ssh", folder: folder)])
        }
    }
}
