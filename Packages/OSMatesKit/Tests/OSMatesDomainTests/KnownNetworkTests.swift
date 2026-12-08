import Foundation
import OSMatesDomain
import Testing

// The library's networks come from each machine's config.json and the networks that run (ADR-0148).
@Suite struct KnownNetworkTests {
    static func machine(_ name: String, _ choice: NetworkChoice) -> MachineConfiguration {
        MachineConfiguration(
            name: name, operatingSystem: .linux, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: choice.attachment(keeping: nil), account: GuestAccount(user: "me"))
    }

    static let hostOnlyLab = NetworkSpec(name: "lab", mode: .hostOnly)
    static let sharedLab = NetworkSpec(name: "lab")

    @Test func listsTheLibrarysNetworksWithTheirMachinesAndWhetherTheyRun() {
        let library = [
            Self.machine("web", .hostOnly(name: "lab")), Self.machine("dev", .hostOnly(name: "lab")),
            Self.machine("runner", .shared(name: "ci")), Self.machine("plain", .nat),
        ]
        let fromSpecFile = NetworkSpec(name: "x", externalInterface: "utun4")

        let networks = KnownNetwork.list(library: library, running: [Self.hostOnlyLab, fromSpecFile])

        #expect(
            networks == [
                KnownNetwork(spec: NetworkSpec(name: "ci"), machines: ["runner"], running: false),
                KnownNetwork(spec: Self.hostOnlyLab, machines: ["dev", "web"], running: true),
                KnownNetwork(spec: fromSpecFile, machines: [], running: true),
            ])
        #expect(
            networks.map(\.description) == [
                "ci (shared: runner)", "lab (host-only: dev, web; running)", "x (shared through utun4; running)",
            ])
    }

    @Test func aNetworkWithFixedAddressesIsListedWithItsRecord() throws {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))
        let web = Self.machine("web", .hostOnly(name: "lab"))
        let records = try NetworkRecords().assigning(
            try #require(IPv4Address("192.168.70.10")), to: dev.id, macAddress: try #require(dev.network?.macAddress),
            on: Self.hostOnlyLab, library: [dev, web])
        let made = records.spec(for: Self.hostOnlyLab)

        let networks = KnownNetwork.list(library: [dev, web], running: [made], records: records)

        #expect(networks == [KnownNetwork(spec: made, machines: ["dev", "web"], running: true)])
        #expect(networks.map(\.description) == ["lab (host-only on 192.168.70.0/24: dev, web; running)"])
        #expect(
            KnownNetwork.taking(Self.hostOnlyLab, from: web.id, library: [dev, web], running: [made], records: records)
                == nil)
        #expect(
            KnownNetwork.taking(Self.sharedLab, from: web.id, library: [dev, web], running: [made], records: records)?
                .machines == ["dev"])
    }

    @Test func aNameTheOtherKindHoldsIsTaken() {
        let dev = Self.machine("dev", .nat)
        let library = [dev, Self.machine("web", .hostOnly(name: "lab"))]

        let taken = KnownNetwork.taking(Self.sharedLab, from: dev.id, library: library, running: [])

        #expect(taken == KnownNetwork(spec: Self.hostOnlyLab, machines: ["web"]))
        #expect(KnownNetwork.taking(Self.hostOnlyLab, from: dev.id, library: library, running: []) == nil)
    }

    @Test func aMachinesOwnNetworkDoesNotTakeItsName() {
        let dev = Self.machine("dev", .hostOnly(name: "lab"))

        #expect(KnownNetwork.taking(Self.sharedLab, from: dev.id, library: [dev], running: []) == nil)
    }

    @Test func aRunningNetworkWithSettingsOfItsOwnTakesTheName() {
        let dev = Self.machine("dev", .nat)
        let running = NetworkSpec(name: "lab", subnet: IPv4Subnet("192.168.209.0/24"))

        let taken = KnownNetwork.taking(Self.sharedLab, from: dev.id, library: [dev], running: [running])

        #expect(taken == KnownNetwork(spec: running, machines: [], running: true))
        #expect(taken?.spec.isPlain == false)
    }

    @Test func aPlainRunningNetworkOfTheOtherKindTakesTheName() {
        let dev = Self.machine("dev", .nat)

        let taken = KnownNetwork.taking(Self.sharedLab, from: dev.id, library: [dev], running: [Self.hostOnlyLab])

        #expect(taken == KnownNetwork(spec: Self.hostOnlyLab, machines: [], running: true))
    }

    @Test func aPlainRunningNetworkOfTheSameKindIsJoinable() {
        let dev = Self.machine("dev", .nat)
        let library = [dev, Self.machine("web", .shared(name: "lab"))]

        #expect(KnownNetwork.taking(Self.sharedLab, from: dev.id, library: library, running: [Self.sharedLab]) == nil)
    }

    @Test func natMachinesNameNoNetwork() {
        let library = [Self.machine("dev", .nat), Self.machine("web", .nat)]

        #expect(KnownNetwork.list(library: library, running: []).isEmpty)
        #expect(library.allSatisfy { $0.daemonNetwork == nil })
    }
}
