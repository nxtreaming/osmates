import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// Shared networks follow the Mac's internet route; one that names its interface stays (ADR-0078, amended 2026-12-08).
extension VirtualMachineSupervisorTests {
    static let utun = NetworkUplink.tunnel(interface: "utun4")

    // Checked in with `control`, so that it holds a lease of its network.
    func runs(
        _ name: String, on network: NetworkChoice, with control: FakeMachineControl,
        in supervisor: VirtualMachineSupervisor, worker: Int32
    ) async throws -> NetworkLease {
        _ = try await createMachine(name, in: supervisor)
        _ = try await supervisor.change(.network(network), of: name)
        launcher.nextWorker = worker
        let machine = try await library.machine(named: name)
        _ = try await supervisor.startMachine(named: name, options: StartOptions())
        let assignment = try await supervisor.checkIn(machine.id, worker: worker, control: control)
        try await supervisor.report(WorkerReport(.running, worker: worker), for: machine.id)
        return try #require(assignment.sharedNetwork)
    }

    @Test func aSharedNetworkIsMadeAgainForANewUplinkAndItsMachinesJoinItUnderNewLeases() async throws {
        let supervisor = makeSupervisor()
        let (dev, web) = (FakeMachineControl(), FakeMachineControl())
        let devLease = try await runs("dev", on: .shared(name: "lab"), with: dev, in: supervisor, worker: 4242)
        let webLease = try await runs("web", on: .shared(name: "lab"), with: web, in: supervisor, worker: 4243)

        await supervisor.moveNetworks(to: Self.utun)

        #expect(networks.remakes == ["lab for utun4, a tunnel"])
        for (control, old) in [(dev, devLease), (web, webLease)] {
            #expect(control.networkMoves.withLock { $0 } == ["leave", "join"])
            let join = try #require(control.joins.withLock { $0.last })
            #expect(join.network == "lab" && join.uplink == Self.utun && join.keptSubnet && join.failure == nil)
            let lease = try #require(join.lease)
            #expect(lease.networkName == "lab" && lease != old)
            #expect(networks.released.contains(old))
            #expect(networks.held.contains(lease))
        }

        await supervisor.moveNetworks(to: Self.utun)
        #expect(networks.remakes.count == 1, "a network made for the uplink stays")
        #expect(dev.networkMoves.withLock { $0 }.count == 2)
    }

    // Its interface keeps the old subnet, so vmnet picks another and every guest on the network takes a new address.
    @Test func aMachineThatDoesNotLeaveCostsTheNetworkItsSubnet() async throws {
        let supervisor = makeSupervisor()
        let (dev, web) = (FakeMachineControl(), FakeMachineControl())
        _ = try await runs("dev", on: .shared(name: "lab"), with: dev, in: supervisor, worker: 4242)
        _ = try await runs("web", on: .shared(name: "lab"), with: web, in: supervisor, worker: 4243)
        dev.leaveRefusal.withLock { $0 = .controlFailed("The worker is busy.") }
        networks.keepsSubnet = false
        let logged = Mutex<[String]>([])

        await supervisor.moveNetworks(to: Self.utun) { line in logged.withLock { $0.append(line) } }

        #expect(networks.remakes == ["lab for utun4, a tunnel"])
        #expect(dev.networkMoves.withLock { $0 } == ["join"])
        #expect(web.networkMoves.withLock { $0 } == ["leave", "join"])
        for control in [dev, web] {
            let join = try #require(control.joins.withLock { $0.last })
            #expect(join.lease != nil && !join.keptSubnet)
        }
        #expect(logged.withLock { $0 }.contains { $0.hasPrefix("dev did not leave lab") })
    }

    @Test func aHostOnlyNetworkAndOneThatNamesItsInterfaceStay() async throws {
        let records = FakeNetworkRecordStore()
        let supervisor = makeSupervisor(networkRecords: records)
        _ = try await createMachine("server", in: supervisor)
        _ = try await supervisor.change(.network(.shared(name: "vpn"), interface: .named("en0")), of: "server")
        let (office, server) = (FakeMachineControl(), FakeMachineControl())
        _ = try await runs("dev", on: .hostOnly(name: "office"), with: office, in: supervisor, worker: 4242)
        launcher.nextWorker = 4243
        let machine = try await library.machine(named: "server")
        _ = try await supervisor.startMachine(named: "server", options: StartOptions())
        _ = try await supervisor.checkIn(machine.id, worker: 4243, control: server)

        await supervisor.moveNetworks(to: Self.utun)

        #expect(networks.acquired.last == NetworkSpec(name: "vpn", externalInterface: "en0"))
        #expect(networks.remakes.isEmpty)
        #expect(office.networkMoves.withLock { $0 }.isEmpty && server.networkMoves.withLock { $0 }.isEmpty)
        let info = try await supervisor.info(of: "server", includingSpace: false)
        #expect(info.networkInterface == "en0")
    }

    // Its machines hear why they have no network, and the next read of the route makes it.
    @Test func aNetworkThatWasNotMadeAgainIsMadeAtTheNextRead() async throws {
        let supervisor = makeSupervisor()
        let dev = FakeMachineControl()
        _ = try await runs("dev", on: .shared(name: "lab"), with: dev, in: supervisor, worker: 4242)
        networks.failRemakes(
            with: NetworkSetupError(
                HostNetworkProblem(step: .sharedNetwork, cause: .noAnswer(afterMilliseconds: 8000))))

        await supervisor.moveNetworks(to: Self.utun)

        let lost = try #require(dev.joins.withLock { $0.last })
        #expect(lost.lease == nil)
        #expect(lost.failure?.isEmpty == false)

        networks.failRemakes(with: nil)
        await supervisor.moveNetworks(to: Self.utun)
        #expect(networks.remakes == ["lab for utun4, a tunnel", "lab for utun4, a tunnel"])
        #expect(dev.networkMoves.withLock { $0 } == ["leave", "join", "leave", "join"])
        #expect(dev.joins.withLock { $0.last?.lease } != nil)
    }

    // A refused interface leaves the machine's fixed address elsewhere as it was.
    @Test func aNetworksInterfaceChangesOnlyWhileItDoesNotRun() async throws {
        let records = FakeNetworkRecordStore()
        let supervisor = makeSupervisor(networkRecords: records)
        _ = try await runs("dev", on: .shared(name: "lab"), with: FakeMachineControl(), in: supervisor, worker: 4242)
        _ = try await createMachine("web", in: supervisor)
        _ = try await supervisor.change(
            .network(.hostOnly(name: "office"), address: try Self.address("192.168.70.10")), of: "web")
        let addressed = records.records

        await #expect(throws: ServiceError.fixedAddressRefused(.networkRuns(network: "lab", machines: ["dev"]))) {
            _ = try await supervisor.change(.network(.shared(name: "lab"), interface: .named("en0")), of: "web")
        }
        #expect(records.records == addressed)
        #expect(records.records.record(named: "lab") == nil)
        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.change(.network(.hostOnly(name: "office"), interface: .named("en0")), of: "web")
        }

        _ = try await supervisor.change(.network(.shared(name: "vpn"), interface: .named("en0")), of: "web")
        #expect(records.records.record(named: "vpn")?.externalInterface == "en0")
        _ = try await supervisor.change(.network(.shared(name: "vpn"), interface: .route), of: "web")
        #expect(records.records.records.isEmpty)
    }
}
