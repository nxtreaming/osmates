import Foundation
import OSMatesDomain
import Testing

// On the engine, where every frame crosses the filter: an allowlist with the GitHub preset and a range reaches
// those only, a refused name answers NXDOMAIN from any server over IPv4 and IPv6, an allowed name's private answer is
// dropped, a host rule keeps the 3 Gbit/s download from the Mac, blocked refuses at once, the Mac's port too, and
// open gives everything back, all on the running machine (ADR-0086).
extension IntegrationTests.Windows {
    func checksTheEgress(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        func egress(_ options: String...) throws -> EgressStatus {
            let output = try IntegrationEnvironment.run(environment.cli, ["vm", "egress", name, "--json"] + options)
            return try JSONDecoder().decode(EgressStatus.self, from: Data(output.utf8))
        }
        // curl's exit status: 0 for an answer, 6 for a name it could not resolve, 7, 28 or 35 for a refused flow.
        func curl(_ url: String) throws -> Int32? {
            try environment.exec(name, ["curl.exe", "-s", "-o", "NUL", "--max-time", "10", url]).exitCode
        }
        // A TCP connection: `connected`, `refused` when the filter resets it, or `timeout` after 5 s.
        func connection(to address: String, port: UInt16 = 443) throws -> String {
            try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "$c = [System.Net.Sockets.TcpClient]::new(); try { if ($c.ConnectAsync('\(address)', \(port))"
                    + ".Wait(5000)) { 'connected' } else { 'timeout' } } catch { 'refused' } finally { $c.Dispose() }")
        }
        let (rangeRule, rebindingName) = (IntegrationTests.Egress.rangeRule, IntegrationTests.Egress.rebindingName)
        defer { _ = try? egress("--mode", "open") }
        #expect(try egress().run == .filtered, "an engine run is always filtered")

        let capiLog = "Microsoft-Windows-CAPI2/Operational"
        let capture = try environment.exec(
            name,
            [
                "powershell.exe", "-NoProfile", "-Command",
                "$log = Get-WinEvent -ListLog '\(capiLog)'; $log.IsEnabled; "
                    + "wevtutil sl '\(capiLog)' /e:true",
            ])
        let wasEnabled =
            String(decoding: capture.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
        defer {
            if capture.exitCode == 0 && !wasEnabled {
                _ = try? environment.exec(name, ["wevtutil.exe", "sl", capiLog, "/e:false"])
            }
        }
        let validationStart = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command", "[DateTime]::UtcNow.ToString('o')")
        let limited = try egress(
            "--mode", "allowlist", "--allow", "preset:github", "--allow", rangeRule, "--allow", rebindingName)
        #expect(limited.applied == .live)
        let github = try environment.exec(
            name, ["curl.exe", "-sS", "-v", "-o", "NUL", "--max-time", "10", "https://github.com"])
        if github.exitCode != 0 {
            try await Task.sleep(for: .milliseconds(500))
            let log = try environment.run(environment.cli, "vm", "logs", name, "--source", "egress")
            let validation = try environment.exec(
                name,
                [
                    "powershell.exe", "-NoProfile", "-Command",
                    "Get-WinEvent -FilterHashtable @{LogName='\(capiLog)'; "
                        + "StartTime=[DateTime]::Parse('\(validationStart)')} -ErrorAction Continue | "
                        + "ForEach-Object { $_.ToXml() }",
                ])
            let events = String(decoding: validation.standardOutput, as: UTF8.self)
            let urls = events.matches(of: #/https?://[^\s"<>]+/#).map { String($0.output) }
            let hosts = Set(
                urls.filter {
                    $0.localizedCaseInsensitiveContains("crl") || $0.localizedCaseInsensitiveContains("ocsp")
                }.compactMap { URL(string: $0)?.host?.lowercased() })
            let refusals = log.split(separator: "\n").filter { line in
                line.contains("refused")
                    && hosts.contains { host in
                        line.split(whereSeparator: { $0.isWhitespace }).contains { $0 == host }
                    }
            }
            let revocation =
                refusals.isEmpty
                ? "No confirmed CRL or OCSP policy refusal; inspect CAPI2 URLs and packet evidence."
                : "CRL or OCSP policy refusal: \(refusals.joined(separator: "\n"))"
            let detail =
                "curl https://github.com exit \(github.exitCode.map(String.init) ?? "missing")\n"
                + String(decoding: github.standardError, as: UTF8.self) + "\n" + revocation
            Attachment.record(log, named: "\(name)-egress-github.log")
            Attachment.record(detail, named: "\(name)-curl-github.txt")
            Attachment.record(events, named: "\(name)-certificate-validation.xml")
            Attachment.record(validation.standardError, named: "\(name)-certificate-validation-errors.txt")
            Attachment.record(capture.standardError, named: "\(name)-certificate-capture-errors.txt")
            print(detail)
            _ = try egress("--mode", "open")
            let control = try environment.exec(
                name, ["curl.exe", "-sS", "-v", "-o", "NUL", "--max-time", "10", "https://github.com"])
            Attachment.record(
                "Open control exit \(control.exitCode.map(String.init) ?? "missing")\n"
                    + String(decoding: control.standardError, as: UTF8.self),
                named: "\(name)-github-open-control.txt")
            _ = try egress("--mode", "allowlist")
        }
        #expect(github.exitCode == 0)
        #expect(try curl("https://example.org") == 6)
        #expect(try connection(to: "1.1.1.1") == "connected", "through the range rule")
        #expect(try connection(to: "1.0.0.1") == "refused", "outside the range, reset at once")
        let rebound = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Resolve-DnsName \(rebindingName) -Type A -DnsOnly -ErrorAction SilentlyContinue | "
                + "Where-Object Type -eq 'A').IPAddress -join ','")
        #expect(rebound == "", "an allowed name's private answer is dropped: \(rebound)")
        // The filter answers NXDOMAIN, DNS_ERROR_RCODE_NAME_ERROR (9003), not a timeout: for a server on the Internet
        // and for the Mac's ULA, read on the Mac, since the network routes no IPv6 further.
        let gateway = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Get-NetRoute -DestinationPrefix '0.0.0.0/0' | Select-Object -First 1).NextHop")
        let ula = try await MacServices.ula(ofBridgeHolding: gateway)
        for server in ["1.1.1.1", ula] {
            let refused = try environment.guestOutput(
                name, "powershell.exe", "-NoProfile", "-Command",
                "try { Resolve-DnsName example.org -Server \(server) -DnsOnly -QuickTimeout -ErrorAction Stop | "
                    + "Out-Null; 'answered' } catch { $_.Exception.NativeErrorCode }")
            #expect(refused == "9003", "\(server): \(refused)")
        }
        let log = try environment.run(environment.cli, "vm", "logs", name, "--source", "egress")
        #expect(log.contains("example.org") && log.contains("no_rule"), "\(log.suffix(2000))")
        #expect(log.contains("1.0.0.1:443"), "the refused connection has its line")
        #expect(log.contains("\(rebindingName) A refused (rebinding) 10.0.0.1"), "\(log.suffix(2000))")
        let connectivity = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command", "(Get-NetConnectionProfile).IPv4Connectivity")
        run.note("Windows says \(connectivity) under an allowlist")

        // The throughput step's download, through a host rule: the filter keeps its 3 Gbit/s.
        let server = try ByteServer(size: 4 << 30)
        defer { server.stop() }
        #expect(try egress("--allow", "tcp host:\(server.port)").applied == .live)
        var fastest = 0
        for _ in 1...3 where fastest < 375_000_000 {
            let result = try environment.guestOutput(
                name, "curl.exe", "-s", "-o", "NUL", "-w", "%{size_download} %{speed_download}",
                "http://\(gateway):\(server.port)/")
            let fields = result.split(separator: " ").compactMap { Int($0) }
            #expect(fields.first == server.size, "\(result)")
            fastest = max(fastest, fields.last ?? 0)
        }
        #expect(fastest >= 375_000_000, "3 Gbit/s under an allowlist, got \(fastest * 8 / 1_000_000) Mbit/s")
        run.note("Windows downloaded at \(fastest * 8 / 1_000_000) Mbit/s under an allowlist")

        #expect(try egress("--mode", "blocked").applied == .live)
        let started = ContinuousClock.now
        #expect(try curl("https://github.com") != 0)
        #expect(ContinuousClock.now - started < .seconds(5), "refused at once, not timed out")
        #expect(try connection(to: "1.1.1.1") == "refused", "blocked lets no connection out")
        #expect(try connection(to: gateway, port: server.port) == "refused", "nor to the Mac, as on Debian")

        #expect(try egress("--mode", "open").applied == .live)
        #expect(try await environment.eventually(timeout: .seconds(20)) { try curl("https://example.org") == 0 })
    }
}
