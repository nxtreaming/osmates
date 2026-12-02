import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A library machine's fixed address on a shared or host-only network is its network's record's, which osmatesd makes
// the network from and changes only while the network does not run (ADR-0148 point 8, amended).
extension VirtualMachineSupervisorTests {
    static func address(_ text: String) throws -> IPv4Address {
        try #require(IPv4Address(text))
    }

    static let lab = NetworkSpec(name: "lab", mode: .hostOnly)

    // Started and checked in, so that it holds a lease of its network.
    func runs(_ name: String, in supervisor: VirtualMachineSupervisor, worker: Int32 = 4242) async throws {
        launcher.nextWorker = worker
        let machine = try await library.machine(named: name)
        _ = try await supervisor.startMachine(named: name, options: StartOptions())
        _ = try await supervisor.checkIn(machine.id, worker: worker, control: FakeMachineControl())
        try await supervisor.report(WorkerReport(.running, worker: worker), for: machine.id)
    }

    @Test func aFixedAddressIsTheNetworksRecordsAndItsStartMakesTheNetworkWithIt() async throws {
        let records = FakeNetworkRecordStore()
        let supervisor = makeSupervisor(networkRecords: records)
        _ = try await createMachine(in: supervisor)

        let info = try await supervisor.change(
            .network(.hostOnly(name: "lab"), address: try Self.address("192.168.70.10")), of: "dev")

        let dev = try await library.machine(named: "dev")
        let mac = try #require(dev.network?.macAddress)
        #expect(dev.daemonNetwork == Self.lab)
        #expect(info.fixedAddress == (try Self.address("192.168.70.10")))
        let record = try #require(records.records.record(named: "lab"))
        #expect(record.subnet == IPv4Subnet("192.168.70.0/24"))
        #expect(
            record.addresses == [
                FixedAddress(machine: dev.id, macAddress: mac, address: try Self.address("192.168.70.10"))
            ])

        try await runs("dev", in: supervisor)

        #expect(networks.acquired.last == record.spec)
        let listing = try await supervisor.library(includingSpace: false)
        #expect(listing.networks == [KnownNetwork(spec: record.spec, machines: ["dev"], running: true)])
        #expect(
            try await supervisor.info(of: "dev", includingSpace: false).fixedAddress
                == (try Self.address("192.168.70.10")))
    }

    @Test func anAddressAnotherMachineHoldsIsRefused() async throws {
        let records = FakeNetworkRecordStore()
        let supervisor = makeSupervisor(networkRecords: records)
        _ = try await createMachine(in: supervisor)
        _ = try await createMachine("web", in: supervisor)
        _ = try await supervisor.change(
            .network(.hostOnly(name: "lab"), address: try Self.address("192.168.70.10")), of: "dev")

        let taken = ServiceError.fixedAddressRefused(
            .taken(try Self.address("192.168.70.10"), network: "lab", machine: "dev"))
        await #expect(throws: taken) {
            _ = try await supervisor.change(
                .network(.hostOnly(name: "lab"), address: try Self.address("192.168.70.10")), of: "web")
        }
        #expect(NetworkChoice(try await library.machine(named: "web").network) == .nat)
        #expect(records.records.record(named: "lab")?.addresses.count == 1)
    }

    @Test func aNewAddressWaitsUntilNoOtherMachineRunsOnTheNetwork() async throws {
        let records = FakeNetworkRecordStore()
        let supervisor = makeSupervisor(networkRecords: records)
        _ = try await createMachine(in: supervisor)
        _ = try await createMachine("web", in: supervisor)
        _ = try await supervisor.change(
            .network(.hostOnly(name: "lab"), address: try Self.address("192.168.70.10")), of: "dev")
        try await runs("dev", in: supervisor)

        let refusal = ServiceError.fixedAddressRefused(.networkRuns(network: "lab", machines: ["dev"]))
        await #expect(throws: refusal) {
            _ = try await supervisor.change(
                .network(.hostOnly(name: "lab"), address: try Self.address("192.168.70.11")), of: "web")
        }
        #expect(NetworkChoice(try await library.machine(named: "web").network) == .nat)
        #expect(refusal.explanation.kind == .temporary)

        // Joining without one changes nothing of the running network.
        _ = try await supervisor.change(.network(.hostOnly(name: "lab")), of: "web")
        #expect(records.records.record(named: "lab")?.addresses.map(\.address.description) == ["192.168.70.10"])
    }

    // A network another machine's start is still making runs already: it is made from the record it read.
    @Test func aNewAddressWaitsWhileItsNetworkIsBeingMade() async throws {
        let records = FakeNetworkRecordStore()
        let supervisor = makeSupervisor(networkRecords: records)
        _ = try await createMachine(in: supervisor)
        _ = try await createMachine("web", in: supervisor)
        _ = try await supervisor.change(.network(.hostOnly(name: "lab")), of: "web")
        let web = try await library.machine(named: "web")
        launcher.nextWorker = 4242
        _ = try await supervisor.startMachine(named: "web", options: StartOptions())
        networks.holdNextAcquire()
        let checkIn = Task { try await supervisor.checkIn(web.id, worker: 4242, control: FakeMachineControl()) }
        try await eventually(every: .milliseconds(5)) { networks.heldAcquires == 1 }

        let refusal = ServiceError.fixedAddressRefused(.networkRuns(network: "lab", machines: ["web"]))
        await #expect(throws: refusal) {
            _ = try await supervisor.change(
                .network(.hostOnly(name: "lab"), address: try Self.address("192.168.70.10")), of: "dev")
        }
        networks.answerHeldAcquires()
        _ = try await checkIn.value

        #expect(records.records.records.isEmpty)
        #expect(NetworkChoice(try await library.machine(named: "dev").network) == .nat)
        #expect(networks.acquired == [Self.lab])
    }

    // Two machines asking for one address at once: the record and the configurations agree on the one that got it.
    @Test func twoChangesAtOnceAgreeOnWhoHoldsTheAddress() async throws {
        let records = FakeNetworkRecordStore()
        let supervisor = makeSupervisor(networkRecords: records)
        _ = try await createMachine(in: supervisor)
        _ = try await createMachine("web", in: supervisor)
        let address = try Self.address("192.168.70.10")
        await store.holdListings()
        async let dev = Result {
            try await supervisor.change(.network(.hostOnly(name: "lab"), address: address), of: "dev")
        }
        async let web = Result {
            try await supervisor.change(.network(.hostOnly(name: "lab"), address: address), of: "web")
        }
        try await eventually { await store.waitingListings >= 2 }
        await store.releaseListings()
        let results = [("dev", await dev), ("web", await web)]

        let held = results.filter { (try? $0.1.get()) != nil }.map(\.0)
        try #require(held.count == 1, "\(results)")
        let (holder, other) = held == ["dev"] ? ("dev", "web") : ("web", "dev")
        let refused = try #require(results.first { $0.0 == other }?.1)
        #expect(throws: ServiceError.fixedAddressRefused(.taken(address, network: "lab", machine: holder))) {
            try refused.get()
        }
        let machine = try await library.machine(named: holder)
        #expect(records.records.record(named: "lab")?.addresses.map(\.machine) == [machine.id])
        #expect(machine.daemonNetwork == Self.lab)
        #expect(NetworkChoice(try await library.machine(named: other).network) == .nat)
        #expect(try await supervisor.info(of: holder, includingSpace: false).fixedAddress == address)
    }

    // A /24 this Mac reaches already, as its Wi-Fi's or a VPN's, would be hidden from it by the network.
    @Test func aSubnetTheMacReachesIsRefused() async throws {
        let records = FakeNetworkRecordStore()
        let host = FakeHostNetwork()
        host.route(try #require(IPv4Subnet("10.0.0.0/8")), through: "utun4")
        host.route(try #require(IPv4Subnet("192.168.1.0/24")), through: "en0")
        let supervisor = makeSupervisor(networkRecords: records, hostNetwork: host)
        _ = try await createMachine(in: supervisor)

        let vpn = ServiceError.fixedAddressRefused(
            .subnetRouted(try #require(IPv4Subnet("10.77.0.0/24")), interface: "utun4"))
        await #expect(throws: vpn) {
            _ = try await supervisor.change(
                .network(.hostOnly(name: "lab"), address: try Self.address("10.77.0.10")), of: "dev")
        }
        let lan = ServiceError.fixedAddressRefused(
            .subnetRouted(try #require(IPv4Subnet("192.168.1.0/24")), interface: "en0"))
        await #expect(throws: lan) {
            _ = try await supervisor.change(
                .network(.hostOnly(name: "lab"), address: try Self.address("192.168.1.20")), of: "dev")
        }
        #expect(records.records.records.isEmpty)
        #expect(NetworkChoice(try await library.machine(named: "dev").network) == .nat)

        _ = try await supervisor.change(
            .network(.hostOnly(name: "lab"), address: try Self.address("192.168.70.10")), of: "dev")
        #expect(records.records.record(named: "lab")?.subnet == IPv4Subnet("192.168.70.0/24"))
    }

    @Test func anAddressThatGoesWhileItsNetworkRunsGoesWhenTheNetworkIsMadeAgain() async throws {
        let records = FakeNetworkRecordStore()
        let supervisor = makeSupervisor(networkRecords: records)
        _ = try await createMachine(in: supervisor)
        _ = try await createMachine("web", in: supervisor)
        _ = try await supervisor.change(
            .network(.hostOnly(name: "lab"), address: try Self.address("192.168.70.10")), of: "dev")
        _ = try await supervisor.change(
            .network(.hostOnly(name: "lab"), address: try Self.address("192.168.70.11")), of: "web")
        let made = try #require(records.records.record(named: "lab")).spec
        try await runs("web", in: supervisor)

        _ = try await supervisor.change(.network(.nat), of: "dev")

        #expect(records.records.record(named: "lab")?.spec == made)
        #expect(try await supervisor.info(of: "dev", includingSpace: false).fixedAddress == nil)
        let web = try await library.machine(named: "web")
        let lease = try #require(networks.held.first)
        try await supervisor.report(WorkerReport(.stopped, worker: 4242), for: web.id)
        try await eventually(every: .milliseconds(5)) { networks.released.contains(lease) }

        try await runs("web", in: supervisor, worker: 4243)

        let kept = try #require(records.records.record(named: "lab"))
        #expect(kept.addresses.map(\.address.description) == ["192.168.70.11"])
        #expect(networks.acquired.last == kept.spec)
    }

    @Test func aNetworkChangeWithoutAnAddressTakesTheAddressAway() async throws {
        let records = FakeNetworkRecordStore()
        let supervisor = makeSupervisor(networkRecords: records)
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.change(
            .network(.hostOnly(name: "lab"), address: try Self.address("192.168.70.10")), of: "dev")

        _ = try await supervisor.change(.network(.hostOnly(name: "lab")), of: "dev")

        #expect(records.records.records.isEmpty)
        #expect(try await supervisor.info(of: "dev", includingSpace: false).fixedAddress == nil)
        try await runs("dev", in: supervisor)
        #expect(networks.acquired.last == Self.lab)
    }

    @Test func natTakesNoFixedAddress() async throws {
        let supervisor = makeSupervisor(networkRecords: FakeNetworkRecordStore())
        _ = try await createMachine(in: supervisor)

        await #expect(throws: ServiceError.fixedAddressRefused(.needsNamedNetwork)) {
            _ = try await supervisor.change(.network(.nat, address: try Self.address("192.168.70.10")), of: "dev")
        }
    }

    @Test func aRecordThatCannotBeWrittenChangesNothing() async throws {
        let records = FakeNetworkRecordStore()
        records.failSaves()
        let supervisor = makeSupervisor(networkRecords: records)
        _ = try await createMachine(in: supervisor)

        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.change(
                .network(.hostOnly(name: "lab"), address: try Self.address("192.168.70.10")), of: "dev")
        }
        #expect(NetworkChoice(try await library.machine(named: "dev").network) == .nat)
    }
}
