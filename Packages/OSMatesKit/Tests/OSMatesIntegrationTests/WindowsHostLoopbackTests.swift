import Foundation
import OSMatesDomain
import Testing

// SF-12 with Windows: TCP on the Mac's .1 and LAN address, by mode and `host` rule (ADR-0153).
extension IntegrationTests.Windows {
    func checksTheHostBoundary(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        func egress(_ options: String...) throws {
            try IntegrationEnvironment.run(environment.cli, ["vm", "egress", name] + options)
        }
        func connection(to address: String, port: UInt16) throws -> String {
            try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "$c = [System.Net.Sockets.TcpClient]::new(); try { if ($c.ConnectAsync('\(address)', \(port))"
                    + ".Wait(5000)) { 'connected' } else { 'timeout' } } catch { 'refused' } finally { $c.Dispose() }")
        }
        defer { try? egress("--mode", "open") }
        let gateway = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Get-NetRoute -DestinationPrefix '0.0.0.0/0' | Select-Object -First 1).NextHop")
        let services = try await MacServices(gateway: gateway, bridgeWithin: nil)
        defer { services.stop() }
        let lan = try #require(services.lan, "the Mac has a LAN address")
        let (gatewayPort, lanPort) = (services.base + 2, services.base + 3)

        try egress("--mode", "open")
        #expect(try connection(to: gateway, port: gatewayPort) == "connected")
        #expect(try connection(to: lan, port: lanPort) == "connected")
        let info = try environment.run(environment.cli, "vm", "info", name)
        #expect(info.contains(MacReach.allButLoopback.sentence), "\(info)")

        try egress("--mode", "allowlist", "--allow", "tcp host:\(lanPort)")
        #expect(try connection(to: lan, port: lanPort) == "connected", "through the host rule")
        try egress("--remove", "tcp host:\(lanPort)", "--allow", "tcp 0.0.0.0/0:\(lanPort)")
        #expect(try connection(to: lan, port: lanPort) != "connected", "no range reaches the Mac")
        let log = try environment.run(environment.cli, "vm", "logs", name, "--source", "egress")
        #expect(log.contains("\(lan):\(lanPort)") && log.contains("host"), "\(log.suffix(2000))")

        try egress("--mode", "blocked")
        #expect(try connection(to: gateway, port: gatewayPort) != "connected")
        #expect(try connection(to: lan, port: lanPort) != "connected")
        #expect(try environment.run(environment.cli, "vm", "info", name).contains(MacReach.none.sentence))
    }
}
