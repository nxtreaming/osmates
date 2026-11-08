import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesPlatform

// A route read once until the path changes or 10 s pass (ADR-0086).
@Suite(.timeLimit(.minutes(1))) struct SystemRouteMTUTests {
    static let remote = IPAddress.ipv4(IPv4Address(0x0101_0101))

    static func routes(_ table: FakeRouteTable) -> SystemRouteMTU {
        SystemRouteMTU(lookUp: table.lookUp, now: table.now, monitorsPath: false)
    }

    static func lookUp(_ routes: SystemRouteMTU, _ address: IPAddress = remote) async -> RouteMTU {
        await withCheckedContinuation { continuation in
            routes.lookUp(toward: address) { continuation.resume(returning: $0) }
        }
    }

    @Test func knowsNothingBeforeALookUp() {
        let table = FakeRouteTable(mtu: 1492)
        #expect(Self.routes(table).known(toward: Self.remote) == nil)
        #expect(table.asked.isEmpty)
    }

    @Test func readsARouteOnceWhileThePathHolds() async {
        let table = FakeRouteTable(mtu: 1492)
        let routes = Self.routes(table)
        #expect(await Self.lookUp(routes) == .mtu(1492))
        table.set(1500)
        #expect(routes.known(toward: Self.remote) == .mtu(1492))
        #expect(await Self.lookUp(routes) == .mtu(1492))
        #expect(table.asked == [Self.remote])
    }

    @Test func readsAgainOnceThePathChanges() async {
        let table = FakeRouteTable(mtu: 1492)
        let routes = Self.routes(table)
        #expect(await Self.lookUp(routes) == .mtu(1492))
        table.set(1500)
        routes.pathChanged()
        #expect(routes.known(toward: Self.remote) == nil)
        #expect(await Self.lookUp(routes) == .mtu(1500))
    }

    // The reading from before the change is neither answered nor kept.
    @Test func readsAgainWhenThePathChangesDuringALookUp() async {
        let table = FakeRouteTable(mtu: 1500)
        let routes = Self.routes(table)
        table.duringNextLookUp {
            table.set(1492)
            routes.pathChanged()
        }
        #expect(await Self.lookUp(routes) == .mtu(1492))
        #expect(routes.known(toward: Self.remote) == .mtu(1492))
        #expect(table.asked == [Self.remote, Self.remote])
    }

    @Test func answersAPathThatKeepsChangingWithoutKeepingIt() async {
        let table = FakeRouteTable(mtu: 1492)
        let routes = Self.routes(table)
        @Sendable func changeAgain() {
            table.duringNextLookUp {
                routes.pathChanged()
                changeAgain()
            }
        }
        changeAgain()
        #expect(await Self.lookUp(routes) == .mtu(1492))
        #expect(routes.known(toward: Self.remote) == nil)
        #expect(table.asked.count == SystemRouteMTU.attempts)
    }

    @Test func readsAgainAfterTenSeconds() async {
        let table = FakeRouteTable(mtu: 1492)
        let routes = Self.routes(table)
        #expect(await Self.lookUp(routes) == .mtu(1492))
        table.set(1500)
        table.advance(by: .seconds(9))
        #expect(routes.known(toward: Self.remote) == .mtu(1492))
        table.advance(by: .seconds(1))
        #expect(routes.known(toward: Self.remote) == nil)
        #expect(await Self.lookUp(routes) == .mtu(1500))
    }

    @Test func keepsAMissingRouteToo() async {
        let table = FakeRouteTable(mtu: nil)
        let routes = Self.routes(table)
        #expect(await Self.lookUp(routes) == .unavailable)
        #expect(routes.known(toward: Self.remote) == .unavailable)
        #expect(table.asked.count == 1)
    }

    // lo0's MTU is 16384 on every Mac; nothing is sent.
    @Test(arguments: [IPAddress.ipv4(IPv4Address(0x7F00_0001)), .ipv6(.loopback)])
    func looksUpLoopbackOnLo0(address: IPAddress) async throws {
        let route = try #require(RoutingSocket.get(address))
        #expect(route.interface == "lo0")
        #expect(SystemRouteMTU.routeMTU(address) == 16384)
        #expect(RoutingSocket.interfaceMTU("lo0") == 16384)
        #expect(await Self.lookUp(SystemRouteMTU(), address) == .mtu(16384))
    }

    // Wherever this Mac reaches the internet, if it does: an MTU an IPv4 path can have.
    @Test func looksUpTheInternetRoute() {
        if let mtu = SystemRouteMTU.routeMTU(.ipv4(IPv4Address(0xC633_6401))) {
            #expect((68...65535).contains(mtu))
        }
    }
}
