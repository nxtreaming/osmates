import Foundation
import OSMatesDomain
import Testing

// SF-05 on a macOS machine, which keeps its allowlist on Virtualization.framework: the allowlist takes the direct run's
// network off until `vm restart` puts it on the filtered path, which moves bytes both ways, memory saved there reverts
// there, and a restart under Open gives the direct path back (ADR-0086).
extension IntegrationTests.MacOS {
    func checksTheEgress(of name: String, in environment: IntegrationEnvironment) async throws {
        func egress(_ options: String...) throws -> EgressStatus {
            let output = try IntegrationEnvironment.run(environment.cli, ["vm", "egress", name, "--json"] + options)
            return try JSONDecoder().decode(EgressStatus.self, from: Data(output.utf8))
        }
        func curl(_ url: String) throws -> Int32? {
            try environment.exec(name, ["/usr/bin/curl", "-sS", "-o", "/dev/null", "--max-time", "10", url]).exitCode
        }
        func gateway() throws -> String {
            try environment.guestOutput(name, "/bin/sh", "-c", "route -n get default | awk '/gateway/ {print $2}'")
        }
        // `vm restart` stops the machine and starts it again; its agent answers once macOS has started.
        func restart() async throws {
            try environment.run(environment.cli, "vm", "restart", name)
            #expect(
                try await environment.eventually(timeout: .seconds(300)) {
                    (try? environment.guestOutput(name, "/bin/echo", "ok")) == "ok"
                }, "\(name)'s agent answers after the restart")
        }
        #expect(try egress().run == .direct)
        let server = try ByteServer(size: 1 << 30)
        defer { server.stop() }

        let limited = try egress("--mode", "allowlist", "--allow", "example.com", "--allow", "tcp host:\(server.port)")
        #expect(limited.applied == .detachedUntilRestart && limited.restartNeeded, "\(limited)")
        try await restart()
        #expect(try egress().run == .filtered)
        #expect(try curl("https://example.com") == 0)
        #expect(try curl("https://example.org") == 6)
        // Each way through the filter: 1 GiB down from the Mac, and 1 GiB up to it, whose bytes the server checks.
        let url = "http://\(try gateway()):\(server.port)/"
        let down = try environment.guestOutput(
            name, "/bin/sh", "-c", "/usr/bin/curl -s -o /dev/null -w '%{speed_download}' \(url)")
        _ = try environment.guestOutput(
            name, "/bin/sh", "-c", "head -c \(server.size) /dev/urandom > /private/tmp/egress-upload")
        let uploadHash = try environment.guestOutput(
            name, "/bin/sh", "-c", "/usr/bin/shasum -a 256 /private/tmp/egress-upload | cut -c1-64")
        let up = try environment.guestOutput(
            name, "/bin/sh", "-c",
            "/usr/bin/curl -s -o /dev/null -w '%{speed_upload}' -T /private/tmp/egress-upload \(url)")
        #expect(
            server.uploads.withLock { $0.last } == ByteServer.Upload(length: server.size, sha256: uploadHash),
            "the upload's bytes")
        _ = try? environment.guestOutput(name, "/bin/rm", "-f", "/private/tmp/egress-upload")
        print(
            "SF-05 macOS filtered: Mac to guest \((Double(down) ?? 0) * 8 / 1e9) Gbit/s, guest to Mac "
                + "\((Double(up) ?? 0) * 8 / 1e9) Gbit/s")

        try environment.run(environment.cli, "snapshot", "create", name, "--name", "egress-warm", "--memory")
        defer { _ = try? environment.run(environment.cli, "snapshot", "delete", name, "egress-warm") }
        #expect(try egress("--mode", "open").applied == .live)
        try environment.run(environment.cli, "snapshot", "revert", name, "egress-warm")
        #expect(try egress().run == .filtered, "memory reverts on the path it was saved on")
        #expect(
            try await environment.eventually(timeout: .seconds(15)) {
                try curl("http://\(try gateway()):\(server.port)/1024") == 0
            }, "the Mac within 15 s of the revert")

        try await restart()
        #expect(try egress().run == .direct)
        #expect(try curl("https://example.org") == 0)
    }
}
