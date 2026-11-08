import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct EgressRuleTests {
    @Test func parsesNamesWildcardsRangesHostAndPresets() throws {
        #expect(try EgressRule("github.com").destination == .name(.exact(try DomainName("github.com"))))
        #expect(try EgressRule("*.github.com").destination == .name(.subdomains(of: try DomainName("github.com"))))
        #expect(try EgressRule("10.0.0.0/8").destination == .addresses(IPRange("10.0.0.0/8")!))
        #expect(try EgressRule("[2001:db8::/32]:443").ports == [PortRange(443)!])
        #expect(try EgressRule("tcp host:8080").destination == .host)
        #expect(try EgressRule("preset:packages").preset == .packages)
        #expect(try EgressRule("udp 10.0.0.0/8:53").transport == .udp)
    }

    @Test func appliesDefaultPorts() throws {
        let name = try EgressRule("example.com")
        #expect(name.allows(.tcp, port: 443))
        #expect(name.allows(.tcp, port: 80))
        #expect(!name.allows(.tcp, port: 22))
        #expect(!name.allows(.udp, port: 443))
        let range = try EgressRule("10.0.0.0/8")
        #expect(range.allows(.udp, port: 53))
        #expect(range.allows(.tcp, port: 1))
        #expect(try EgressRule("tcp host:8080").allows(.tcp, port: 8080))
        #expect(try EgressRule("example.com:22,8000-8100").allows(.tcp, port: 8050))
    }

    @Test(arguments: [
        "", "*.com", "a*.b.com", String(repeating: "a", count: 64) + ".com",
        (0..<5).map { _ in String(repeating: "a", count: 62) }.joined(separator: "."), "bücher.de", "example.com:0",
        "example.com:9-1", "2001:db8::/32:443", "host", "preset:other", "printer.local", "254.169.in-addr.arpa",
        "localhost", "udp example.com", "tcp preset:github",
    ])
    func refusesBadRules(text: String) {
        #expect(throws: EgressRuleError.self) { try EgressRule(text) }
    }

    @Test func refusesNonASCIIWithAnALabelHint() {
        #expect {
            try EgressRule("bücher.de")
        } throws: { error in
            (error as? EgressRuleError)?.description.contains("xn--") == true
        }
    }

    @Test(arguments: [
        "example.com", "*.example.com", "tcp example.com:22", "10.0.0.0/8", "[2001:db8::/32]:443", "tcp host:8080",
        "preset:github", "udp 1.1.1.1:53",
    ])
    func textRoundTrips(text: String) throws {
        let rule = try EgressRule(text)
        #expect(rule.description == text)
        #expect(try EgressRule(rule.description) == rule)
    }

    @Test func jsonRoundTrips() throws {
        let policy = EgressPolicy(
            mode: .allowlist, rules: [try EgressRule("example.com"), try EgressRule("tcp host:22")])
        let data = try JSONEncoder().encode(policy)
        #expect(String(decoding: data, as: UTF8.self).contains(#""tcp host:22""#))
        #expect(try JSONDecoder().decode(EgressPolicy.self, from: data) == policy)
    }
}

@Suite struct DomainPatternTests {
    @Test func matchesWithoutCaseOrTrailingDot() throws {
        #expect(try DomainPattern("example.com").matches(try DomainName("EXAMPLE.com.")))
    }

    @Test func wildcardMatchesSubdomainsNotTheName() throws {
        let pattern = try DomainPattern("*.github.com")
        #expect(pattern.matches(try DomainName("api.github.com")))
        #expect(pattern.matches(try DomainName("a.b.github.com")))
        #expect(!pattern.matches(try DomainName("github.com")))
    }

    @Test func doesNotMatchAcrossLabelBoundaries() throws {
        let pattern = try DomainPattern("*.github.com")
        #expect(!pattern.matches(try DomainName("notgithub.com")))
        #expect(!pattern.matches(try DomainName("github.com.evil.example")))
        #expect(!(try DomainPattern("github.com")).matches(try DomainName("notgithub.com")))
    }

    @Test(arguments: ["x.local", "1.0.254.169.in-addr.arpa", "8.e.f.ip6.arpa", "_dns.resolver.arpa", "localhost"])
    func knowsLocallyServedNames(name: String) throws {
        #expect(try DomainName(name).isLocallyServed)
    }

    @Test func liesBelowNamesTheParents() throws {
        #expect(try DomainPattern("api.example.com").liesBelow(try DomainName("example.com")))
        #expect(!(try DomainPattern("example.com")).liesBelow(try DomainName("example.com")))
        #expect(try DomainPattern("*.example.com").liesBelow(try DomainName("example.com")))
    }
}

@Suite struct AddressRangeTests {
    @Test func parsesAndPrintsIPv6PerRFC5952() {
        #expect(IPAddress("2001:0db8:0000:0000:0000:0000:0000:0001")?.description == "2001:db8::1")
        #expect(IPAddress("::ffff:10.0.0.1") != nil)
        #expect(IPAddress(":::") == nil)
        #expect(IPAddress("1::2::3") == nil)
    }

    @Test func rangesContainTheirAddresses() throws {
        let range = try #require(IPRange("10.0.0.0/8"))
        #expect(range.contains(IPAddress("10.255.0.1")!))
        #expect(!range.contains(IPAddress("11.0.0.1")!))
        let six = try #require(IPRange("2001:db8::/32"))
        #expect(six.contains(IPAddress("2001:db8:1::1")!))
        #expect(!six.contains(IPAddress("10.0.0.1")!))
        #expect(IPRange("10.1.2.3/8")?.description == "10.0.0.0/8")
        #expect(IPRange("10.0.0.0/33") == nil)
    }

    @Test(arguments: [
        "10.1.2.3", "100.64.0.1", "127.0.0.1", "169.254.1.1", "::1", "fd00::1", "fe80::1", "64:ff9b:1::1", "2001::1",
        "::ffff:10.0.0.1", "64:ff9b::a00:1", "2002:a00:1::",
    ])
    func notGloballyReachable(text: String) throws {
        #expect(try #require(IPAddress(text)).isGloballyReachable == false)
    }

    @Test(arguments: ["1.1.1.1", "2606:4700::1111", "64:ff9b::101:101", "::ffff:1.1.1.1", "2002:101:101::"])
    func globallyReachable(text: String) throws {
        #expect(try #require(IPAddress(text)).isGloballyReachable)
    }
}

@Suite struct EgressPolicyTests {
    @Test func presetsExpandToTheirRules() throws {
        let policy = EgressPolicy(mode: .allowlist, rules: [try EgressRule("preset:github")])
        let rules = policy.expandedRules.map(\.description)
        #expect(rules.contains("tcp github.com:22"))
        #expect(rules.filter { $0.contains("registryv2prod.blob.core.windows.net") }.count == 4)
        #expect(!rules.contains("*.github.io"))
    }

    // The hosts GitHub's certificate chains name, over plain HTTP, and Windows' root list (ADR-0086).
    @Test func githubReachesItsCertificatesRevocationAndIssuers() throws {
        let rules = EgressPreset.github.rules
        let certificateHosts = [
            "ocsp.sectigo.com", "crl.sectigo.com", "crt.sectigo.com", "ocsp.usertrust.com", "crl.usertrust.com",
            "yr1.c.lencr.org", "yr1.i.lencr.org", "yr.c.lencr.org", "yr.i.lencr.org", "x1.c.lencr.org",
            "x1.i.lencr.org", "ctldl.windowsupdate.com",
        ]
        #expect(
            rules.map(\.description) == [
                "github.com", "*.github.com", "*.githubusercontent.com", "*.githubassets.com", "ghcr.io", "*.ghcr.io",
                "mavenregistryv2prod.blob.core.windows.net", "npmregistryv2prod.blob.core.windows.net",
                "nugetregistryv2prod.blob.core.windows.net", "rubygemsregistryv2prod.blob.core.windows.net",
                "tcp github.com:22",
            ] + certificateHosts)
        for host in certificateHosts {
            let rule = try #require(rules.first { $0.description == host })
            #expect(rule.destination == .name(.exact(try DomainName(host))))
            #expect(rule.allows(.tcp, port: 80), "\(host)")
        }
    }

    @Test func atMost512Rules() throws {
        let rules = try (0..<513).map { try EgressRule("n\($0).example.com") }
        #expect(throws: EgressRuleError.self) { try EgressPolicy(mode: .allowlist, rules: rules).validate() }
        try EgressPolicy(mode: .allowlist, rules: Array(rules.prefix(512))).validate()
    }

    @Test func duplicatesCountOnce() throws {
        let policy = EgressPolicy(
            mode: .allowlist, rules: [try EgressRule("example.com"), try EgressRule("example.com")])
        #expect(policy.rules.count == 1)
    }

    @Test func blockedAndAllowlistFilterAndOpenDoesNot() {
        #expect(EgressPolicy.blocked.isFiltering)
        #expect(EgressPolicy(mode: .allowlist).isFiltering)
        #expect(!EgressPolicy.open.isFiltering)
    }
}

@Suite struct EgressEditTests {
    static let current = EgressPolicy(
        mode: .allowlist, rules: [try! EgressRule("example.com"), try! EgressRule("tcp host:22")])

    @Test func appliesModeAllowRemoveReplace() throws {
        #expect(EgressEdit.mode(.blocked).applied(to: Self.current).mode == .blocked)
        #expect(EgressEdit.allow([try EgressRule("x.example")]).applied(to: Self.current).rules.count == 3)
        #expect(EgressEdit.remove([try EgressRule("example.com")]).applied(to: Self.current).rules.count == 1)
        #expect(EgressEdit.replace(.open).applied(to: Self.current) == .open)
    }

    @Test func narrowsOnlyWhenStricter() throws {
        #expect(EgressEdit.mode(.allowlist).narrows(.open))
        #expect(!EgressEdit.mode(.allowlist).narrows(.blocked))
        #expect(EgressEdit.mode(.blocked).narrows(Self.current))
        #expect(EgressEdit.remove([try EgressRule("example.com")]).narrows(Self.current))
        #expect(!EgressEdit.allow([try EgressRule("x.example")]).narrows(Self.current))
        #expect(
            !EgressEdit.allow([try EgressRule("x.example")]).narrows(.blocked), "it would apply at the next allowlist")
        #expect(
            EgressEdit.replace(EgressPolicy(mode: .allowlist, rules: [try EgressRule("example.com")])).narrows(
                Self.current))
        #expect(!EgressEdit.replace(.open).narrows(Self.current))
        // Rules added while Open stays would apply once the person picks an allowlist.
        #expect(!EgressEdit.allow([try EgressRule("x.example")]).narrows(.open))
        #expect(!EgressEdit.replace(EgressPolicy(mode: .open, rules: [try EgressRule("x.example")])).narrows(.open))
    }
}

@Suite struct EgressRecordTests {
    @Test func encodesOneSnakeCaseLine() throws {
        var record = EgressRecord.connection(
            transport: "tcp", source: "192.168.65.2", address: "93.184.215.14", port: 443, name: "example.com",
            nameSource: .serverName, decision: .refused, reason: .nameMismatch, machine: VirtualMachineID(),
            at: Date(timeIntervalSince1970: 1_800_000_000.25))
        record.bytesOut = 10
        let line = try record.line()
        let text = String(decoding: line, as: UTF8.self)
        #expect(text.hasSuffix("}\n"))
        #expect(text.filter { $0 == "\n" }.count == 1)
        #expect(text.contains(#""name_source":"server_name""#))
        #expect(text.contains(#""reason":"name_mismatch""#))
        #expect(text.contains(#""bytes_out":10"#))
        #expect(text.contains(#""time":"2027-01-15T08:00:00.250Z""#))
    }

    @Test func capsGuestNamesAndHosts() {
        let long = String(repeating: "a", count: 400)
        let dns = EgressRecord.dns(long, type: "A", decision: .refused, reason: .noRule, machine: VirtualMachineID())
        #expect(dns.name?.utf8.count == 253)
        let request = EgressRecord.connection(
            transport: "tcp", source: "", address: "", port: 80, name: long, nameSource: .request, decision: .refused,
            reason: .nameMismatch, machine: VirtualMachineID())
        #expect(request.name?.utf8.count == 255)
    }

    @Test func decodesWhatItEncodes() throws {
        let record = EgressRecord.policy(
            EgressPolicy(mode: .allowlist, rules: [try EgressRule("example.com")]), path: .filtered,
            machine: VirtualMachineID(), at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(try EgressRecord.decode(line: try record.line().dropLast()) == record)
    }
}

@Suite struct EgressPathTests {
    static let allowlist = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("example.com")])

    @Test func engineRunsAreAlwaysFiltered() {
        for policy in [EgressPolicy.open, .blocked, Self.allowlist] {
            #expect(EgressPath.atStart(engine: .hypervisor, policy: policy) == .filtered)
        }
    }

    @Test func virtualizationRunsAreFilteredOnlyForAllowlistAndBlocked() {
        #expect(EgressPath.atStart(engine: .virtualization, policy: .open) == .direct)
        #expect(EgressPath.atStart(engine: .virtualization, policy: .blocked) == .filtered)
        #expect(EgressPath.atStart(engine: .virtualization, policy: Self.allowlist) == .filtered)
    }

    @Test func aSandboxPolicyIsFiltered() {
        #expect(EgressPath.atStart(engine: .virtualization, policy: EgressPolicy(mode: .allowlist)) == .filtered)
    }

    @Test func aRunKeepsItsPath() {
        #expect(EgressRunState.filtered.after(.open).state == .filtered)
        #expect(EgressRunState.direct.after(Self.allowlist).state.path == .direct)
    }

    @Test func decisionFivesTable() {
        let toBlocked = EgressRunState.direct.after(.blocked)
        #expect(toBlocked.link == .detach)
        #expect(toBlocked.applied == .detached)
        #expect(!toBlocked.applied.restartNeeded)
        let toAllowlist = EgressRunState.direct.after(Self.allowlist)
        #expect(toAllowlist.link == .detach)
        #expect(toAllowlist.applied.restartNeeded)
        let back = EgressRunState.detached.after(.open)
        #expect(back.link == .attach)
        #expect(back.state == .direct)
        let waits = EgressRunState.detached.after(Self.allowlist)
        #expect(waits.link == .none)
        #expect(waits.applied.restartNeeded)
        for policy in [EgressPolicy.open, .blocked, Self.allowlist] {
            #expect(EgressRunState.filtered.after(policy).link == .applyInFilter)
        }
        #expect(EgressRunState.filtered.after(.open).state == .filtered)
    }

    @Test func savedMemoryResumesOnItsPath() {
        #expect(
            SavedNetworkPath.direct.resume(under: .open)
                == SavedResume(
                    path: .direct, detachesBeforeResume: false, attachesAfter: false, state: .direct))
        let limited = SavedNetworkPath.direct.resume(under: Self.allowlist)
        #expect(limited.detachesBeforeResume && limited.restartNeeded && limited.path == .direct)
        let blocked = SavedNetworkPath.detached.resume(under: .blocked)
        #expect(blocked.detachesBeforeResume && !blocked.restartNeeded && blocked.state == .detached)
        let opened = SavedNetworkPath.detached.resume(under: .open)
        #expect(opened.detachesBeforeResume && opened.attachesAfter && opened.state == .direct)
        for policy in [EgressPolicy.open, .blocked, Self.allowlist] {
            let filtered = SavedNetworkPath.filtered.resume(under: policy)
            #expect(filtered.path == .filtered && !filtered.detachesBeforeResume && filtered.state == .filtered)
        }
    }
}

@Suite struct EgressSettingTests {
    static func spec() -> VirtualMachineSpec {
        VirtualMachineSpec(
            name: "dev", cpuCount: 2, memorySize: 2 << 30,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/k"), commandLine: "")))
    }

    @Test func egressIsLive() {
        #expect(MachineSettingChange.egress(.mode(.blocked)).timing == .live)
    }

    @Test func egressAppliesToConfigurationAndSpec() throws {
        var spec = Self.spec()
        let change = MachineSettingChange.egress(.allow([try EgressRule("example.com")]))
        change.apply(to: &spec)
        #expect(spec.egress?.rules.count == 1)
        MachineSettingChange.egress(.replace(.open)).apply(to: &spec)
        #expect(spec.egress == nil)
        #expect(change.description == "egress allows example.com")
    }

    @Test func aSpecFileWithoutEgressIsOpen() throws {
        let data = try JSONEncoder().encode(Self.spec())
        let decoded = try JSONDecoder().decode(VirtualMachineSpec.self, from: data)
        #expect(decoded.egressPolicy == .open)
        #expect(decoded.egressPathAtStart == .direct)
    }

    @Test func refusesMoreThan512Rules() throws {
        let rules = try (0..<513).map { try EgressRule("n\($0).example.com") }
        #expect(throws: EgressRuleError.self) {
            try MachineSettingChange.egress(.allow(rules)).validate(for: Self.spec())
        }
    }

    @Test func suspensionAndSnapshotRecordTheirNetworkPath() throws {
        let suspension = Suspension(
            savedAt: .now, hostBuild: nil, bytes: 1, flushed: true, networkPath: .detached)
        #expect(try Suspension.decode(suspension.encoded()).networkPath == .detached)
        let snapshot = SnapshotRecord(
            name: "s", includesMemory: true,
            hardware: MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil),
            networkPath: .filtered)
        #expect(try SnapshotRecord.decode(snapshot.encoded()).networkPath == .filtered)
    }

    // No record is read as direct for want of its path.
    @Test func aRecordOfMemoryWithoutItsNetworkPathDoesNotDecode() throws {
        let suspension = Suspension(savedAt: .now, hostBuild: nil, bytes: 1, flushed: true, networkPath: .direct)
        #expect(throws: DecodingError.self) {
            try Suspension.decode(Self.removing("networkPath", from: suspension.encoded()))
        }
        let hardware = MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil)
        let memory = SnapshotRecord(name: "s", includesMemory: true, hardware: hardware, networkPath: .direct)
        #expect(throws: DecodingError.self) {
            try SnapshotRecord.decode(Self.removing("networkPath", from: memory.encoded()))
        }
        let disk = SnapshotRecord(name: "d", includesMemory: false, hardware: hardware)
        #expect(try SnapshotRecord.decode(disk.encoded()).networkPath == nil, "a disk saves no path")
    }

    static func removing(_ key: String, from data: Data) throws -> Data {
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object.removeValue(forKey: key) != nil)
        return try JSONSerialization.data(withJSONObject: object)
    }

    @Test func blockedAndDetachedWarnAndAnAllowlistDoesNot() {
        #expect(GuestNetwork.restricted(mode: .blocked).warns)
        #expect(GuestNetwork.detached.warns)
        #expect(!GuestNetwork.restricted(mode: .allowlist).warns)
    }
}

// Network Activity's Allow: the rule a refused record names, built from its values.
@Suite struct EgressAllowingRuleTests {
    static let machine = VirtualMachineID()

    @Test func aRefusedNameInDNSTakesTheNamesPorts() throws {
        let record = EgressRecord.dns(
            "api.example.com", type: "A", decision: .refused, reason: .noRule, machine: Self.machine)
        #expect(record.allowingRule == (try EgressRule("api.example.com")))
    }

    @Test func aNameOnTheWireKeepsItsTransportAndPort() throws {
        let record = EgressRecord.connection(
            transport: "tcp", source: "192.168.65.2", address: "93.184.215.14", port: 8443, name: "example.com",
            nameSource: .serverName, decision: .refused, reason: .noRule, machine: Self.machine)
        #expect(record.allowingRule == (try EgressRule("tcp example.com:8443")))
    }

    @Test func anAddressGoesAsARangeOfOneWithItsPort() throws {
        let udp = EgressRecord.connection(
            transport: "udp", source: "fd00::5", address: "2606:4700:4700::1111", port: 853, decision: .refused,
            reason: .noRule, machine: Self.machine)
        #expect(udp.allowingRule == (try EgressRule("udp [2606:4700:4700::1111]:853")))
        let allowed = EgressRecord.connection(
            transport: "tcp", source: "g", address: "1.1.1.1", port: 443, decision: .allowed, reason: .rule,
            machine: Self.machine)
        #expect(allowed.allowingRule == nil)
    }

    @Test func aRebindingAnswerOffersNoRule() {
        let record = EgressRecord.dns(
            "10.0.0.1.nip.io", type: "A", decision: .refused, reason: .rebinding, answers: ["10.0.0.1"],
            machine: Self.machine)
        #expect(record.allowingRule == nil)
    }
}
