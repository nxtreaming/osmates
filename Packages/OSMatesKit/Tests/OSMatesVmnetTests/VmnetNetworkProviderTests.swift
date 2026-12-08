import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import Synchronization
import Testing

@testable import OSMatesVmnet

@Suite(.timeLimit(.minutes(1))) struct VmnetNetworkProviderTests {
    final class Creates: Sendable {
        let count = Mutex(0)
        let gate = Mutex<[CheckedContinuation<Void, Never>]>([])

        func create(_ spec: NetworkSpec) async throws -> VmnetNetwork {
            await pass()
            throw VmnetError.noAnswer(.createNetwork, after: .seconds(8))
        }

        func create(_ spec: NetworkSpec, from networks: StandInNetworks) async -> VmnetNetwork {
            await pass()
            return networks.network(spec.name)
        }

        private func pass() async {
            count.withLock { $0 += 1 }
            await withCheckedContinuation { continuation in gate.withLock { $0.append(continuation) } }
        }

        func release() {
            let waiting = gate.withLock { gate in
                defer { gate = [] }
                return gate
            }
            for continuation in waiting {
                continuation.resume()
            }
        }

        var waiting: Int { gate.withLock { $0.count } }
    }

    static func expectNoAnswer(_ result: Result<NetworkLease, any Error>) {
        #expect(throws: NetworkSetupError.self) { try result.get() }
        if case .failure(let error as NetworkSetupError) = result {
            #expect(error.problem.step == .sharedNetwork)
            #expect(error.problem.cause == .noAnswer(afterMilliseconds: 8000))
        }
    }

    // A network vmnet never makes stands for a slow create, which both requests share. The create is let go only once
    // both wait for it.
    @Test func requestsForOneNameShareItsCreate() async throws {
        let creates = Creates()
        let provider = VmnetNetworkProvider { try await creates.create($0) }
        let spec = NetworkSpec(name: "shared")
        async let first = Result { try await provider.acquire(spec) }
        async let second = Result { try await provider.acquire(spec) }
        try await eventually { provider.requests(waitingFor: "shared") == 2 && creates.waiting == 1 }
        #expect(await provider.networks().isEmpty)
        creates.release()
        let results = await [first, second]
        #expect(creates.count.withLock { $0 } == 1)
        for result in results {
            Self.expectNoAnswer(result)
        }
        #expect(provider.requests(waitingFor: "shared") == 0)
    }

    // One name, one kind: a request for the name another spec is being made under names that spec (ADR-0148).
    @Test func aTakenNameNamesTheRunningSpec() async throws {
        let creates = Creates()
        let provider = VmnetNetworkProvider { try await creates.create($0) }
        let shared = NetworkSpec(name: "lab")
        let first = Task { await Result { try await provider.acquire(shared) } }
        try await eventually { creates.waiting == 1 }

        await #expect(throws: NetworkNameTaken(running: shared)) {
            try await provider.acquire(NetworkSpec(name: "lab", mode: .hostOnly))
        }
        #expect(provider.requests(waitingFor: "lab") == 1)
        creates.release()
        Self.expectNoAnswer(await first.value)
        #expect(provider.requests(waitingFor: "lab") == 0)
    }

    // A lease the provider does not know, as one released twice, changes nothing.
    @Test func releasingAnUnknownLeaseChangesNothing() async {
        let provider = VmnetNetworkProvider { _ in throw VmnetError.noAnswer(.createNetwork, after: .seconds(8)) }

        await provider.release(NetworkLease(networkName: "lab"))

        #expect(await provider.networks().isEmpty)
    }

    // ADR-0148 decision 4 with networks that are made: one lives while a lease or a waiting request holds it, and goes
    // once.
    @Test func keepsANetworkWhileAnotherLeaseHoldsIt() async throws {
        let networks = StandInNetworks()
        let provider = VmnetNetworkProvider { networks.network($0.name) }
        let spec = NetworkSpec(name: "lab", mode: .hostOnly)
        let first = try await provider.acquire(spec)
        let second = try await provider.acquire(spec)

        await provider.release(first)
        await networks.settled()
        #expect(await provider.networks() == [spec])
        #expect(networks.released.isEmpty)

        await provider.release(second)
        #expect(await provider.networks().isEmpty)
        try await networks.untilReleased(["lab"])
        await provider.release(second)
        await provider.release(first)
        await networks.settled()
        #expect(networks.released == ["lab"])
    }

    // A shared network is made with the tunnel the Mac's internet route enters, and its leases keep comparing with the
    // spec asked; a host-only one and one that names its interface are made as asked (ADR-0078 point 12, amended).
    @Test func aSharedNetworkIsMadeForTheTunnelAndLeasedByItsSpec() async throws {
        let networks = StandInNetworks()
        let made = Mutex<[NetworkSpec]>([])
        let provider = VmnetNetworkProvider(
            uplink: { .tunnel(interface: "utun7") },
            create: { spec in
                made.withLock { $0.append(spec) }
                return networks.network(spec.name)
            })
        let lab = NetworkSpec(name: "lab")
        let first = try await provider.acquire(lab)
        let second = try await provider.acquire(lab)
        let hostOnly = try await provider.acquire(NetworkSpec(name: "office", mode: .hostOnly))
        let named = try await provider.acquire(NetworkSpec(name: "vpn", externalInterface: "utun2"))

        #expect(
            made.withLock { $0 } == [
                NetworkSpec(name: "lab", externalInterface: "utun7"), NetworkSpec(name: "office", mode: .hostOnly),
                NetworkSpec(name: "vpn", externalInterface: "utun2"),
            ])
        #expect(await provider.networks().first == lab)
        for lease in [first, second, hostOnly, named] {
            await provider.release(lease)
        }
        await networks.settled()
    }

    // A shared network that names no interface is made again for a new uplink, on its subnet, once the old one was let
    // go: vmnet refuses a subnet while an interface runs on another network. Its leases stay and name the new one; a
    // host-only network and one that names its interface stay (ADR-0078, amended 2026-12-08).
    @Test func aSharedNetworkIsMadeAgainForANewUplinkOnItsSubnet() async throws {
        let networks = StandInNetworks()
        let uplink = Mutex(NetworkUplink.default)
        let made = Mutex<[(spec: NetworkSpec, released: [String])]>([])
        let count = Mutex(0)
        let subnet = try #require(IPv4Subnet("192.168.66.0/24"))
        let provider = VmnetNetworkProvider(
            uplink: { uplink.withLock { $0 } }, subnet: { _ in subnet },
            create: { spec in
                made.withLock { $0.append((spec, networks.released)) }
                let number = count.withLock { count in
                    count += 1
                    return count
                }
                return networks.network("\(spec.name)#\(number)")
            })
        let lab = NetworkSpec(name: "lab")
        let first = try await provider.acquire(lab)
        let second = try await provider.acquire(lab)
        let office = try await provider.acquire(NetworkSpec(name: "office", mode: .hostOnly))
        let vpn = try await provider.acquire(NetworkSpec(name: "vpn", externalInterface: "en0"))
        #expect(await provider.networks(notMadeFor: .default).isEmpty)

        uplink.withLock { $0 = .tunnel(interface: "utun4") }
        #expect(await provider.networks(notMadeFor: .tunnel(interface: "utun4")) == ["lab"])
        let remade = try await provider.remake("lab", for: .tunnel(interface: "utun4"))

        #expect(remade == NetworkRemake(keptSubnet: true))
        let last = try #require(made.withLock { $0.last })
        #expect(last.spec == NetworkSpec(name: "lab", subnet: subnet, externalInterface: "utun4"))
        #expect(last.released == ["lab#1"], "the old network went before the new one was asked for")
        #expect(await provider.networks(notMadeFor: .tunnel(interface: "utun4")).isEmpty)
        #expect(await provider.networks(notMadeFor: .default) == ["lab"])
        #expect(await provider.networks().map(\.name) == ["lab", "office", "vpn"])
        #expect(await provider.networks().first == lab, "leases keep comparing with the spec asked")
        let third = try await provider.acquire(lab)

        await provider.release(office)
        #expect(try await provider.remake("office", for: .default) == nil, "a network nobody holds is not made")
        for lease in [first, second, third, vpn] {
            await provider.release(lease)
        }
        await networks.settled()
    }

    // vmnet refuses the old subnet while a machine that did not leave keeps an interface on it, and then picks one.
    @Test func aRefusedSubnetIsLeftToVmnet() async throws {
        let networks = StandInNetworks()
        let made = Mutex<[NetworkSpec]>([])
        let provider = VmnetNetworkProvider(
            subnet: { _ in IPv4Subnet("192.168.66.0/24")! },
            create: { spec in
                let count = made.withLock { made in
                    made.append(spec)
                    return made.count
                }
                if count == 2 {
                    throw VmnetError.refused(.createNetwork, status: 1001)
                }
                return networks.network("lab#\(count)")
            })
        let lease = try await provider.acquire(NetworkSpec(name: "lab"))

        let remade = try await provider.remake("lab", for: .tunnel(interface: "utun4"))

        #expect(remade == NetworkRemake(keptSubnet: false))
        #expect(
            made.withLock { $0 }.map(\.subnet) == [nil, IPv4Subnet("192.168.66.0/24"), nil],
            "the old subnet, then none")
        #expect(made.withLock { $0 }.last?.externalInterface == "utun4")
        await provider.release(lease)
        await networks.settled()
    }

    // A remake vmnet does not answer leaves the name to its leases without a network, until a remake or a request
    // makes one.
    @Test func aNetworkThatWasNotMadeAgainIsMadeByTheNextRemake() async throws {
        let networks = StandInNetworks()
        let fails = Mutex(false)
        let made = Mutex<[NetworkSpec]>([])
        let provider = VmnetNetworkProvider(
            subnet: { _ in IPv4Subnet("192.168.66.0/24")! },
            create: { spec in
                made.withLock { $0.append(spec) }
                if fails.withLock({ $0 }) { throw VmnetError.noAnswer(.createNetwork, after: .seconds(8)) }
                return networks.network("lab")
            })
        let lease = try await provider.acquire(NetworkSpec(name: "lab"))
        fails.withLock { $0 = true }

        await #expect(throws: NetworkSetupError.self) {
            _ = try await provider.remake("lab", for: .tunnel(interface: "utun4"))
        }
        #expect(await provider.networks().isEmpty)
        #expect(await provider.networks(notMadeFor: .tunnel(interface: "utun4")) == ["lab"])

        fails.withLock { $0 = false }
        #expect(try await provider.remake("lab", for: .default) == NetworkRemake(keptSubnet: true))
        #expect(made.withLock { $0 }.last == NetworkSpec(name: "lab", subnet: IPv4Subnet("192.168.66.0/24")))
        #expect(await provider.networks() == [NetworkSpec(name: "lab")])
        await provider.release(lease)
        await networks.settled()
    }

    // Whichever request resumes first from the create they share, the first lease's release leaves the network to the
    // other.
    @Test func aRequestWaitingOnTheCreateKeepsTheNetwork() async throws {
        let networks = StandInNetworks()
        let creates = Creates()
        let provider = VmnetNetworkProvider { await creates.create($0, from: networks) }
        let spec = NetworkSpec(name: "lab", mode: .hostOnly)
        let first = Task { try await provider.acquire(spec) }
        let second = Task { try await provider.acquire(spec) }
        try await eventually { provider.requests(waitingFor: "lab") == 2 && creates.waiting == 1 }

        creates.release()
        await provider.release(try await first.value)
        let lease = try await second.value

        await networks.settled()
        #expect(await provider.networks() == [spec])
        #expect(networks.released.isEmpty && creates.count.withLock { $0 } == 1)
        await provider.release(lease)
        try await networks.untilReleased(["lab"])
    }

    @Test func aNameTakesTheOtherKindOnceItsLastLeaseEnds() async throws {
        let networks = StandInNetworks()
        let provider = VmnetNetworkProvider { networks.network("\($0.mode.label):\($0.name)") }
        let shared = NetworkSpec(name: "lab")
        let hostOnly = NetworkSpec(name: "lab", mode: .hostOnly)
        let lease = try await provider.acquire(shared)
        await #expect(throws: NetworkNameTaken(running: shared)) {
            try await provider.acquire(hostOnly)
        }

        await provider.release(lease)
        let other = try await provider.acquire(hostOnly)

        #expect(await provider.networks() == [hostOnly])
        try await networks.untilReleased(["shared:lab"])
        await provider.release(other)
        try await networks.untilReleased(["shared:lab", "host-only:lab"])
    }

    // The order that hung under load: a request that comes once the shared create has failed makes its own, which
    // vmnet answers or not on its own.
    @Test func aRequestAfterAFailedCreateMakesItsOwn() async throws {
        let creates = Creates()
        let provider = VmnetNetworkProvider { try await creates.create($0) }
        let spec = NetworkSpec(name: "shared")
        let first = Task { await Result { try await provider.acquire(spec) } }
        try await eventually { creates.waiting == 1 }
        creates.release()
        Self.expectNoAnswer(await first.value)
        #expect(provider.requests(waitingFor: "shared") == 0)

        let second = Task { await Result { try await provider.acquire(spec) } }
        try await eventually { creates.waiting == 1 }
        #expect(provider.requests(waitingFor: "shared") == 1)
        creates.release()

        Self.expectNoAnswer(await second.value)
        #expect(creates.count.withLock { $0 } == 2)
    }

    // Each request for a network waits until This Network's listener has closed it out, the ones that came while it ran
    // as well as the one that made it; a close-out that fails fails them all, and the next request tries again.
    @Test func everyRequestWaitsForTheCloseOutAndOneThatFailedRunsAgain() async throws {
        struct NotClosedOut: Error {}
        let runs = Mutex(0)
        let gate = Mutex<[CheckedContinuation<Void, Never>]>([])
        let fails = Mutex(true)
        let admissions = NetworkAdmissions()
        admissions.admit {
            runs.withLock { $0 += 1 }
            await withCheckedContinuation { continuation in gate.withLock { $0.append(continuation) } }
            if fails.withLock({ $0 }) { throw NotClosedOut() }
        }
        func release() {
            for continuation in gate.withLock({ gate in
                defer { gate = [] }
                return gate
            }) {
                continuation.resume()
            }
        }
        let done = Mutex(0)
        let first = Task { () -> Result<Void, any Error> in
            defer { done.withLock { $0 += 1 } }
            return await Result { try await admissions.admitted("shared") }
        }
        let second = Task { () -> Result<Void, any Error> in
            defer { done.withLock { $0 += 1 } }
            return await Result { try await admissions.admitted("shared") }
        }
        try await eventually { gate.withLock { $0.count } == 1 }
        try await Task.sleep(for: .milliseconds(20))
        #expect(done.withLock { $0 } == 0, "no request has its lease before the close-out")
        release()
        for result in [await first.value, await second.value] {
            #expect(throws: NotClosedOut.self) { try result.get() }
        }
        #expect(runs.withLock { $0 } == 1)

        fails.withLock { $0 = false }
        let third = Task { await Result { try await admissions.admitted("shared") } }
        try await eventually { gate.withLock { $0.count } == 1 }
        release()
        try await third.value.get()
        try await admissions.admitted("shared")
        #expect(runs.withLock { $0 } == 2, "once closed out, a network needs it no more")

        admissions.forget("shared")
        let fourth = Task { await Result { try await admissions.admitted("shared") } }
        try await eventually { gate.withLock { $0.count } == 1 }
        release()
        try await fourth.value.get()
        #expect(runs.withLock { $0 } == 3, "a network made again under its name is closed out again")
    }
}
