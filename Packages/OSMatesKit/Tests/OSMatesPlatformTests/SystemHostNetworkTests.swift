import Foundation
import OSMatesDomain
import OSMatesExpectations
import Testing

@testable import OSMatesPlatform

// A routing-table lookup and socketfilterfw(8), with a script in its place (ADR-0078).
@Suite(.timeLimit(.minutes(1))) struct SystemHostNetworkTests {
    func script(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-firewall-\(UUID().uuidString)")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @Test func routesLoopbackThroughLo0() throws {
        let route = try #require(SystemHostNetwork().route(toward: IPv4Address(0x7F00_0001)))
        #expect(route == HostRoute(interface: "lo0", isTunnel: false))
        #expect(SystemHostNetwork().mtu(toward: IPv4Address(0x7F00_0001)) == 16384)
    }

    // Every Mac routes 127.0.0.0/8 through lo0; only the default route, or a full tunnel's halves, cover RFC 5737's
    // documentation range (ADR-0148 point 8, amended).
    @Test func findsTheRoutesOfItsOwnIntoASubnet() throws {
        let network = SystemHostNetwork()
        #expect(network.interface(routing: try #require(IPv4Subnet("127.0.5.0/24"))) == "lo0")
        #expect(network.interface(routing: try #require(IPv4Subnet("198.51.100.0/24"))) == nil)
        let routes = RoutingSocket.ipv4Routes()
        #expect(routes.contains { $0.destination == IPv4Subnet("127.0.0.0/8") && $0.interface == "lo0" }, "\(routes)")
        #expect(routes.allSatisfy { !$0.interface.isEmpty && $0.destination.prefixLength <= 32 })
    }

    // Wherever this Mac reaches the internet, if it does, with an MTU an IPv4 path can have; nothing is sent.
    @Test func looksUpTheInternetRoute() {
        let network = SystemHostNetwork()
        if let route = network.internetRoute() {
            #expect(!route.interface.isEmpty && route.interface.count <= 15)
            #expect(network.internetMTU().map { (68...65535).contains($0) } ?? true)
        }
    }

    // macOS keeps utun interfaces for tunnels of its own, as a VPN's are; Wi-Fi and Ethernet are not point-to-point.
    @Test func tellsATunnelByItsFlags() {
        #expect(!SystemHostNetwork.isPointToPoint("lo0"))
        #expect(!SystemHostNetwork.isPointToPoint("nw0"))
        let names = Self.interfaces()
        for name in names where name.hasPrefix("utun") {
            #expect(SystemHostNetwork.isPointToPoint(name), "\(name)")
        }
        for name in names where name.hasPrefix("en") {
            #expect(!SystemHostNetwork.isPointToPoint(name), "\(name)")
        }
    }

    static func interfaces() -> [String] {
        guard let list = if_nameindex() else { return [] }
        defer { if_freenameindex(list) }
        var names: [String] = []
        var entry = list
        while entry.pointee.if_index != 0 {
            names.append(String(cString: entry.pointee.if_name))
            entry += 1
        }
        return names
    }

    @Test func readsTheFirewallsLines() async throws {
        let tool = try script("echo 'Firewall is disabled. (State = 0)'\necho '  Firewall stealth mode is off  '")
        defer { try? FileManager.default.removeItem(at: tool) }
        // A busy host can take seconds to start a shell.
        let lines = await SystemHostNetwork(firewallTool: tool, arguments: [], limit: .seconds(30)).firewallState()
        #expect(lines == ["Firewall is disabled. (State = 0)", "Firewall stealth mode is off"])
    }

    // The tool outlives the suite's limit: only giving up answers, says so, and the tool is ended (ADR-0244).
    @Test func givesUpOnAFirewallThatDoesNotAnswer() async throws {
        let watchdog = ToolWatchdog(bound: .seconds(40))
        let tool = try script("echo $$ > '\(watchdog.marker.path)'\nexec sleep 3600")
        defer {
            watchdog.end()
            try? FileManager.default.removeItem(at: tool)
        }
        let lines = await SystemHostNetwork(firewallTool: tool, arguments: [], limit: .seconds(1)).firewallState()
        #expect(lines.count == 1 && lines.first?.hasPrefix("\(tool.path) did not finish within 1 second") == true)
        // A shell ended before its echo leaves no pid; SIGTERM's end is reaped a moment after.
        if let pid = watchdog.pid {
            try await eventually(timeout: .seconds(30), every: .milliseconds(10)) { kill(pid, 0) != 0 }
            #expect(kill(pid, 0) != 0, "the tool ended")
        }
        #expect(await !watchdog.overran(), "giving up ended the tool, not the watchdog")
    }

    // Neither line says the firewall's state, so the explanation names none.
    @Test func aFirewallThatCannotBeReadSaysWhy() async throws {
        let missing = URL(filePath: "/nonexistent/socketfilterfw")
        let unread = await SystemHostNetwork(firewallTool: missing, arguments: ["--getglobalstate"]).firewallState()
        #expect(
            unread.count == 1 && unread[0].hasPrefix("/nonexistent/socketfilterfw --getglobalstate could not start"))
        let tool = try script("echo 'socketfilterfw: no such option' >&2\nexit 2")
        defer { try? FileManager.default.removeItem(at: tool) }
        let failed = await SystemHostNetwork(firewallTool: tool, arguments: [], limit: .seconds(30)).firewallState()
        #expect(failed == ["\(tool.path) exited with status 2: socketfilterfw: no such option"])
        let problem = HostNetworkProblem(
            step: .startMachine, cause: .noAnswer(afterMilliseconds: 5000), firewall: unread + failed)
        #expect(problem.isFirewallOn == nil && problem.isStealthModeOn == nil)
    }

    @Test func leavesOutAddressesGuestsCannotReach() {
        let servers = ["127.0.0.1", "0.0.0.0", "169.254.1.1", "192.168.1.1"].compactMap(IPv4Address.init)
        #expect(SystemHostNetwork.reachableFromGuests(servers) == [IPv4Address(0xC0A8_0101)])
    }
}
