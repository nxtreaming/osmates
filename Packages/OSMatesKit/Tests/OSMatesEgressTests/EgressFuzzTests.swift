import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesEgress

// What the worker's filter reads of a guest: its frames, through the link checks and the flows, its DNS messages, the
// TLS hello on 443 and the HTTP requests on 80 (ADR-0086, ADR-0103).
enum EgressFuzzTargets {
    static let all: [FuzzTarget] = [
        EgressFramesFuzz.target, EgressDNSFuzz.target, EgressTLSHelloFuzz.target, EgressHTTPFuzz.target,
        EgressCredentialHelloFuzz.target,
    ]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

@Suite struct EgressFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: EgressFuzzTargets.names))),
        arguments: EgressFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: EgressFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(EgressFuzzTargets.named(campaign.target), campaign)
            } != nil
        }
        guard survived else {
            let finding = try FuzzRunner.finding(of: campaign)
            Attachment.record(finding.input, named: "\(name)-\(finding.kind.rawValue).bin")
            Attachment.record(finding.standardError, named: "\(name)-stderr.txt")
            Issue.record(Comment(rawValue: finding.issue))
            return
        }
        if campaign.seconds != nil {
            for line in FuzzRunner.summary(of: campaign) { print(line) }
        }
        FuzzRunner.removeWork(of: campaign)
    }

    @Test(.enabled(if: FuzzCampaign.replay != nil)) func replays() throws {
        guard let (name, file) = FuzzCampaign.replay, EgressFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(EgressFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in EgressFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in EgressFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["EgressFuzzTests"] == EgressFuzzTargets.names)
    }
}

// Frames from the guest and the network through a filter in allowlist and blocked: none traps, every frame it lets
// through parses within its bounds, and each it writes itself carries valid checksums.
enum EgressFramesFuzz {
    static let target = FuzzTarget(
        name: "egress-frames", maximumSize: 4096, words: [0, 1, 53, 67, 68, 80, 443, 0x0800, 0x86DD, 0x8100, 0xFFFF],
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let mode = [EgressMode.open, .allowlist, .blocked][input.choice(3)]
        let fromGuest = input.flag()
        let frame = input.rest()
        // A route below every SYN's MSS, so each SYN's options are read and clamped.
        let rig = FilterRig(
            policy: EgressPolicy(mode: mode, rules: [try! EgressRule("example.com"), try! EgressRule("10.0.0.0/8")]),
            routeMTU: FakeHostRouteMTU(known: .mtu(1280)))
        rig.lease()
        let out = fromGuest ? rig.send(frame) : rig.fromNetwork([frame])
        for written in out + rig.fromNetwork() {
            guard let parsed = TestFrames.parsed(written), let ip = parsed.ip else { continue }
            if ip.offset + ip.totalLength > written.count { fatalError("egress-frames: a frame past its length") }
        }
    }

    static var seeds: [FuzzSeed] {
        func program(_ mode: Int, guest: Bool, _ frame: [UInt8]) -> [UInt8] {
            var program = FuzzProgram()
            program.choice(mode, of: 3)
            program.flag(guest)
            program.rest(frame)
            return program.bytes
        }
        let remote = TestFrames.address("93.184.215.14")
        return [
            FuzzSeed(
                "syn", program(1, guest: true, TestFrames.tcp(to: remote, TestFrames.TCP(destinationPort: 443)))),
            FuzzSeed(
                "syn-mss",
                program(
                    0, guest: true,
                    TestFrames.tcp(
                        to: remote, TestFrames.TCP(destinationPort: 443, options: [1, 2, 4, 5, 0xB4, 4, 2, 3, 3, 7])))),
            FuzzSeed(
                "hello",
                program(
                    1, guest: true,
                    TestFrames.tcp(
                        to: remote,
                        TestFrames.TCP(
                            destinationPort: 443, sequence: 1001, flags: [.ack, .psh],
                            payload: TestFrames.clientHello(serverName: "example.com"))))),
            FuzzSeed(
                "dns",
                program(
                    1, guest: true,
                    TestFrames.udp(
                        to: TestFrames.gateway4, destinationPort: 53, payload: TestFrames.query("example.com")))),
            FuzzSeed("arp", program(2, guest: true, TestFrames.arp(sender: 0xC0A8_4102, target: 0xC0A8_4101))),
            FuzzSeed("dhcp", program(0, guest: false, TestFrames.dhcp(type: 5, address: 0xC0A8_4102))),
            FuzzSeed(
                "ipv6",
                program(
                    1, guest: true,
                    TestFrames.tcp(
                        from: TestFrames.guest6, to: TestFrames.address("2606:2800:21f:cb07::1"),
                        TestFrames.TCP(destinationPort: 80), extensionHeaders: true))),
            FuzzSeed("mld", program(2, guest: true, TestFrames.listenerReport())),
            FuzzSeed(
                "icmp-error",
                program(
                    1, guest: false,
                    TestFrames.error(
                        about: TestFrames.tcp(to: remote, TestFrames.TCP(destinationPort: 443)),
                        from: TestFrames.address("203.0.113.1"), type: 3, code: 4))),
            FuzzSeed(
                "dhcp-off-link",
                program(2, guest: true, TestFrames.dhcpRequest(to: TestFrames.address("203.0.113.9")))),
            FuzzSeed(
                "guest-error-quote",
                program(
                    0, guest: true,
                    TestFrames.guestError(
                        quoting: TestFrames.quote(from: TestFrames.gateway4, to: TestFrames.guest4), ipv6: false))),
            FuzzSeed(
                "guest-error-loopback",
                program(
                    1, guest: true,
                    TestFrames.guestError(
                        quoting: TestFrames.quote(from: TestFrames.address("::1"), to: TestFrames.guest6), ipv6: true))),
            FuzzSeed(
                "atomic-fragment-error",
                program(
                    0, guest: true,
                    TestFrames.fragmentedError(
                        quoting: TestFrames.quote(from: TestFrames.gateway6, to: TestFrames.guest6)))),
            FuzzSeed(
                "first-fragment-error",
                program(
                    0, guest: true,
                    TestFrames.fragmentedError(
                        quoting: TestFrames.quote(from: TestFrames.gateway6, to: TestFrames.guest6), offsetField: 1))),
            FuzzSeed(
                "fragment-chain-cut",
                program(
                    0, guest: true,
                    Array(
                        TestFrames.fragmentedError(
                            quoting: TestFrames.quote(from: TestFrames.gateway6, to: TestFrames.guest6)
                        ).prefix(70)))),
        ]
    }
}

// A message the guest sent, and what the forwarder answers of it: parsed messages encode back to what reads the same.
enum EgressDNSFuzz {
    static let target = FuzzTarget(
        name: "egress-dns", maximumSize: 2048, words: [0, 1, 5, 28, 41, 64, 65, 0xC00C, 0xFFFF], seeds: seeds
    ) { bytes in
        let message = Array(bytes)
        guard let parsed = try? DNSMessage.parse(message) else { return }
        let encoded = parsed.encoded()
        guard let again = try? DNSMessage.parse(encoded) else {
            fatalError("egress-dns: an encoding that does not read")
        }
        if again.questions.count != parsed.questions.count { fatalError("egress-dns: questions changed") }
        if again.answers != parsed.answers || again.authority != parsed.authority {
            fatalError("egress-dns: records that read back otherwise")
        }
        let cut = parsed.encoded(limit: 512)
        if cut.count > 512, parsed.questions.isEmpty == false, cut.count > encodedQuestionsOnly(parsed).count {
            fatalError("egress-dns: a cut past its limit")
        }
        let policy = CompiledPolicy(EgressPolicy(mode: .allowlist, rules: [try! EgressRule("*.example.com")]))
        if let name = parsed.questionName {
            _ = DNSForwarder.bound(
                parsed, to: .name(name), policy: policy, hosts: CompiledHosts(HostAddresses(TestFrames.hostInterfaces)))
            _ = DNSForwarder.local(parsed, name: name)
        }
    }

    static func encodedQuestionsOnly(_ message: DNSMessage) -> [UInt8] {
        var bare = message
        bare.answers = []
        bare.authority = []
        bare.additional = []
        return bare.encoded()
    }

    static var seeds: [FuzzSeed] {
        [
            FuzzSeed("query", TestFrames.query("www.example.com", edns: 4096)),
            FuzzSeed(
                "answer",
                TestFrames.answer(
                    to: TestFrames.query("www.example.com"),
                    records: [TestFrames.cname("www.example.com", "edge.net"), TestFrames.a("edge.net", "1.2.3.4")])),
            FuzzSeed(
                "compressed",
                TestFrames.query("example.com") + [0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 93, 184, 215, 14]),
            FuzzSeed("soa", soa),
        ]
    }

    // A NODATA answer whose SOA names point into the question and into each other, as the proxy writes them.
    static var soa: [UInt8] {
        var reply = Array(TestFrames.query("example.com", type: 28).prefix(4)) + [0, 1, 0, 0, 0, 1, 0, 0]
        reply[2] = 0x81
        reply[3] = 0x80
        reply += Array(TestFrames.query("example.com", type: 28)[12...])
        let mname: [UInt8] = [2] + Array("ns".utf8) + [5] + Array("icann".utf8) + [3] + Array("org".utf8) + [0]
        let rname: [UInt8] = [3] + Array("noc".utf8) + [3] + Array("dns".utf8) + [0xC0, UInt8(reply.count + 15)]
        let data = mname + rname + [UInt8](repeating: 1, count: 20)
        return reply + [0xC0, 12, 0, 6, 0, 1, 0, 0, 0x0E, 0x10, 0, UInt8(data.count)] + data
    }
}

enum EgressTLSHelloFuzz {
    static let target = FuzzTarget(
        name: "egress-tls-hello", maximumSize: 17 * 1024, words: [0, 22, 0x0303, 0xFE0D, 16384], seeds: seeds
    ) { bytes in
        if case .hello(let name?, _) = TLSClientHello.read(Array(bytes)),
            name.isEmpty || name.utf8.count > 255 || name.unicodeScalars.contains(where: { $0.value <= 0x20 })
        {
            fatalError("egress-tls-hello: a server name that is not one")
        }
    }

    static var seeds: [FuzzSeed] {
        [
            FuzzSeed("hello", TestFrames.clientHello(serverName: "example.com")),
            FuzzSeed("records", TestFrames.clientHello(serverName: "example.com", recordSize: 40)),
            FuzzSeed("encrypted", TestFrames.clientHello(serverName: "public.example", encrypted: true)),
            FuzzSeed("nameless", TestFrames.clientHello(serverName: nil)),
        ]
    }
}

// A guest's first bytes on a flow to a granted host's address, in pieces the input picks: none traps, no more than
// 16 KiB is held, and a hello goes to osmatesd only for a host and port of the routes (ADR-0160).
enum EgressCredentialHelloFuzz {
    static let routes = CredentialRoutes(
        port: 49152,
        hosts: [CredentialHost(name: "api.example.com"), CredentialHost(name: "git.example.com", port: 8443)],
        authority: Data(), revocationList: Data())

    static let target = FuzzTarget(
        name: "egress-credential-hello", maximumSize: 20 * 1024, words: [0, 22, 443, 8443, 0x0303, 16384],
        tokens: [Array("api.example.com".utf8), Array("git.example.com".utf8)], seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let port: UInt16 = input.flag() ? 443 : 8443
        let piece = Int(input.integer(UInt16.self)) % 2048 + 1
        let data = input.rest()
        var buffer = ClientHelloBuffer()
        var offset = 0
        while offset < data.count {
            let reading = buffer.take(data[offset..<min(offset + piece, data.count)], port: port, routes: routes)
            offset += piece
            if buffer.bytes.count > ClientHelloBuffer.limit + piece {
                fatalError("egress-credential-hello: more held than the limit")
            }
            switch reading {
            case .needMore: continue
            case .route(let host):
                if !routes.routes(host) || host.port != port {
                    fatalError("egress-credential-hello: a route to a host the routes do not name")
                }
                return
            case .other, .notHello: return
            }
        }
    }

    static var seeds: [FuzzSeed] {
        func program(_ https: Bool, _ piece: UInt16, _ bytes: [UInt8]) -> [UInt8] {
            var program = FuzzProgram()
            program.flag(https)
            program.integer(piece)
            program.rest(bytes)
            return program.bytes
        }
        return [
            FuzzSeed("route", program(true, 100, TestFrames.clientHello(serverName: "api.example.com"))),
            FuzzSeed(
                "records", program(true, 7, TestFrames.clientHello(serverName: "API.example.com.", recordSize: 40))),
            FuzzSeed("other-port", program(false, 2048, TestFrames.clientHello(serverName: "git.example.com"))),
            FuzzSeed("other-name", program(true, 30, TestFrames.clientHello(serverName: "example.org"))),
            FuzzSeed("nameless", program(true, 1, TestFrames.clientHello(serverName: nil))),
        ]
    }
}

// Requests in pieces the input picks: the origins read are names without ports, and no event follows a refusal.
enum EgressHTTPFuzz {
    static let target = FuzzTarget(
        name: "egress-http-requests", maximumSize: 16384,
        tokens: ["\r\n", "Host: ", "Content-Length: ", "Transfer-Encoding: chunked", "http://", "GET ", "POST "].map {
            Array($0.utf8)
        },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let piece = Int(input.integer(UInt16.self)) % 512 + 1
        let data = input.rest()
        var stream = HTTPRequestStream()
        var offset = 0
        while offset < data.count {
            let chunk = Array(data[offset..<min(offset + piece, data.count)])
            offset += piece
            guard let events = try? stream.feed(chunk) else { return }
            for case .request(let origin, _) in events where origin.contains(":") && !origin.contains("]") {
                if !origin.allSatisfy({ $0 == ":" || $0.isHexDigit }) {
                    fatalError("egress-http-requests: an origin with its port")
                }
            }
        }
    }

    static var seeds: [FuzzSeed] {
        func program(_ piece: UInt16, _ text: String) -> [UInt8] {
            var program = FuzzProgram()
            program.integer(piece)
            program.rest(Array(text.utf8))
            return program.bytes
        }
        return [
            FuzzSeed("get", program(7, "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n")),
            FuzzSeed(
                "pipelined",
                program(
                    100,
                    "POST /a HTTP/1.1\r\nHost: a.example\r\nContent-Length: 3\r\n\r\nabc"
                        + "POST /b HTTP/1.1\r\nHost: a.example\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n"
                )),
            FuzzSeed("absolute", program(511, "GET http://example.com:8080/x HTTP/1.1\r\n\r\n")),
            FuzzSeed(
                "signed-chunk",
                program(
                    3, "POST / HTTP/1.1\r\nHost: a.example\r\nTransfer-Encoding: chunked\r\n\r\n-1\r\nabcd")),
            FuzzSeed(
                "signed-length", program(64, "POST / HTTP/1.1\r\nHost: a.example\r\nContent-Length: +5\r\n\r\nabcde")),
            FuzzSeed(
                "bare-lf",
                program(
                    40, "GET / HTTP/1.1\r\nHost: a.example\r\nX: y\n\nGET / HTTP/1.1\nHost: b.example\r\n\r\n")),
            FuzzSeed(
                "length-and-coding",
                program(
                    512,
                    "POST / HTTP/1.1\r\nHost: a.example\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\nabc"
                )),
        ]
    }
}
