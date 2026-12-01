import Darwin
import Foundation
import OSMatesDomain
import Testing

// Forwards of the Mac's 127.0.0.1 and ::1 to services on a Debian guest's loopback, through its agent, added
// and removed while the machine runs, from the CLI and MCP; and ssh's path through the agent (ADR-0084). One guest at a
// time. The suite uses Mac ports 18000 to 18010 and 15300 to 15301, and fails when another program holds them.
extension IntegrationTests {
    @Suite(.serialized) struct PortForwards {
        let environment = IntegrationEnvironment.current

        func machine(_ prefix: String, in environment: IntegrationEnvironment) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            return name
        }

        // Servers of python3, which Debian's cloud image has for cloud-init, as root for as long as the machine runs.
        static func tcpEcho(_ family: String, _ address: String, _ port: Int) -> String {
            """
            import socket, threading
            s = socket.socket(socket.\(family), socket.SOCK_STREAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(("\(address)", \(port)))
            s.listen(64)
            def serve(c):
                while True:
                    d = c.recv(1 << 16)
                    if not d:
                        break
                    c.sendall(d)
                c.shutdown(socket.SHUT_WR)
                c.close()
            while True:
                c, _ = s.accept()
                threading.Thread(target=serve, args=(c,), daemon=True).start()
            """
        }

        static func udpEcho(_ port: Int) -> String {
            """
            import socket
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 20)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 1 << 20)
            s.bind(("127.0.0.1", \(port)))
            while True:
                d, a = s.recvfrom(70000)
                s.sendto(d, a)
            """
        }

        // Answers one line and closes, to tell which port a connection reached.
        static func says(_ word: String, on port: Int) -> String {
            """
            import socket
            s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(("::1", \(port)))
            s.listen(16)
            while True:
                c, _ = s.accept()
                c.sendall(b"\(word)")
                c.close()
            """
        }

        func serve(_ code: String, in machine: String, _ environment: IntegrationEnvironment) throws {
            try environment.run(environment.cli, "vm", "exec", "--detach", machine, "--", "python3", "-c", code)
        }

        // Until `ss` lists the guest's port, TCP or UDP.
        func waitForGuestPort(_ port: Int, udp: Bool = false, in machine: String, _ environment: IntegrationEnvironment)
            async throws
        {
            let listed = try await environment.eventually(timeout: .seconds(30)) {
                let sockets = try environment.guestOutput(machine, "ss", udp ? "-Hlun" : "-Hltn")
                return sockets.contains(":\(port) ")
            }
            #expect(listed, "the guest serves port \(port)")
        }

        func set(_ machine: String, _ options: String..., environment: IntegrationEnvironment) throws -> String {
            try IntegrationEnvironment.run(environment.cli, ["vm", "set", machine] + options)
        }

        func events(of machine: String, _ environment: IntegrationEnvironment) throws -> String {
            try environment.run(environment.cli, "vm", "events", machine)
        }

        // The forwards `listening` names must be among what lsof lists, so that an empty listing cannot pass.
        func expectsLoopbackOnly(_ machine: String, listening: [String], _ environment: IntegrationEnvironment) throws {
            let id = try environment.info(of: machine).status.id
            let workers = environment.workers(of: id)
            try #require(!workers.isEmpty, "pgrep finds the machine's worker")
            let addresses = try Listening.addresses(of: [try environment.daemonProcessIdentifier()] + workers)
            for listened in listening {
                #expect(addresses.contains(listened), "lsof lists \(listened) among \(addresses)")
            }
            let others = addresses.filter { !Listening.isLoopback($0) }
            #expect(others.isEmpty, "osmatesd and the worker listen on \(others)")
            print("osmatesd and the worker listen on \(addresses.joined(separator: ", ")).")
        }

        static func random(_ count: Int) -> Data {
            var generator = SystemRandomNumberGenerator()
            var data = Data(capacity: count + 8)
            while data.count < count {
                withUnsafeBytes(of: generator.next() as UInt64) { data.append(contentsOf: $0) }
            }
            return data.prefix(count)
        }

        @Test(.timeLimit(.minutes(30))) func forwardsTCPAndUDPFromBothLoopbackAddresses() async throws {
            let environment = try #require(environment)
            let name = try machine("ports-cli", in: environment)
            defer { environment.remove(name) }
            let address = try #require(
                try environment.info(of: name).agent?.guest?.addresses.map(\.address).first { IPv4Address($0) != nil })
            _ = try environment.guestOutput(
                name, "sh", "-c", "mkdir -p /tmp/www && echo osmates-forward > /tmp/www/index.html")
            try serve(Self.tcpEcho("AF_INET", "127.0.0.1", 8000), in: name, environment)
            try serve(Self.tcpEcho("AF_INET6", "::1", 9000), in: name, environment)
            try serve(Self.says("nine", on: 9001), in: name, environment)
            try serve(Self.udpEcho(5300), in: name, environment)
            try environment.run(
                environment.cli, "vm", "exec", "--detach", name, "--", "python3", "-m", "http.server", "8080", "--bind",
                "127.0.0.1", "--directory", "/tmp/www")
            try environment.run(
                environment.cli, "vm", "exec", "--detach", name, "--", "python3", "-m", "http.server", "8081", "--bind",
                address, "--directory", "/tmp/www")
            for port in [8000, 9000, 9001, 8080, 8081] {
                try await waitForGuestPort(port, in: name, environment)
            }
            try await waitForGuestPort(5300, udp: true, in: name, environment)

            let listed = try set(
                name, "--forward", "18000:8000", "--forward", "18001:[::1]:9000", "--forward", "18002:8080",
                "--forward", "18003:\(address):8081", "--forward", "15300:5300/udp", environment: environment)
            #expect(listed.contains("tcp 18000 to localhost:8000 in the guest: listening"), "\(listed)")

            // 1 GiB through 127.0.0.1, with its SHA-256 on both ends.
            let gibibyte = try environment.makeGibibyte(named: "\(name).gib")
            defer { try? FileManager.default.removeItem(at: gibibyte.url) }
            let echoed = try LoopbackClient("127.0.0.1", port: 18000).echo(gibibyte.url)
            #expect(echoed.sha256 == gibibyte.sha256.prefix(64).description && echoed.bytes == 1 << 30)
            #expect(echoed.took < .seconds(120))
            let seconds = Double(echoed.took.components.seconds) + Double(echoed.took.components.attoseconds) / 1e18
            print(
                String(
                    format: "1 GiB went through 127.0.0.1:18000 and back in %.1f s, %.1f MB/s each way.", seconds,
                    Double(1 << 30) / seconds / 1e6))
            let sixteen = Self.random(16 << 20)
            #expect(try LoopbackClient("::1", port: 18000).echo(sixteen) == sixteen)
            #expect(try LoopbackClient("::1", port: 18001).echo(sixteen) == sixteen)

            for port in [18002, 18003] {
                let page = try environment.run(
                    URL(filePath: "/usr/bin/curl"), "--silent", "--max-time", "10", "http://localhost:\(port)/")
                #expect(page.contains("osmates-forward"), "\(port): \(page)")
            }

            // Each half closes on its own (RFC 9293).
            let half = try LoopbackClient("127.0.0.1", port: 18000)
            try half.send(Data("half".utf8))
            half.finish()
            #expect(try half.receiveAll() == Data("half".utf8))

            for source in ["127.0.0.1", "::1"] {
                let peer = try LoopbackClient(source, port: 15300, type: SOCK_DGRAM, timeout: 5)
                peer.setSendBuffer(65_535)
                for length in stride(from: 1, through: 1400, by: 7) {
                    let datagram = Self.random(length)
                    try peer.sendDatagram(datagram)
                    #expect(try peer.receiveDatagram() == datagram, "\(source) \(length)")
                }
                let largest = Self.random(65_507)
                try peer.sendDatagram(largest)
                #expect(try peer.receiveDatagram() == largest, "\(source) 65,507 bytes")
            }

            // http.server closed first, so the Mac's side of 18002 waits out TIME_WAIT: the port binds again at once.
            let readded = try set(name, "--unforward", "18002", "--forward", "18002:8080", environment: environment)
            #expect(readded.contains("tcp 18002 to localhost:8080 in the guest: listening"), "\(readded)")
            #expect(
                try environment.run(
                    URL(filePath: "/usr/bin/curl"), "--silent", "--max-time", "10", "http://localhost:18002/"
                ).contains("osmates-forward"))

            // A new target keeps the sockets and the connections open on them.
            let open = try LoopbackClient("127.0.0.1", port: 18000)
            try open.send(Data("a".utf8))
            #expect(try open.receive() == Data("a".utf8))
            _ = try set(name, "--forward", "18000:9001", environment: environment)
            try open.send(Data("b".utf8))
            #expect(try open.receive() == Data("b".utf8), "the open connection still echoes")
            #expect(try LoopbackClient("127.0.0.1", port: 18000).receiveAll() == Data("nine".utf8))

            // A removal refuses new connections on both addresses and resets the open one.
            let removed = try LoopbackClient("::1", port: 18001)
            try removed.send(Data("c".utf8))
            #expect(try removed.receive() == Data("c".utf8))
            _ = try set(name, "--unforward", "18001", environment: environment)
            #expect(removed.ending() == ECONNRESET)
            #expect(LoopbackClient.refuses("127.0.0.1", port: 18001) && LoopbackClient.refuses("::1", port: 18001))

            // Ports below 1024, and ports in use, are refused with why.
            let privileged = environment.failure(["vm", "set", name, "--forward", "80:80"])
            #expect(privileged?.contains("macOS lets only root bind ports below 1024") == true, "\(privileged ?? "")")
            let holder = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(holder) }
            _ = LoopbackClient.withAddress("127.0.0.1", 18005) { bind(holder, $0, $1) }
            listen(holder, 1)
            let inUse = environment.failure(["vm", "set", name, "--forward", "18005"])
            #expect(inUse?.contains("127.0.0.1:18005 (tcp) is in use") == true, "\(inUse ?? "")")

            // A guest port where nothing listens resets each connection and says why, once.
            _ = try set(name, "--forward", "18006:7999", environment: environment)
            let endings = try (0..<10).map { _ in try LoopbackClient("127.0.0.1", port: 18006).ending() }
            #expect(endings.allSatisfy { $0 == ECONNRESET }, "\(endings)")
            #expect(
                try await environment.eventually {
                    try events(of: name, environment).contains(
                        "a connection to Mac port 18006 (tcp) was refused: "
                            + "nothing listens on localhost:7999 in the guest"
                    )
                })

            try expectsLoopbackOnly(
                name, listening: ["127.0.0.1:18000", "[::1]:18000", "127.0.0.1:15300", "[::1]:15300"], environment)

            // Forwards listen again at the next start, and a clone has none.
            try await environment.stopsAndWaits(name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let forwards = try #require(try environment.info(of: name).forwards)
            #expect(forwards.count == 5 && forwards.allSatisfy { $0.state == .listening }, "\(forwards)")
            try await environment.stopsAndWaits(name)
            let clone = "\(name)-clone"
            defer { environment.remove(clone) }
            let cloned = try environment.run(environment.cli, "vm", "clone", name, clone)
            #expect(cloned.contains("Forwards are not cloned"), "\(cloned)")
            #expect(try environment.info(of: clone).configuration?.forwards == nil)
        }

        // ADR-0077: an agent needs scope network; the person answers each addition in the Agent Question window, which
        // the test opens by the question's link and presses through Accessibility when it may.
        @Test(.timeLimit(.minutes(15))) func forwardsThroughMCP() async throws {
            let environment = try #require(environment)
            let name = try machine("ports-mcp", in: environment)
            defer { environment.remove(name) }
            try serve(Self.tcpEcho("AF_INET", "127.0.0.1", 8000), in: name, environment)
            try serve(Self.udpEcho(5300), in: name, environment)
            try await waitForGuestPort(8000, in: name, environment)
            try await waitForGuestPort(5300, udp: true, in: name, environment)
            let session = try MCPSession(environment: environment, machine: name)
            defer { session.close() }
            let replies = QuestionReplies()
            let text = MCPSession.text(of:)

            let privileged = try replies.call(session, "vm_forward", ["vm": name, "add": ["443:443"]])
            #expect(text(privileged).contains("macOS lets only root bind ports below 1024"), "\(text(privileged))")

            // The call waits up to 20 seconds for the person's answer, as for a client without URL elicitation.
            let call = Task {
                text(try replies.call(session, "vm_forward", ["vm": name, "add": ["18004:8000", "15301:5300/udp"]]))
            }
            if Accessibility.isTrusted {
                let requested = try ["18004:8000", "15301:5300/udp"].map { try PortForward(parsing: $0) }
                let window = try #require(
                    try await environment.openQuestion(
                        session: session, machine: name, replies: replies,
                        matching: {
                            if case .forward(let question) = $0 {
                                Set(question.forwards) == Set(requested)
                            } else {
                                false
                            }
                        }))
                let allow = try #require(try await window.waitForElement("question.allow"))
                #expect(Accessibility.press(allow))
            }
            let answered = try await call.value
            if Accessibility.isTrusted {
                try #require(
                    !answered.contains("asking the person"), "The window did not approve the forwards: \(answered)")
                #expect(answered.contains("tcp 18004 to localhost:8000 in the guest: listening"), "\(answered)")
            } else if answered.contains("asking the person") {
                // Without Accessibility the person answers by hand, a manual check; the CLI adds them for the rest.
                withKnownIssue("The addition through MCP needs the person's answer, which only Accessibility gives") {
                    Issue.record("vm_forward asked the person: \(answered)")
                }
                _ = try set(name, "--forward", "18004:8000", "--forward", "15301:5300/udp", environment: environment)
            } else {
                #expect(answered.contains("tcp 18004 to localhost:8000 in the guest: listening"), "\(answered)")
            }
            try await removesThroughMCP(name, session, environment)
        }

        func removesThroughMCP(_ name: String, _ session: MCPSession, _ environment: IntegrationEnvironment)
            async throws
        {
            let text = MCPSession.text(of:)
            let sent = Self.random(1 << 20)
            #expect(try LoopbackClient("::1", port: 18004).echo(sent) == sent)
            let peer = try LoopbackClient("127.0.0.1", port: 15301, type: SOCK_DGRAM, timeout: 5)
            try peer.sendDatagram(Data("udp".utf8))
            #expect(try peer.receiveDatagram() == Data("udp".utf8))

            let listed = try session.call("vm_forward", ["vm": name])
            #expect(text(listed).contains("udp 15301 to localhost:5300 in the guest: listening"), "\(text(listed))")
            _ = try session.call("vm_forward", ["vm": name, "remove": ["18004", "15301/udp"]])
            #expect(LoopbackClient.refuses("127.0.0.1", port: 18004) && LoopbackClient.refuses("::1", port: 18004))
            let info = try session.call("vm_info", ["vm": name])
            #expect(!text(info).contains("18004"), "\(text(info))")
        }

        // `osmates ssh` and its stderr, which says when it went through the guest agent.
        func ssh(_ name: String, _ environment: IntegrationEnvironment) throws -> (status: Int32, errors: String) {
            let finished = try IntegrationEnvironment.finished(
                environment.cli, ["ssh", name, "--", "-o", "BatchMode=yes", "-n", "true"])
            return (finished.status, String(decoding: finished.errorData, as: UTF8.self))
        }

        // An sshd that serves only the guest's own loopback is reached through the agent.
        @Test(.timeLimit(.minutes(10))) func sshGoesThroughTheAgent() async throws {
            let environment = try #require(environment)
            let name = try machine("ports-ssh", in: environment)
            defer { environment.remove(name) }
            let direct = try ssh(name, environment)
            #expect(
                direct.status == 0 && !direct.errors.contains("through its guest agent"),
                "the direct path first: \(direct.errors)")
            _ = try environment.guestOutput(
                name, "sh", "-c",
                "printf 'ListenAddress 127.0.0.1\\nListenAddress ::1\\n' > /etc/ssh/sshd_config.d/osmates-local.conf "
                    + "&& systemctl restart ssh")

            let (status, errors) = try ssh(name, environment)

            #expect(status == 0, "\(errors)")
            #expect(errors.contains("reached \(name) through its guest agent"), "\(errors)")
        }

        @Test(.timeLimit(.minutes(10))) func sshWithTheLinkDown() async throws {
            let environment = try #require(environment)
            let name = try machine("ports-link", in: environment)
            defer { environment.remove(name) }
            let interface = try #require(
                try environment.info(of: name).agent?.guest?.addresses.first { IPv4Address($0.address) != nil }?
                    .interface)
            _ = try environment.guestOutput(name, "ip", "link", "set", interface, "down")
            defer { _ = try? environment.guestOutput(name, "ip", "link", "set", interface, "up") }

            let started = ContinuousClock.now
            let (status, errors) = try ssh(name, environment)

            #expect(status == 0, "\(errors)")
            #expect(errors.contains("through its guest agent"), "\(errors)")
            print("ssh went through the agent \(ContinuousClock.now - started) after the start, with the link down.")
        }
    }
}
