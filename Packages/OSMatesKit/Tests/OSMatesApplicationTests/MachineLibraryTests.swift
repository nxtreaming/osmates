import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite struct MachineLibraryTests {
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let resolvers = FakeHostResolvers([IPv4Address("192.168.50.1")!])
    let library: MachineLibrary

    init() {
        library = .fake(store: store, images: images, resolvers: resolvers, defaultUser: "dat")
    }

    func request(_ name: String = "dev", image: String = "debian-13", user: String? = nil) -> MachineRequest {
        MachineRequest(
            name: name, image: image, cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30,
            display: DisplaySpec(width: 1600, height: 900), user: user, authorizedKeys: ["ssh-ed25519 AAAA dat@mac"])
    }

    @Test func createsAMachineFromItsImage() async throws {
        let machine = try await library.create(request())

        #expect(machine.name == "dev" && machine.cpuCount == 4 && machine.diskSize == 32 << 30)
        #expect(machine.display == DisplaySpec(width: 1600, height: 900))
        #expect(machine.source == ImageSource(image: "debian-13", digest: "sha512:ab"))
        guard case .nat(let macAddress) = machine.network else {
            Issue.record("expected a NAT network")
            return
        }
        #expect(await images.requests == ["debian-13"])
        #expect(await store.baseImages[machine.id] == URL(filePath: "/fake/Images/debian-13.img"))
        let seed = try #require(await store.seeds[machine.id])
        #expect(seed.hostname == "dev" && seed.user == "dat" && seed.macAddress == macAddress)
        #expect(seed.instanceID == machine.id.description.lowercased())
        #expect(seed.authorizedKeys == ["ssh-ed25519 AAAA dat@mac"])
        #expect(seed.nameservers == [IPv4Address("192.168.50.1")!])
    }

    @Test func usesTheRequestedAccount() async throws {
        let machine = try await library.create(request(user: "builder"))
        #expect(await store.seeds[machine.id]?.user == "builder")
        #expect(machine.account == GuestAccount(user: "builder", authorizedKeys: ["ssh-ed25519 AAAA dat@mac"]))
    }

    @Test func writesTheSameSeedAgain() async throws {
        let machine = try await library.create(request())

        try await library.refreshSeed(of: machine)

        #expect(await store.rewrittenSeeds[machine.id] == [try #require(await store.seeds[machine.id])])
    }

    @Test func leavesTheSeedOfAMachineWithoutAnAccount() async throws {
        var machine = try await library.create(request())
        machine.account = nil

        try await library.refreshSeed(of: machine)

        #expect(await store.rewrittenSeeds[machine.id] == nil)
    }

    @Test func refusesUnknownImagesAndInvalidRequests() async throws {
        await #expect(throws: ServiceError.unknownImage("plan9")) { try await library.create(request(image: "plan9")) }
        await #expect(throws: ServiceError.self) { try await library.create(request("Not A Hostname")) }
        await #expect(throws: ServiceError.self) { try await library.create(request(user: "Root User")) }
        #expect(await images.requests.isEmpty)
    }

    @Test func refusesASecondMachineWithTheSameName() async throws {
        _ = try await library.create(request())
        await #expect(throws: ServiceError.machineExists("dev")) { try await library.create(request()) }
    }

    @Test func reservesANameWhileItsImageDownloads() async throws {
        await images.holdRequests()
        let first = Task { try await library.create(request()) }
        while await images.requests.isEmpty { await Task.yield() }

        await #expect(throws: ServiceError.machineExists("dev")) { try await library.create(request()) }
        // Other requests are served meanwhile.
        #expect(try await library.machines().isEmpty)

        await images.release()
        _ = try await first.value
        #expect(try await library.machines().map(\.name) == ["dev"])
    }

    @Test func reportsImageAndStorageFailures() async throws {
        await images.setFailure(TestFailure())
        await #expect(throws: ServiceError.imageUnavailable("simulated failure")) {
            try await library.create(request())
        }
        await images.setFailure(nil)
        await store.setFailure(TestFailure())
        await #expect(throws: ServiceError.storageFailed("simulated failure")) {
            try await library.create(request("web"))
        }
    }

    @Test func findsMachinesByNameOrIdentifier() async throws {
        let machine = try await library.create(request())
        #expect(try await library.machine(named: "dev") == machine)
        #expect(try await library.machine(named: machine.id.description.lowercased()) == machine)
        await #expect(throws: ServiceError.noSuchMachine("web")) { try await library.machine(named: "web") }
    }
}
