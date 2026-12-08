import Foundation
import OSMatesDomain
import Testing

// A library Debian 13 machine on an allowlist with granted credentials: the request to a credential's host carries the
// value, any other host gets only the placeholder or nothing, and the value is in nothing the guest or the Mac's
// surfaces keep (ADR-0160). osmatesd runs with TestCredentialsInMemory, so nothing reaches the login keychain.
extension IntegrationTests {
    @Suite(.serialized) struct Credentials {
        let environment = IntegrationEnvironment.current
        static let daemon = IntegrationEnvironment.daemonLabel
        static let inMemory = "TestCredentialsInMemory"

        // A value no service could guess, which every check below looks for.
        static func randomValue() -> String {
            (0..<20).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        }

        func useMemory(_ environment: IntegrationEnvironment, _ on: Bool) throws {
            if on {
                try environment.writeDefault(Self.daemon, Self.inMemory, "1", integer: true)
            } else {
                environment.deleteDefault(Self.daemon, Self.inMemory)
            }
            try environment.killDaemon()
        }

        func credential(_ arguments: [String], value: String? = nil, in environment: IntegrationEnvironment) throws
            -> String
        {
            try IntegrationEnvironment.run(environment.cli, ["credential"] + arguments, input: value)
        }

        // The status line and the body, as curl in the guest gets them.
        func request(_ machine: String, _ script: String, in environment: IntegrationEnvironment) throws -> String {
            try environment.guestOutput(machine, "/bin/sh", "-c", script)
        }

        @Test(.timeLimit(.minutes(30))) func putsTheValueInOnlyForItsHosts() async throws {
            let environment = try #require(environment)
            try useMemory(environment, true)
            defer { try? useMemory(environment, false) }
            let token = Self.randomValue()
            let name = "cred-\(UUID().uuidString.prefix(6).lowercased())"
            try IntegrationEnvironment.run(
                environment.cli,
                [
                    "vm", "create", name, "--image", "debian-13", "--memory", "2G", "--disk", "8G", "--user", "osmates",
                    "--egress", "allowlist", "--allow", "postman-echo.com", "--allow", "example.com",
                ])
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")

            // Postman Echo's /basic-auth answers 200 only for postman:password.
            _ = try credential(
                ["add", "echo-basic", "--basic-host", "postman-echo.com", "--variable", "ECHO_BASIC"],
                value: "password\n", in: environment)
            _ = try credential(
                [
                    "add", "echo-token", "--header", "Authorization", "--prefix", "Bearer ", "--host",
                    "postman-echo.com", "--variable", "ECHO_TOKEN",
                ], value: token, in: environment)
            let before = try request(
                name,
                "curl -s -o /dev/null -w '%{http_code}' -u postman:osm_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa "
                    + "https://postman-echo.com/basic-auth", in: environment)
            #expect(before == "401", "without a grant: \(before)")

            let granted = try credential(["grant", "echo-basic", name, "--json"], in: environment)
            #expect(!granted.contains("password"))
            _ = try credential(["grant", "echo-token", name, "--for", "1h"], in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    (try? environment.info(of: name))?.agent?.trust == .trusted
                }, "the guest trusts the authority")
            let placeholder = try request(name, "printf %s \"$ECHO_TOKEN\"", in: environment)
            #expect(placeholder.hasPrefix("osm_") && placeholder.count == 36, "\(placeholder)")
            #expect(
                try request(name, "printf %s \"$NODE_EXTRA_CA_CERTS\"", in: environment) == "/etc/osmates/authority.pem"
            )

            // The credential's host gets the value: Postman authenticates, and what it echoes comes back as the
            // placeholder.
            let basic = try request(
                name, "curl -s -u \"postman:$ECHO_BASIC\" https://postman-echo.com/basic-auth", in: environment)
            #expect(basic.contains("\"authenticated\":true") || basic.contains("\"authenticated\": true"), "\(basic)")
            let echoed = try request(
                name, "curl -s -H \"Authorization: Bearer $ECHO_TOKEN\" https://postman-echo.com/headers",
                in: environment)
            #expect(echoed.contains(placeholder) && !echoed.contains(token), "\(echoed)")
            let log = try environment.run(environment.cli, "vm", "logs", name, "--source", "egress")
            #expect(log.contains("echo-token") && log.contains("postman-echo.com"), "\(log.suffix(2000))")

            // Another allowed host gets the placeholder over its own certificate; one the allowlist leaves out gets
            // nothing at all.
            let other = try environment.exec(
                name,
                [
                    "/bin/sh", "-c",
                    "curl -sv -o /dev/null -H \"Authorization: Bearer $ECHO_TOKEN\" https://example.com/",
                ])
            #expect(other.exitCode == 0)
            #expect(!String(decoding: other.standardError, as: UTF8.self).contains("OSMates"), "not the proxy's leaf")
            let refused = try environment.exec(
                name, ["/bin/sh", "-c", "curl -s -H \"Authorization: Bearer $ECHO_TOKEN\" https://example.org/"])
            #expect(refused.exitCode != 0)

            // An ended grant's placeholder is refused with Proxy-Status, and its end is an event. A new process no
            // longer has the ended grant's variable, so the request carries the placeholder itself.
            _ = try credential(["grant", "echo-token", name, "--for", "1m"], in: environment)
            try await Task.sleep(for: .seconds(70))
            let ended = try request(
                name,
                "curl -s -D - -o /dev/null -H 'Authorization: Bearer \(placeholder)' https://postman-echo.com/headers",
                in: environment)
            #expect(ended.contains(" 403") && ended.lowercased().contains("proxy-status"), "\(ended)")
            #expect(try environment.run(environment.cli, "vm", "events", name).contains("echo-token"))

            // The value is nowhere the guest or the Mac's surfaces keep.
            let files = try environment.exec(
                name,
                [
                    "/bin/sh", "-c",
                    "grep -rIl --exclude-dir=proc --exclude-dir=sys --exclude-dir=dev --exclude-dir=run "
                        + "\(token) / 2>/dev/null; true",
                ])
            #expect(String(decoding: files.standardOutput, as: UTF8.self).isEmpty, "a guest file holds the value")
            let environmentLines = try request(name, "env", in: environment)
            #expect(!environmentLines.contains(token))
            let surfaces = [
                ["vm", "info", name, "--json"], ["vm", "events", name], ["vm", "logs", name, "--source", "egress"],
                ["vm", "logs", name, "--source", "worker"], ["credential", "list", "--json"], ["audit", "show", name],
            ]
            for arguments in surfaces {
                let output = (try? IntegrationEnvironment.run(environment.cli, arguments)) ?? ""
                #expect(!output.contains(token), "\(arguments.joined(separator: " "))")
            }
            let daemonLog = try IntegrationEnvironment.run(
                URL(filePath: "/usr/bin/log"),
                ["show", "--predicate", "subsystem == \"com.osmates.OSMates\"", "--last", "30m", "--style", "compact"])
            #expect(!daemonLog.contains(token), "the unified log holds the value")

            _ = try credential(["remove", "echo-token"], in: environment)
            _ = try credential(["remove", "echo-basic"], in: environment)
            #expect(try credential(["trust", name, "--remove", "--json"], in: environment).contains("removed"))
        }
    }
}
