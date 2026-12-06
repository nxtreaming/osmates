import Foundation
import Testing

@testable import OSMatesDomain

// ADR-0195: the keys an organization sets, read without trusting their type, and what each turns off or narrows.
@Suite struct ManagedPolicyTests {
    static func rules(_ texts: String...) throws -> [EgressRule] {
        try texts.map { try EgressRule($0) }
    }

    static let share = SharedFolder(name: "src", folder: URL(filePath: "/Users/ana/src"))

    static func spec(
        clipboard: ClipboardSharing? = .both, shares: [SharedFolder]? = [share], egress: EgressPolicy? = nil
    ) -> VirtualMachineSpec {
        VirtualMachineSpec(
            name: "dev", cpuCount: 2, memorySize: 2 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/tmp/vars"))), clipboard: clipboard, shares: shares,
            egress: egress)
    }

    static func values(_ pairs: [ManagedKey: ManagedValue]) -> [String: ManagedValue] {
        Dictionary(uniqueKeysWithValues: pairs.map { ($0.key.rawValue, $0.value) })
    }

    static let allowKeys = ManagedKey.allCases.filter { $0.kind == .boolean }

    // MARK: - Reading

    @Test func absentKeysChangeNothing() throws {
        let policy = ManagedPolicy(values: [:])
        var spec = Self.spec(egress: EgressPolicy(mode: .open, rules: try Self.rules("example.com")))
        let before = spec

        #expect(policy.isEmpty)
        #expect(policy.apply(to: &spec).isEmpty)
        #expect(spec == before)
        #expect(ManagedKey.allCases.allSatisfy(policy.allows))
        #expect(
            policy.apply(to: RemoteSettings(local: true, network: true, tailnet: true, cloudClients: true))
                == RemoteSettings(local: true, network: true, tailnet: true, cloudClients: true))
        #expect(policy.refusal(of: .clipboard(.both), current: .open) == nil)
        #expect(policy.refusal(of: .share(Self.share), current: .open) == nil)
        #expect(policy.refusal(of: .egress(.mode(.open)), current: .blocked) == nil)
        #expect(policy.refusal(of: RemoteSettingsChange(local: true, network: true, tailnet: true)) == nil)
        #expect(policy.egress(forNew: nil) == nil)
        #expect(policy.summary == nil)
        #expect(ManagedPolicy.startNote([]) == nil)
    }

    @Test func anUnknownKeyIsLeftAlone() {
        #expect(ManagedPolicy(values: ["AllowEverything": .boolean(false)]) == .unmanaged)
    }

    @Test(arguments: ManagedKey.allCases.filter { $0.kind == .boolean })
    func anAllowKeyTurnsItsPartOffOnlyWithFalse(_ key: ManagedKey) {
        #expect(!ManagedPolicy(values: Self.values([key: .boolean(false)])).allows(key))
        #expect(ManagedPolicy(values: Self.values([key: .boolean(false)])).manages(key))
        let allowed = ManagedPolicy(values: Self.values([key: .boolean(true)]))
        #expect(allowed.allows(key))
        #expect(!allowed.manages(key))
        #expect(allowed.managedKeys == [key])
        #expect(
            Self.allowKeys.filter { $0 != key }.allSatisfy(
                ManagedPolicy(values: Self.values([key: .boolean(false)])).allows))
    }

    // A mistake in a profile closes what the organization meant to close.
    @Test(arguments: ManagedKey.allCases.filter { $0.kind == .boolean })
    func aValueOfTheWrongTypeReadsAsFalse(_ key: ManagedKey) {
        for value in [ManagedValue.integer(1), .other("number"), .string("YES"), .array([])] {
            let policy = ManagedPolicy(values: Self.values([key: value]))
            #expect(!policy.allows(key))
            #expect(policy.problems.map(\.key) == [key])
        }
    }

    @Test func requiredEgressTakesAllowlistOrBlockedAndReadsAnythingElseAsBlocked() {
        #expect(
            ManagedPolicy(values: Self.values([.requiredEgress: .string("allowlist")])).requiredEgress == .allowlist)
        #expect(ManagedPolicy(values: Self.values([.requiredEgress: .string("Blocked")])).requiredEgress == .blocked)
        for value in [ManagedValue.string("open"), .string("none"), .boolean(true)] {
            let policy = ManagedPolicy(values: Self.values([.requiredEgress: value]))
            #expect(policy.requiredEgress == .blocked)
            #expect(policy.problems.map(\.key) == [.requiredEgress])
        }
    }

    // OrganizationTeam opens nothing, so a broken value asks no team rather than reading as the narrowest (ADR-0239).
    @Test func organizationTeamTakesATeamsIDAndReadsAnythingElseAsNotSet() {
        let team = "team_01jbvh7pn9e3sv4bzq4rqk4kzh"
        let set = ManagedPolicy(values: Self.values([.organizationTeam: .string(team)]))
        #expect(set.organizationTeam == AccountTeamID(team))
        #expect(set.problems.isEmpty)
        #expect(set.managedKeys == [.organizationTeam] && set.manages(.organizationTeam))
        #expect(set.entries == [ManagedEntry(key: .organizationTeam, team: team)])
        #expect(set.summary == nil)
        for value in [ManagedValue.string("Acme"), .string(team.uppercased()), .boolean(true), .integer(7)] {
            let policy = ManagedPolicy(values: Self.values([.organizationTeam: value]))
            #expect(policy.organizationTeam == nil)
            #expect(policy.problems.map(\.key) == [.organizationTeam])
            #expect(policy.isEmpty)
        }
    }

    @Test func egressRulesKeepOnlyTheRulesThatParse() throws {
        let policy = ManagedPolicy(
            values: Self.values([
                .egressRules: .array([
                    .string("example.com"), .string("not a rule!"), .boolean(true), .string("example.com"),
                ])
            ]))
        #expect(policy.egressRules == (try Self.rules("example.com")))
        #expect(policy.problems.count == 2)
        let wrong = ManagedPolicy(values: Self.values([.egressRules: .string("example.com")]))
        #expect(wrong.egressRules == [])
        #expect(wrong.egressRequirement == .allowlist)
    }

    @Test func propertyListValuesKeepTheirTypes() {
        #expect(ManagedValue(propertyList: NSNumber(value: false)) == .boolean(false))
        #expect(ManagedValue(propertyList: true as Any) == .boolean(true))
        #expect(ManagedValue(propertyList: NSNumber(value: 0)) == .integer(0))
        #expect(ManagedValue(propertyList: NSNumber(value: 1.5)) == .other("number"))
        #expect(ManagedValue(propertyList: "blocked") == .string("blocked"))
        #expect(ManagedValue(propertyList: ["a", 1] as [Any]) == .array([.string("a"), .integer(1)]))
        #expect(ManagedValue(propertyList: Date()) == .other("date"))
        #expect(ManagedValue(propertyList: ["a": 1]) == .other("dictionary"))
    }

    // MARK: - Each key's effect and refusal

    @Test func sharesOffTakesTheRunsSharesAndRefusesAddingOne() {
        let policy = ManagedPolicy(shares: false)
        var spec = Self.spec()

        #expect(policy.apply(to: &spec) == [.allowShares])
        #expect(spec.shares == nil)
        #expect(spec.clipboard == .both)
        #expect(policy.refusal(of: .share(Self.share), current: .open) == .allowShares)
        #expect(policy.refusal(of: .shareReadOnly(name: "src", readOnly: false), current: .open) == .allowShares)
        #expect(policy.refusal(of: .shareReadOnly(name: "src", readOnly: true), current: .open) == nil)
        #expect(policy.refusal(of: .unshare(name: "src"), current: .open) == nil)
        #expect(policy.refusal(of: CloneRequest(source: "dev", name: "c", shares: [Self.share])) == .allowShares)
        #expect(policy.refusal(of: CloneRequest(source: "dev", name: "c", shares: [])) == nil)
        let xcode = MachineRequest(name: "x", image: "macos-xcode", cpuCount: 4, memorySize: 8 << 30, diskSize: 1 << 36)
        #expect(policy.refusal(of: xcode, sharesXcode: true) == .allowShares)
        #expect(policy.refusal(of: xcode, sharesXcode: false) == nil)
    }

    @Test func clipboardOffTurnsTheRunsClipboardOffAndRefusesTurningItOn() {
        let policy = ManagedPolicy(clipboard: false)
        var spec = Self.spec()

        #expect(policy.apply(to: &spec) == [.allowClipboard])
        #expect(spec.clipboard == .off)
        #expect(spec.shares == [Self.share])
        for sharing in [ClipboardSharing.both, .toGuest, .toMac] {
            #expect(policy.refusal(of: .clipboard(sharing), current: .open) == .allowClipboard)
            #expect(policy.refusal(of: CloneRequest(source: "dev", name: "c", clipboard: sharing)) == .allowClipboard)
            let request = MachineRequest(
                name: "n", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, clipboard: sharing)
            #expect(policy.refusal(of: request, sharesXcode: false) == .allowClipboard)
        }
        #expect(policy.refusal(of: .clipboard(.off), current: .open) == nil)
        let standard = MachineRequest(
            name: "n", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        #expect(policy.refusal(of: standard, sharesXcode: false) == nil)
    }

    @Test func dragAndDropOffChangesNoSpecAndShowsAsManaged() {
        let policy = ManagedPolicy(dragAndDrop: false)
        var spec = Self.spec()

        #expect(policy.apply(to: &spec).isEmpty)
        #expect(!policy.allows(.allowDragAndDrop))
        #expect(policy.summary?.contains("AllowDragAndDrop") == true)
    }

    @Test func eachRemotePartGoesOffWithItsKeyAndTurningItOnIsRefused() {
        let on = RemoteSettings(local: true, network: true, tailnet: true, cloudClients: true)
        #expect(
            ManagedPolicy(remoteLocal: false).apply(to: on)
                == RemoteSettings(local: false, network: true, tailnet: true, cloudClients: true))
        #expect(
            ManagedPolicy(remoteNetwork: false).apply(to: on)
                == RemoteSettings(local: true, network: false, tailnet: true, cloudClients: true))
        #expect(
            ManagedPolicy(remoteCloudClients: false).apply(to: on)
                == RemoteSettings(local: true, network: true, tailnet: true, cloudClients: false))
        // Cloud clients sign in on the tailnet page, so they go with it.
        #expect(
            ManagedPolicy(remoteTailnet: false).apply(to: on)
                == RemoteSettings(local: true, network: true, tailnet: false, cloudClients: false))

        #expect(ManagedPolicy(remoteLocal: false).refusal(of: RemoteSettingsChange(local: true)) == .allowRemoteLocal)
        #expect(
            ManagedPolicy(remoteNetwork: false).refusal(of: RemoteSettingsChange(network: true)) == .allowRemoteNetwork)
        #expect(
            ManagedPolicy(remoteTailnet: false).refusal(of: RemoteSettingsChange(tailnet: true)) == .allowRemoteTailnet)
        #expect(
            ManagedPolicy(remoteCloudClients: false).refusal(of: RemoteSettingsChange(cloudClients: true))
                == .allowRemoteCloudClients)
        // Turning off is never refused.
        let closed = ManagedPolicy(
            remoteLocal: false, remoteNetwork: false, remoteTailnet: false, remoteCloudClients: false)
        #expect(closed.refusal(of: RemoteSettingsChange(local: false, network: false, tailnet: false)) == nil)
    }

    @Test func requiredAllowlistNarrowsOpenAndRefusesWideningPastIt() throws {
        let policy = ManagedPolicy(requiredEgress: .allowlist)
        let kept = try Self.rules("example.com")
        var spec = Self.spec(egress: EgressPolicy(mode: .open, rules: kept))

        #expect(policy.apply(to: &spec) == [.requiredEgress])
        #expect(spec.egress == EgressPolicy(mode: .allowlist, rules: kept))
        #expect(policy.narrowed(.blocked) == .blocked)
        #expect(policy.refusal(of: .open) == .requiredEgress)
        #expect(policy.refusal(of: EgressPolicy(mode: .allowlist, rules: try Self.rules("0.0.0.0/0"))) == nil)
        #expect(policy.refusal(of: .egress(.mode(.open)), current: .blocked) == .requiredEgress)
        #expect(policy.refusal(of: .egress(.mode(.allowlist)), current: .blocked) == nil)
        // Narrowing a machine that was open before the profile is never refused.
        #expect(policy.refusal(of: .egress(.mode(.blocked)), current: .open) == nil)
        #expect(policy.egress(forNew: nil) == EgressPolicy(mode: .allowlist))
        #expect(policy.egress(forNew: .blocked) == .blocked)
        let request = MachineRequest(
            name: "n", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, egress: .open)
        #expect(policy.refusal(of: request, sharesXcode: false) == .requiredEgress)
        #expect(policy.refusal(of: CloneRequest(source: "dev", name: "c", egress: .open)) == .requiredEgress)
    }

    // A machine made open before the profile: an edit that leaves it open is no narrowing, so it names the key, and one
    // that narrows is taken, also when the result is still wider than the key.
    @Test func anEditThatLeavesAMachineOutsideTheKeysAsItWasIsRefused() throws {
        let policy = ManagedPolicy(requiredEgress: .allowlist)
        let kept = try Self.rules("example.com", "github.com")
        let open = EgressPolicy(mode: .open, rules: kept)

        #expect(policy.refusal(of: .egress(.mode(.open)), current: open) == .requiredEgress)
        #expect(policy.refusal(of: .egress(.mode(.open)), current: .open) == .requiredEgress)
        #expect(policy.refusal(of: .egress(.replace(open)), current: open) == .requiredEgress)
        #expect(
            policy.refusal(of: .egress(.replace(EgressPolicy(mode: .open, rules: kept.reversed()))), current: open)
                == .requiredEgress)
        #expect(policy.refusal(of: .egress(.allow([kept[0]])), current: open) == .requiredEgress)
        #expect(policy.refusal(of: .egress(.mode(.allowlist)), current: open) == nil)
        #expect(policy.refusal(of: .egress(.mode(.blocked)), current: open) == nil)
        #expect(policy.refusal(of: .egress(.remove([kept[1]])), current: open) == nil, "narrower, still open")
        let allowlist = EgressPolicy(mode: .allowlist, rules: kept)
        #expect(policy.refusal(of: .egress(.mode(.allowlist)), current: allowlist) == nil, "inside the key")
        #expect(policy.refusal(of: .egress(.replace(allowlist)), current: allowlist) == nil)
    }

    @Test func anAllowlistWiderThanEgressRulesTakesOnlyANarrowing() throws {
        let policy = ManagedPolicy(egressRules: try Self.rules("example.com"))
        let wide = EgressPolicy(mode: .allowlist, rules: try Self.rules("example.com", "0.0.0.0/0", "github.com"))

        #expect(policy.refusal(of: .egress(.mode(.allowlist)), current: wide) == .egressRules)
        #expect(policy.refusal(of: .egress(.allow(try Self.rules("github.com"))), current: wide) == .egressRules)
        #expect(policy.refusal(of: .egress(.remove(try Self.rules("github.com"))), current: wide) == nil)
        #expect(policy.refusal(of: .egress(.remove(try Self.rules("0.0.0.0/0", "github.com"))), current: wide) == nil)
    }

    @Test func requiredBlockedBlocksEveryWiderRun() throws {
        let policy = ManagedPolicy(requiredEgress: .blocked)
        for mode in [EgressMode.open, .allowlist] {
            var spec = Self.spec(egress: EgressPolicy(mode: mode, rules: try Self.rules("example.com")))
            #expect(policy.apply(to: &spec) == [.requiredEgress])
            #expect(spec.egressPolicy.mode == .blocked)
            #expect(policy.refusal(of: .egress(.mode(mode)), current: .blocked) == .requiredEgress)
        }
        #expect(policy.egress(forNew: nil) == .blocked)
    }

    @Test func egressRulesKeepAnAllowlistToTheirRules() throws {
        let allowed = try Self.rules("example.com", "preset:packages")
        let policy = ManagedPolicy(egressRules: allowed)
        var open = Self.spec(egress: .open)
        var wide = Self.spec(egress: EgressPolicy(mode: .allowlist, rules: try Self.rules("example.com", "0.0.0.0/0")))

        #expect(policy.egressRequirement == .allowlist)
        #expect(policy.apply(to: &open) == [.egressRules])
        #expect(open.egress == EgressPolicy(mode: .allowlist, rules: allowed))
        #expect(policy.apply(to: &wide) == [.egressRules])
        #expect(wide.egress == EgressPolicy(mode: .allowlist, rules: try Self.rules("example.com")))
        #expect(
            policy.refusal(of: .egress(.allow(try Self.rules("github.com"))), current: wide.egressPolicy)
                == .egressRules)
        #expect(
            policy.refusal(of: .egress(.allow(try Self.rules("preset:packages"))), current: wide.egressPolicy) == nil)
        #expect(policy.egress(forNew: nil) == EgressPolicy(mode: .allowlist, rules: allowed))
    }

    @Test func managedBeatsThePersonsSettingsEachTimeAndKeepsNothingElse() throws {
        let policy = ManagedPolicy(shares: false, clipboard: false, requiredEgress: .blocked)
        var spec = Self.spec(egress: .open)
        let keys = policy.apply(to: &spec)

        #expect(keys == [.allowShares, .allowClipboard, .requiredEgress])
        #expect(spec.shares == nil && spec.clipboard == .off && spec.egressPolicy.mode == .blocked)
        #expect(policy.apply(to: &spec).isEmpty)
        #expect(
            ManagedPolicy.startNote(keys)
                == "Your organization's policy gives this run no shared folders (AllowShares), no clipboard "
                + "(AllowClipboard) and narrower network access (RequiredEgress).")
    }

    // MARK: - Words

    @Test func refusalsNameTheirKey() throws {
        for key in ManagedKey.allCases {
            #expect(
                ManagedRefusal(key, of: ManagedPolicy(requiredEgress: .allowlist)).description.contains(key.rawValue))
        }
        #expect(
            ManagedRefusal(.allowShares).description
                == "Your organization turned shared folders off on this Mac (managed key AllowShares).")
        #expect(
            ManagedRefusal(.requiredEgress, requiredEgress: .blocked).description
                == "Your organization requires each machine's network access to be Blocked (managed key RequiredEgress)."
        )
        let many = (1...12).map { "host\($0).example.com" }
        let refusal = ManagedRefusal(.egressRules, egressRules: try many.map { try EgressRule($0) })
        #expect(refusal.description.contains("host10.example.com and 2 more"))
    }

    @Test func theSummaryNamesEachKeyOnce() {
        let policy = ManagedPolicy(
            clipboard: false, remoteLocal: true, requiredEgress: .allowlist, egressRules: [])
        #expect(
            policy.summary
                == "This Mac's organization manages OSMates: the clipboard between machines and this Mac off "
                + "(AllowClipboard) and network access Allowed Destinations Only or narrower (RequiredEgress).")
        #expect(policy.entries.map(\.key) == [.allowClipboard, .allowRemoteLocal, .requiredEgress, .egressRules])
        #expect(policy.entries.first?.allowed == false)
        #expect(policy.entries.last?.rules == [])
    }

    @Test func theReportNamesTheDomain() {
        let report = ManagedPolicyReport(ManagedPolicy(shares: false))
        #expect(report.domain == "com.osmates.OSMates")
        #expect(report.managed == [ManagedEntry(key: .allowShares, allowed: false)])
    }
}
