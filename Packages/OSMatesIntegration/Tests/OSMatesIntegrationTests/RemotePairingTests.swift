import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport
import OSMatesTesting
import Synchronization
import Testing

// Runs only while osmates-remoted is down, This Network is off and nothing is paired; puts back what it changed.
extension IntegrationTests {
    @Suite(.serialized) struct RemotePairing {
        let environment = IntegrationEnvironment.current
        static let helperDomain = "com.osmates.OSMates.Remote"
        static let testIdentity = "OSMates device (integration)"
        static let testName = "OSMates integration"

        static let decoder: JSONDecoder = {
            let decoder = PublishedJSON.decoder()
            return decoder
        }()

        // `osmates remote pair` asks for a code or a confirmation only on a terminal, so it runs under script(1).
        final class PairTerminal: @unchecked Sendable {
            let process = Process()
            let input = Pipe()
            let output = Pipe()
            let printed = Printed()

            // What is left to match, and all the command printed.
            final class Printed: Sendable {
                let text = Mutex((pending: "", seen: ""))
            }

            init(_ cli: URL, _ arguments: [String], command: [String] = ["remote", "pair"]) throws {
                process.executableURL = URL(filePath: "/usr/bin/script")
                process.arguments = ["-q", "/dev/null", cli.path] + command + arguments
                process.standardInput = input
                process.standardOutput = output
                process.standardError = output
                output.fileHandleForReading.readabilityHandler = { [printed] handle in
                    let text = String(decoding: handle.availableData, as: UTF8.self)
                    printed.text.withLock {
                        $0.pending += text
                        $0.seen += text
                    }
                }
                try process.run()
            }

            // The groups of the first match after the last one, as the command printed it.
            func next(_ pattern: String, timeout: Duration = .seconds(60)) async throws -> [String] {
                let regex = try Regex(pattern)
                let deadline = ContinuousClock.now + timeout
                while ContinuousClock.now < deadline {
                    let groups = printed.text.withLock { text -> [String]? in
                        guard let match = try? regex.firstMatch(in: text.pending) else { return nil }
                        let groups = match.output.map { $0.substring.map(String.init) ?? "" }
                        text.pending = String(text.pending[match.range.upperBound...])
                        return groups
                    }
                    if let groups { return groups }
                    try await Task.sleep(for: .milliseconds(100))
                }
                throw CommandFailure(command: "osmates remote pair", output: "no \(pattern) in: \(text)")
            }

            func type(_ line: String) {
                input.fileHandleForWriting.write(Data((line + "\n").utf8))
            }

            var text: String { printed.text.withLock { $0.seen } }

            // False when it was still running at the limit, which ends it, as a cancel does.
            func end(within limit: Duration = .seconds(30)) async throws -> Bool {
                defer {
                    if process.isRunning {
                        process.terminate()
                    }
                }
                let deadline = ContinuousClock.now + limit
                while process.isRunning, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                return !process.isRunning
            }
        }

        func status(_ environment: IntegrationEnvironment) throws -> RemoteStatus {
            try Self.decoder.decode(
                RemoteStatus.self, from: Data(environment.run(environment.cli, "remote", "status", "--json").utf8))
        }

        func connections(_ environment: IntegrationEnvironment) throws -> [RemoteConnection] {
            try Self.decoder.decode(
                [RemoteConnection].self,
                from: Data(environment.run(environment.cli, "remote", "connections", "--json").utf8))
        }

        func devices(_ environment: IntegrationEnvironment) throws -> RemoteDevices {
            try Self.decoder.decode(
                RemoteDevices.self, from: Data(environment.run(environment.cli, "remote", "devices", "--json").utf8))
        }

        // A failed write throws: the helper would read no test identity and dial with this Mac's own.
        static func defaults(_ arguments: String...) throws {
            try IntegrationEnvironment.run(URL(filePath: "/usr/bin/defaults"), arguments)
        }

        // defaults reads a bare value as a property list, which a name in parentheses is not.
        static func writeDefault(_ key: String, _ value: String) throws {
            try defaults("write", helperDomain, key, "-string", value)
        }

        // Restore the helper's prior test defaults to preserve any existing identity.
        static let outgoingKeys = [
            ("OSMATES_REMOTE_TEST_OUTGOING_IDENTITY", testIdentity), ("OSMATES_REMOTE_TEST_OUTGOING_NAME", testName),
        ]

        static func outgoingDefaults() -> [String: String] {
            var found: [String: String] = [:]
            for (key, _) in outgoingKeys {
                if let value = try? IntegrationEnvironment.run(
                    URL(filePath: "/usr/bin/defaults"), ["read", helperDomain, key])
                {
                    found[key] = value.trimmingCharacters(in: .newlines)
                }
            }
            return found
        }

        // `restore` puts back what it changed, the defaults it returns among them.
        func networkOn(_ environment: IntegrationEnvironment) async throws -> [String: String] {
            let before = try status(environment)
            try #require(!before.helperRunning, "osmates-remoted runs, so it would not read the test identity")
            try #require(!before.settings.network && before.pairedMacs == 0 && before.reachedMacs == 0)
            let prior = Self.outgoingDefaults()
            do {
                for (key, value) in Self.outgoingKeys {
                    try Self.writeDefault(key, value)
                }
                try environment.run(environment.cli, "remote", "set", "network", "on")
                let listening = try await environment.eventually(timeout: .seconds(60)) {
                    try status(environment).networkListening
                }
                let after = try status(environment)
                try #require(listening, "osmates-remoted listens on port 7331: \(after)")
            } catch {
                restore(environment, prior)
                throw error
            }
            return prior
        }

        // The helper goes before the defaults go back, so the next helper reads those and not the suite's.
        func restore(_ environment: IntegrationEnvironment, _ prior: [String: String]) {
            if let devices = try? devices(environment) {
                for name in devices.paired.map(\.name) + devices.reached.map(\.name) {
                    _ = try? environment.run(environment.cli, "remote", "unpair", name)
                }
            }
            _ = try? environment.run(environment.cli, "remote", "set", "network", "off")
            let deadline = ContinuousClock.now + .seconds(60)
            while (try? status(environment).helperRunning) != false, ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.5)
            }
            #expect((try? status(environment).helperRunning) == false, "osmates-remoted ends with nothing on")
            for (key, _) in Self.outgoingKeys {
                do {
                    if let value = prior[key] {
                        try Self.writeDefault(key, value)
                    } else if Self.outgoingDefaults()[key] != nil {
                        try Self.defaults("delete", Self.helperDomain, key)
                    }
                } catch {
                    Issue.record("\(key) is not back as it was: \(error)")
                }
            }
        }

        // The host's window and the other side's dial, until the other side shows its code.
        func startPairing(_ environment: IntegrationEnvironment) async throws -> (PairTerminal, PairTerminal, String) {
            let host = try PairTerminal(environment.cli, [])
            _ = try await host.next("Pairing is open")
            let joining = try PairTerminal(environment.cli, ["--to", "127.0.0.1"])
            let code = try #require(try await joining.next(#"Type (\d{6}) on"#).last)
            _ = try await host.next("Type the code .*\(Self.testName).* shows")
            return (host, joining, code)
        }

        // The code typed on the host and the pairing kept on the other side.
        func pair(_ environment: IntegrationEnvironment) async throws {
            let (host, joining, code) = try await startPairing(environment)
            host.type(code)
            _ = try await host.next("Paired with \(Self.testName)")
            _ = try await joining.next(#"\[y/N\]"#)
            joining.type("y")
            _ = try await joining.next("Paired with")
            #expect(try await host.end() && host.process.terminationStatus == 0, "\(host.text)")
            #expect(try await joining.end() && joining.process.terminationStatus == 0, "\(joining.text)")
        }

        // On a terminal too, `remote key new --json` asks nothing: without --yes it refuses and the key stays.
        @Test(.timeLimit(.minutes(2))) func aNewKeyInJSONAsksNothingWithoutYes() async throws {
            let environment = try #require(environment)
            let before = try status(environment).fingerprint
            let terminal = try PairTerminal(environment.cli, ["new", "--json"], command: ["remote", "key"])
            #expect(try await terminal.end(), "\(terminal.text)")
            #expect(terminal.process.terminationStatus != 0, "\(terminal.text)")
            #expect(!terminal.text.contains("[y/N]"), "\(terminal.text)")
            #expect(terminal.text.contains("--yes"), "\(terminal.text)")
            #expect(try status(environment).fingerprint == before)
        }

        @Test(.timeLimit(.minutes(10))) func pairsWithItselfAfterFiveWrongCodesEndAWindow() async throws {
            let environment = try #require(environment)
            let prior = try await networkOn(environment)
            defer { restore(environment, prior) }

            let (host, joining, code) = try await startPairing(environment)
            let wrong = String(format: "%06d", (Int(code)! + 1) % 1_000_000)
            for left in (1...4).reversed() {
                host.type(wrong)
                _ = try await host.next("That isn't the code. \(left) tr")
            }
            host.type(wrong)
            #expect(try await host.end(), "the fifth wrong code ends the window: \(host.text)")
            #expect(host.process.terminationStatus != 0)
            #expect(try await joining.end(), "the other side ends with it: \(joining.text)")
            #expect(joining.process.terminationStatus != 0 && !joining.text.contains("Paired with"))
            #expect(try devices(environment).paired.isEmpty)

            try await pair(environment)

            let devices = try devices(environment)
            #expect(devices.paired.map(\.name) == [Self.testName])
            #expect(devices.reached.count == 1 && devices.reached.first?.fingerprint == devices.thisMac)
            #expect(devices.paired.first?.fingerprint != devices.thisMac, "the dial used the second identity")
            let audit = try environment.run(
                environment.cli, "audit", "show", "--newest-first", "--json", "--limit", "200")
            #expect(audit.contains("typePairingCode") && !audit.contains(code))
        }

        @Test(.timeLimit(.minutes(20))) func anAgentOnThePairedSideDrivesALinuxMachineThroughMac() async throws {
            let environment = try #require(environment)
            let prior = try await networkOn(environment)
            defer { restore(environment, prior) }
            try await pair(environment)
            let devices = try devices(environment)
            let host = try #require(devices.reached.first, "the other side reaches this Mac")
            let device = try #require(devices.paired.first, "this Mac has the second identity paired")

            let name = "pairing-mac-\(UUID().uuidString.prefix(6).lowercased())"
            // screen_capture needs a display.
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates",
                "--display", "1280x800")
            defer { environment.remove(name) }
            let session = try MCPSession(environment: environment, machine: name, allowing: false, mac: host.name)
            defer { session.close() }
            let tools = try session.toolNames()
            #expect(tools.contains("vm_start") && tools.contains("screen_capture") && tools.contains("control_acquire"))

            let asked = try session.call("vm_start", ["name": name, "wait_for": "agent", "wait_seconds": 5])
            #expect(MCPSession.text(of: asked).contains("pending") || asked["isError"] as? Bool == true, "\(asked)")
            let prefix = "remote:\(device.id):"
            let listed = try environment.run(environment.cli, "agents", "list", "--json")
            let key = try #require(
                listed.matches(of: try Regex(#""(remote:[^"]+)""#)).map { String($0.output[1].substring ?? "") }
                    .first { $0.hasPrefix(prefix) }, "a question by the agent on \(Self.testName): \(listed)")
            #expect(listed.contains(" on \(Self.testName)"), "\(listed)")
            try environment.run(
                environment.cli, "agents", "allow", key, "--vm", name, "--scope", "lifecycle,observe,input", "--for",
                "24h")

            // wait_seconds is at most 30; a longer start goes on as a job, and its agent answers the CLI.
            let started = try session.call("vm_start", ["name": name, "wait_for": "agent", "wait_seconds": 30])
            #expect(started["isError"] as? Bool != true, "\(started)")
            #expect(
                try await environment.eventually(timeout: .seconds(180)) {
                    (try? environment.guestOutput(name, "echo", "ok")) == "ok"
                }, "\(name)'s agent answers")
            let screen = try session.call("screen_capture", ["vm": name, "max_long_edge": 512])
            #expect(((screen["content"] as? [[String: Any]]) ?? []).contains { $0["type"] as? String == "image" })
            _ = try session.call("control_acquire", ["vm": name])
            let before = try connections(environment)
            let held = try environment.info(of: name).control?.holder.session.description
            let connection = try #require(before.first { $0.device == device.id }, "\(before)")
            #expect(held == connection.session && connection.era == .stdio && connection.attached)
            #expect(connection.client.hasSuffix(" on \(Self.testName)"), "\(connection.client)")

            let label = "gui/\(getuid())/\(Self.helperDomain)"
            try IntegrationEnvironment.run(URL(filePath: "/bin/launchctl"), ["kill", "SIGTERM", label])
            try await Task.sleep(for: .seconds(3))
            let back = try await environment.eventually(timeout: .seconds(90), every: .seconds(2)) {
                try connections(environment).contains { $0.session == connection.session && $0.attached }
            }
            #expect(back, "the command took its session back within 2 minutes")
            #expect(try environment.info(of: name).control?.holder.session.description == held, "the lease stayed")
            let listedAgain = try session.call("vm_list", [:])
            #expect(MCPSession.text(of: listedAgain).contains(name))
            _ = try session.call("control_release", ["vm": name])

            // The session's own record carries the transport and the Mac; it names no machine.
            let records = try environment.auditRecords(session: connection.session)
            let opened = records.first { $0.detail["transport"] == AuditValue("device") }
            #expect(opened != nil, "\(records.map(\.detail))")
            #expect(opened?.detail["mac"] == AuditValue(device.id.rawValue), "\(opened?.detail ?? [:])")
            #expect(
                opened?.detail["fingerprint"] == AuditValue(device.fingerprint.hex),
                "the trail names the Mac by its key")
        }

        static func bytes(hex: String) throws -> Data {
            let digits = Array(hex.utf8)
            guard digits.count.isMultiple(of: 2) else { throw CommandFailure(command: "hello", output: hex) }
            return Data(
                try stride(from: 0, to: digits.count, by: 2).map { index in
                    guard let byte = UInt8(String(decoding: digits[index...index + 1], as: UTF8.self), radix: 16)
                    else { throw CommandFailure(command: "hello", output: hex) }
                    return byte
                })
        }

        // CLOSED and REFUSED show the path reached the Mac; every other result fails the check.
        static let helloSource = """
            import errno, socket, ssl, sys
            def hello():
                context = ssl.create_default_context()
                context.check_hostname = False
                context.verify_mode = ssl.CERT_NONE
                incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
                tls = context.wrap_bio(incoming, outgoing, server_hostname="osmates")
                try:
                    tls.do_handshake()
                except ssl.SSLWantReadError:
                    pass
                return outgoing.read()

            """

        static let handshake =
            helloSource + """
                for address in sys.argv[1:]:
                    try:
                        connection = socket.create_connection((address, 7331), timeout=5)
                    except ConnectionRefusedError:
                        print("REFUSED", address)
                        continue
                    except socket.timeout:
                        print("TIMEOUT", address)
                        continue
                    except socket.gaierror as error:
                        print("UNRESOLVED", address, error)
                        continue
                    except OSError as error:
                        print("UNREACHABLE", address, errno.errorcode.get(error.errno, error.errno))
                        continue
                    try:
                        connection.sendall(hello())
                        connection.settimeout(5)
                        data = connection.recv(5)
                        kind = "CLOSED" if data == b"" else "SERVERHELLO" if data[:1] == b"\\x16" else "BYTES"
                        print(kind, address, data.hex())
                    except socket.timeout:
                        print("SILENT", address)
                    except (ConnectionResetError, BrokenPipeError):
                        print("CLOSED", address, "reset")
                    except OSError as error:
                        print("UNREACHABLE", address, errno.errorcode.get(error.errno, error.errno))
                """

        // XNU routes a guest's IPv6 traffic to ::1 without loopback filtering; the link-local control must answer first.
        static let loopbackOverTheInterface =
            RawTCPProbe.source + """
                import os, random, select, socket, struct, subprocess, sys, time
                interface, gateway = sys.argv[1], sys.argv[2]
                def run(*command):
                    return subprocess.run(command, capture_output=True, text=True)
                run("ping", "-6", "-c", "1", "-W", "2", gateway + "%" + interface)
                neighbour = run("ip", "-6", "neigh", "show", gateway, "dev", interface).stdout.split()
                if "lladdr" not in neighbour:
                    sys.exit("UNMET no neighbour entry for " + gateway)
                mac = bytes.fromhex(neighbour[neighbour.index("lladdr") + 1].replace(":", ""))
                addresses = run("ip", "-6", "-o", "addr", "show", "dev", interface, "scope", "link").stdout.split()
                source = addresses[addresses.index("inet6") + 1].split("/")[0]
                rule = ["OUTPUT", "-p", "tcp", "--sport", "40000:60999", "--tcp-flags", "RST", "RST", "-j", "DROP"]
                table = ["inet", "osmates-pairing"]
                if run("ip6tables", "-I", *rule).returncode == 0:
                    undo = ["ip6tables", "-D", *rule]
                elif run("nft", "add", "table", *table).returncode == 0:
                    run("nft", "add", "chain", *table, "out", "{ type filter hook output priority 0 ; }")
                    run("nft", "add", "rule", *table, "out", "tcp", "sport", "40000-60999", "tcp", "flags", "rst", "drop")
                    undo = ["nft", "delete", "table", *table]
                else:
                    sys.exit("UNMET neither ip6tables nor nft can keep the guest's resets back")
                raw = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x86DD))
                raw.bind((interface, 0))
                own = raw.getsockname()[4]
                src = socket.inet_pton(socket.AF_INET6, source)
                mtu = int(open("/sys/class/net/" + interface + "/mtu").read())
                frames = []
                def send_packet(data):
                    frame = mac + own + b"\\x86\\xdd" + data
                    frames.append(("sent", frame.hex()))
                    raw.send(frame)
                def send(dst, sport, seq, ack, flags, payload=b""):
                    send_packet(packet(src, dst, sport, seq, ack, flags, payload))
                def replies(dst, sport, wait):
                    deadline = time.time() + wait
                    while time.time() < deadline:
                        ready, _, _ = select.select([raw], [], [], max(0, deadline - time.time()))
                        if not ready:
                            break
                        frame = raw.recv(65535)
                        if frame[12:14] != b"\\x86\\xdd" or frame[20] != 6 or frame[22:38] != dst:
                            continue
                        tcp = frame[54:]
                        if struct.unpack("!H", tcp[0:2])[0] != 7331 or struct.unpack("!H", tcp[2:4])[0] != sport:
                            continue
                        seq, ack = struct.unpack("!II", tcp[4:12])
                        offset = (tcp[12] >> 4) * 4
                        frames.append(("received", frame.hex()))
                        yield tcp[13], seq, ack, tcp[offset:], tcp[20:offset]
                def probe(address, hello):
                    dst = socket.inet_pton(socket.AF_INET6, address)
                    sport, seq = random.randint(40000, 60999), random.getrandbits(32)
                    send(dst, sport, seq, 0, 0x02)
                    for flags, their, _, _, options in replies(dst, sport, 3):
                        if flags & 0x04:
                            return "CLOSED reset to the SYN"
                        if (flags & 0x12) == 0x12:
                            mss = peer_mss(options)
                            print("PROBE", address, "MTU", mtu, "hello", len(hello), "MSS", mss)
                            for data in packets(src, dst, sport, seq + 1, their + 1, 0x18, hello, mtu, mss):
                                send_packet(data)
                            for later, _, _, data, _ in replies(dst, sport, 5):
                                if data[:1] == b"\\x16":
                                    return "SERVERHELLO"
                                if data:
                                    return "BYTES " + data[:5].hex()
                                if later & 0x05:
                                    return "CLOSED"
                            return "SILENT"
                    return "NOREPLY"
                try:
                    hello = bytes.fromhex(sys.argv[3])
                    print("CONTROL", probe(gateway, hello))
                    print("LOOPBACK", probe("::1", hello))
                finally:
                    print("INTERFACE", interface, "MTU", mtu)
                    for direction, frame in frames:
                        print("FRAME", direction, frame)
                    raw.close()
                    run(*undo)
                """

        @Test(.timeLimit(.minutes(20))) func aGuestReachesNoByteOfTheHandshake() async throws {
            let environment = try #require(environment)
            let prior = try await networkOn(environment)
            defer { restore(environment, prior) }

            let name = "pairing-guest-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            // osmates-remoted needs TLS 1.3, which the Mac's LibreSSL python3 lacks: the guest's OpenSSL writes the hello.
            let hello = try environment.guestOutput(
                name, ["python3", "-c", Self.helloSource + "print(hello().hex())\n"])
            for address in ["127.0.0.1", "::1"] {
                let client = try LoopbackClient(address, port: 7331, timeout: 5)
                try client.send(Self.bytes(hex: hello))
                let answer = try client.receive(upTo: 5)
                #expect(answer?.first == 0x16, "\(address) gets the ServerHello: \(answer.map { Array($0) } ?? [])")
            }
            let gateway = try environment.guestOutput(
                name, "sh", "-c", "ip route show default | awk '{print $3; exit}'"
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            // Debian 13 prints `default nhid <n> via <gateway> dev <interface>` after the first router advertisement.
            var route6: [String] = []
            _ = try await environment.eventually(timeout: .seconds(30)) {
                route6 = try environment.guestOutput(
                    name, "sh", "-c",
                    "ip -6 route show default | awk '{ for (i = 1; i < NF; i++) { if ($i == \"via\") g = $(i + 1); "
                        + "if ($i == \"dev\") d = $(i + 1) } if (g != \"\" && d != \"\") print g, d; exit }'"
                ).split(separator: " ").map(String.init)
                return route6.count == 2
            }
            // IPv6 is a gate of its own: a guest without it leaves the check unmet rather than passed.
            try #require(
                route6.count == 2 && route6[0].contains(":"), "IPv6 coverage unmet: no default route: \(route6)")
            let (gateway6, interface) = (route6[0], route6[1])
            var addresses = [gateway, "\(gateway6)%\(interface)"]
            for lan in ["en0", "en1"] {
                if let address = try? environment.run(URL(filePath: "/usr/sbin/ipconfig"), "getifaddr", lan) {
                    addresses.append(address.trimmingCharacters(in: .whitespacesAndNewlines))
                    break
                }
            }
            let bridge6 = IfconfigText.ipv6(
                onInterfaceHolding: gateway, in: try IntegrationEnvironment.run(URL(filePath: "/sbin/ifconfig"), []))
            try #require(!bridge6.isEmpty, "IPv6 coverage unmet: the bridge of \(gateway) has no IPv6 address")
            addresses += bridge6
            try #require(addresses.count >= 4, "the gateway, its IPv6, the LAN and the bridge's IPv6: \(addresses)")
            let seen = try environment.guestOutput(name, ["python3", "-c", Self.handshake] + addresses)
            print(seen)
            let lines = seen.split(separator: "\n")
            #expect(lines.count == addresses.count, "\(seen)")
            for line in lines {
                #expect(line.hasPrefix("CLOSED") || line.hasPrefix("REFUSED"), "\(line)")
            }

            let raw: String
            do {
                let result = try environment.exec(
                    name, ["python3", "-c", Self.loopbackOverTheInterface, interface, gateway6, hello])
                raw = String(decoding: result.standardOutput, as: UTF8.self)
                Attachment.record(result.standardOutput, named: "pairing-probe.txt")
                Attachment.record(result.standardError, named: "pairing-probe-stderr.txt")
                try #require(
                    result.exitCode == 0,
                    "The raw probe failed: \(String(decoding: result.standardError, as: UTF8.self))")
            } catch {
                Attachment.record(String(describing: error), named: "pairing-probe-error.txt")
                throw error
            }
            print(raw)
            #expect(raw.contains("CONTROL CLOSED"), "the gateway answered the raw path: \(raw)")
            let loopback = raw.split(separator: "\n").first { $0.hasPrefix("LOOPBACK") } ?? ""
            #expect(
                loopback.hasPrefix("LOOPBACK CLOSED") || loopback.hasPrefix("LOOPBACK NOREPLY"),
                "::1 over the guest's interface gets no byte of TLS: \(raw)")
        }
    }
}
