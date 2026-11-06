import Foundation
import OSMatesDomain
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
    }

    // Wherever this Mac reaches the internet, if it does; nothing is sent.
    @Test func looksUpTheInternetRoute() {
        if let route = SystemHostNetwork().route(toward: IPv4Address(0xC633_6401)) {
            #expect(!route.interface.isEmpty && route.interface.count <= 15)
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

    @Test func givesUpOnAFirewallThatDoesNotAnswer() async throws {
        let tool = try script("sleep 10")
        defer { try? FileManager.default.removeItem(at: tool) }
        let started = ContinuousClock.now
        let lines = await SystemHostNetwork(firewallTool: tool, arguments: [], limit: .seconds(1)).firewallState()
        #expect(lines.isEmpty)
        // Well before the tool would end; a loaded host takes seconds to end and reap it.
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func aMissingFirewallToolGivesNothing() async {
        let tool = URL(filePath: "/nonexistent/socketfilterfw")
        #expect(await SystemHostNetwork(firewallTool: tool, arguments: []).firewallState().isEmpty)
    }

    @Test func leavesOutAddressesGuestsCannotReach() {
        let servers = ["127.0.0.1", "0.0.0.0", "169.254.1.1", "192.168.1.1"].compactMap(IPv4Address.init)
        #expect(SystemHostNetwork.reachableFromGuests(servers) == [IPv4Address(0xC0A8_0101)])
    }
}
