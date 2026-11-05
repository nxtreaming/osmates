import Foundation
import OSMatesDomain
import Testing

@Suite struct HostBoundaryTests {
    static func ip(_ text: String) -> IPAddress {
        guard let address = IPAddress(text) else { fatalError("\(text) is not an address") }
        return address
    }

    static func entry(_ name: String, _ text: String, loopback: Bool = false, broadcast: String? = nil)
        -> HostInterfaceRange
    {
        guard
            let range = HostInterfaceRange(
                interface: name, text, isLoopback: loopback, broadcast: broadcast.flatMap(IPv4Address.init))
        else { fatalError("\(text) is not a range") }
        return range
    }

    static let lo0 = [
        entry("lo0", "127.0.0.1/8", loopback: true), entry("lo0", "::1/128", loopback: true),
        entry("lo0", "fe80::1/64", loopback: true), entry("lo0", "10.254.254.254/32", loopback: true),
        entry("lo0", "fd00::1/128", loopback: true),
    ]

    @Test func neverHoldsLoopbackAndUnspecified() {
        for text in [
            "127.0.0.1", "127.255.255.254", "0.0.0.0", "0.1.2.3", "::", "::1", "::ffff:127.0.0.1", "ff01::1", "ff11::1",
        ] {
            #expect(HostBoundary.isNever(Self.ip(text)), "\(text)")
        }
        for text in ["128.0.0.1", "::2", "ff02::1", "fe80::1", "1.1.1.1"] {
            #expect(!HostBoundary.isNever(Self.ip(text)), "\(text)")
        }
    }

    @Test func lo0AliasesAreNeverAndTheRestIsHost() {
        let hosts = HostAddresses(
            Self.lo0 + [Self.entry("en0", "192.168.50.54/24"), Self.entry("utun3", "10.8.0.2/32")],
            gateways: [Self.ip("192.168.64.1")])
        for text in ["127.0.0.1", "::1", "10.254.254.254", "fd00::1"] {
            #expect(hosts.classify(Self.ip(text)) == .never, "\(text)")
        }
        for text in ["192.168.50.54", "10.8.0.2", "192.168.64.1"] {
            #expect(hosts.classify(Self.ip(text)) == .host, "\(text)")
        }
        #expect(hosts.classify(Self.ip("fe80::1")) == .elsewhere, "XNU scopes lo0's link-local")
        #expect(hosts.classify(Self.ip("192.168.50.99")) == .elsewhere)
    }

    @Test func linkLocalIsTheMacsOnlyAtItsMAC() {
        let shared = "fe80::7828:f3ff:febe:d1a3/64"
        let hosts = HostAddresses([
            Self.entry("en0", shared), Self.entry("awdl0", shared), Self.entry("llw0", shared),
            Self.entry("en0", "169.254.10.1/16"),
        ])
        let address = Self.ip("fe80::7828:f3ff:febe:d1a3")
        #expect(hosts.classify(address) == .elsewhere)
        #expect(hosts.classifyFrame(address, toMacMAC: true) == .host)
        #expect(hosts.classifyFrame(address, toMacMAC: false) == .elsewhere)
        #expect(hosts.classifyFrame(Self.ip("169.254.10.1"), toMacMAC: false) == .host, "XNU does not scope IPv4")
        #expect(hosts.classifyFrame(Self.ip("169.254.10.1"), toMacMAC: true) == .host)
    }

    @Test func bridgeBroadcastsCoverEveryAddressOnTheBridge() {
        let interfaces = [
            Self.entry("bridge100", "192.168.64.1/24", broadcast: "192.168.64.255"),
            Self.entry("bridge100", "10.77.3.1/24", broadcast: "10.77.3.127"),
            Self.entry("bridge100", "172.20.0.9/32"),
            Self.entry("en0", "192.168.50.54/24", broadcast: "192.168.50.255"),
        ]
        let gateway = IPv4Address(0xC0A8_4001)
        let set = HostAddresses(interfaces).bridgeBroadcasts(holding: gateway, subnet: IPRange("192.168.64.0/24"))
        let expected = [
            "192.168.64.255", "192.168.64.0", "10.77.3.127", "10.77.3.255", "10.77.3.0", "10.255.255.255", "10.0.0.0",
            "172.20.255.255", "172.20.0.0",
        ]
        #expect(set == Set(expected.compactMap(IPv4Address.init).map(\.value)))
        #expect(!set.contains(0xAC14_0009), "the alias is the Mac's own")
        #expect(!set.contains(0xC0A8_32FF), "en0's broadcast is another interface's")
        let floor = HostAddresses([]).bridgeBroadcasts(holding: gateway, subnet: IPRange("192.168.64.0/24"))
        #expect(floor == [0xC0A8_40FF, 0xC0A8_4000])
        let classA = HostAddresses([]).bridgeBroadcasts(
            holding: IPv4Address(0x0A4D_0301), subnet: IPRange("10.77.3.0/24"))
        #expect(
            classA
                == Set(
                    ["10.77.3.255", "10.77.3.0", "10.255.255.255", "10.0.0.0"].compactMap(IPv4Address.init).map(\.value)
                ))
        let classB = HostAddresses([]).bridgeBroadcasts(
            holding: IPv4Address(0xAC10_0501), subnet: IPRange("172.16.5.0/24"))
        #expect(classB.contains(0xAC10_FFFF))
    }

    @Test func refusesLoopbackAndUnspecifiedRanges() {
        let loopback =
            "a guest never reaches the Mac's loopback; have the service listen on another address and "
            + "allow host:<port>"
        for text in ["127.0.0.1:8080", "127.0.0.0/8", "[::1]:22", "[::ffff:127.0.0.1]"] {
            #expect(throws: EgressRuleError.self, "\(text)") { try EgressRule(text) }
            do {
                _ = try EgressRule(text)
            } catch {
                #expect(error.description.hasSuffix(loopback), "\(text): \(error.description)")
                if case .loopback = error {} else { Issue.record("\(text): \(error)") }
            }
        }
        for text in ["0.0.0.0/8", "[::]", "0.1.2.3"] {
            do {
                _ = try EgressRule(text)
                Issue.record("\(text) is a rule")
            } catch {
                #expect(error.description.hasSuffix("is not a destination"), "\(text): \(error.description)")
            }
        }
    }

    @Test func keepsWiderRanges() throws {
        _ = try EgressRule("0.0.0.0/0")
        _ = try EgressRule("[::/0]")
        _ = try EgressRule("tcp 10.0.0.0/8:22")
    }
}

@Suite struct MacReachTests {
    static let allowlist = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("tcp host:5432")])
    static let withoutHost = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("example.com")])

    @Test func macReachFollowsTheRun() {
        func status(_ policy: EgressPolicy, _ run: EgressRunState?, follows: Bool = true) -> EgressStatus {
            EgressStatus(policy: policy, run: run, pathFollowsPolicy: follows)
        }
        #expect(status(.open, .filtered).macReach(atNextStart: false) == .allButLoopback)
        #expect(status(Self.allowlist, .filtered).macReach(atNextStart: false) == .onlyHostRules)
        #expect(status(Self.withoutHost, .filtered).macReach(atNextStart: false) == MacReach.none)
        #expect(status(.blocked, .filtered).macReach(atNextStart: false) == MacReach.none)
        #expect(status(.open, .direct).macReach(atNextStart: false) == .kernel)
        #expect(status(.blocked, .detached).macReach(atNextStart: false) == MacReach.none)
        #expect(status(.open, .filtered).macReach(atNextStart: true) == .kernel, "a Virtualization.framework restart")
        #expect(status(.open, .filtered, follows: false).macReach(atNextStart: true) == .allButLoopback, "the engine")
        #expect(status(.open, nil).macReachLines.atNextStart == .kernel)
        #expect(status(.open, nil, follows: false).macReachLines.atNextStart == .allButLoopback)
        let setOpen = status(.open, .filtered).macReachLines
        #expect(setOpen.now == .allButLoopback && setOpen.atNextStart == .kernel)
        let direct = status(.open, .direct).macReachLines
        #expect(direct.now == .kernel && direct.atNextStart == nil)
    }
}

extension EgressRecordTests {
    @Test func aHostRefusalOffersAHostRule() throws {
        let record = EgressRecord.connection(
            transport: "tcp", source: "192.168.65.2", address: "192.168.50.54", port: 5432, decision: .refused,
            reason: .host, machine: VirtualMachineID())
        #expect(record.allowingRule == (try EgressRule("tcp host:5432")))
    }

    @Test func aLoopbackRefusalOffersNothing() {
        let record = EgressRecord.connection(
            transport: "udp", source: "192.168.65.2", address: "127.0.0.1", port: 53, decision: .refused,
            reason: .loopback, machine: VirtualMachineID())
        #expect(record.allowingRule == nil)
    }
}
