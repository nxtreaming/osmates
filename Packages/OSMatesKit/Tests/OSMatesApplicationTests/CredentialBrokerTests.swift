import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// The broker serves each running machine's grants through the proxy: values for active grants only, the hosts its
// policy allows, a new listener 7 days before a leaf ends, and each timed end reported once (ADR-0160).
@Suite(.timeLimit(.minutes(1))) final class CredentialBrokerTests: Sendable {
    static let value = Data("ghp_4f2a9c0e1b7d".utf8)
    static let api = CredentialUse(
        host: CredentialHost(name: "api.github.com"), place: .header(field: "Authorization", prefix: "Bearer "))
    static let web = CredentialUse(host: CredentialHost(name: "github.com"), place: .basic)
    static let gateway = IPAddress("192.168.64.1")!

    let keychain = FakeCredentialStore()
    let credentials: CredentialLibrary
    let proxy = FakeCredentialProxy()
    let waits = Mutex<[Duration]>([])

    init() {
        credentials = CredentialLibrary(store: keychain)
    }

    // A broker whose timers record their waits and never fire.
    func broker(now: @escaping @Sendable () -> Date = { .now }) -> CredentialBroker {
        CredentialBroker(
            proxy: proxy, credentials: credentials, now: now,
            sleep: { [self] duration in
                waits.withLock { $0.append(duration) }
                try await Task.sleep(for: .seconds(3600))
            })
    }

    func machine(_ grants: [CredentialGrant], egress: EgressPolicy = .open) -> MachineConfiguration {
        var configuration = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: .randomLocallyAdministered()), display: DisplaySpec(width: 1600, height: 900),
            account: GuestAccount(user: "dat"), egress: egress)
        configuration.credentials = grants.isEmpty ? nil : grants
        return configuration
    }

    func add(_ name: String = "gh", uses: [CredentialUse] = [api, web]) async throws -> CredentialDefinition {
        try await credentials.add(CredentialRequest(name: name, uses: uses), value: Self.value)
    }

    @Test func plansCarryTheValuesOfActiveGrantsOnly() async throws {
        let gh = try await add()
        let old = try await add(
            "old", uses: [CredentialUse(host: CredentialHost(name: "old.example.com"), place: .basic)])
        let ended = CredentialGrantEnd(at: .now.addingTimeInterval(-60), reason: .expired)
        let configuration = machine([
            CredentialGrant(credential: gh.id, expiry: .never),
            CredentialGrant(credential: old.id, expiry: .never, ended: ended),
        ])
        let routes = try #require(try await broker().serve(configuration, gateway: Self.gateway))
        let plan = try #require(proxy.plans.last)
        #expect(plan.entries.first { $0.credential == gh.id }?.value == Self.value)
        #expect(plan.entries.first { $0.credential == old.id }?.value == nil)
        #expect(plan.gateway == Self.gateway)
        #expect(routes.hosts.map(\.name) == ["api.github.com", "github.com", "old.example.com"])
        #expect(routes.authority == FakeCredentialProxy.authority.certificate)
        #expect(routes.revocationList == FakeCredentialProxy.authority.revocationList)
        #expect(keychain.valueReads == [gh.id])
    }

    @Test func servesNothingBeforeItsWorkerNamesAGateway() async throws {
        let gh = try await add()
        let broker = broker()
        #expect(try await broker.serve(machine([CredentialGrant(credential: gh.id, expiry: .never)])) == nil)
        #expect(proxy.plans.isEmpty)
    }

    @Test func leavesOutHostsThePolicyRefuses() async throws {
        let gh = try await add()
        let policy = EgressPolicy(mode: .allowlist, rules: [try EgressRule("github.com")])
        let routes = try await broker().serve(
            machine([CredentialGrant(credential: gh.id, expiry: .never)], egress: policy), gateway: Self.gateway)
        #expect(routes?.hosts == [CredentialHost(name: "github.com")])
        let blocked = try await broker().serve(
            machine([CredentialGrant(credential: gh.id, expiry: .never)], egress: .blocked), gateway: Self.gateway)
        #expect(blocked == nil)
    }

    @Test func aNewHostGivesANewPortAndTheLastGrantStopsTheListener() async throws {
        let gh = try await add()
        let other = try await add(
            "other", uses: [CredentialUse(host: CredentialHost(name: "x.example.com"), place: .basic)])
        let broker = broker()
        let one = machine([CredentialGrant(credential: gh.id, expiry: .never)])
        let first = try #require(try await broker.serve(one, gateway: Self.gateway))
        #expect(try await broker.serve(one)?.port == first.port)
        var two = one
        two.credentials?.append(CredentialGrant(credential: other.id, expiry: .never))
        let second = try #require(try await broker.serve(two))
        #expect(second.port != first.port)
        var none = two
        none.credentials = nil
        #expect(try await broker.serve(none) == nil)
        #expect(proxy.stops == [one.id])
    }

    @Test func admitsOnlyAHostTheMachinesListenerServes() async throws {
        let gh = try await add()
        let broker = broker()
        let configuration = machine([CredentialGrant(credential: gh.id, expiry: .never)])
        _ = try await broker.serve(configuration, gateway: Self.gateway)
        try await broker.admit(sourcePort: 50_000, host: Self.api.host, machine: configuration.id)
        await #expect(throws: ServiceError.self) {
            try await broker.admit(
                sourcePort: 50_001, host: CredentialHost(name: "evil.example.com"), machine: configuration.id)
        }
        await #expect(throws: ServiceError.self) {
            try await broker.admit(sourcePort: 50_002, host: Self.api.host, machine: VirtualMachineID())
        }
        #expect(proxy.admissions.map(\.sourcePort) == [50_000])
    }

    @Test func schedulesTheRenewalSevenDaysBeforeTheLeafEnds() async throws {
        let gh = try await add()
        _ = try await broker().serve(
            machine([CredentialGrant(credential: gh.id, expiry: .never)]), gateway: Self.gateway)
        for _ in 0..<100 where waits.withLock({ $0.isEmpty }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let wait = try #require(waits.withLock { $0.first })
        let expected = Duration.seconds(23 * 24 * 60 * 60)
        #expect(abs((wait - expected).timeInterval) < 60)
    }

    @Test func reportsATimedEndOnce() async throws {
        let gh = try await add()
        let granted = Date.now
        let grant = CredentialGrant(credential: gh.id, grantedAt: granted, expiry: .at(granted.addingTimeInterval(120)))
        let broker = broker(now: { granted.addingTimeInterval(600) })
        let notices = broker.notices
        let collected = Task {
            var all: [CredentialBroker.Notice] = []
            for await notice in notices { all.append(notice) }
            return all
        }
        let configuration = machine([grant])
        _ = try await broker.serve(configuration, gateway: Self.gateway)
        _ = try await broker.serve(configuration)
        try await Task.sleep(for: .milliseconds(200))
        collected.cancel()
        #expect(await collected.value == [.expired(configuration.id, gh.id)])
        #expect(proxy.plans.last?.entries.first?.value == nil)
    }

    @Test func aDueRenewalAsksTheSupervisorToServeAgain() async throws {
        let gh = try await add()
        let broker = CredentialBroker(proxy: proxy, credentials: credentials, sleep: { _ in })
        let configuration = machine([CredentialGrant(credential: gh.id, expiry: .never)])
        _ = try await broker.serve(configuration, gateway: Self.gateway)
        var notices = broker.notices.makeAsyncIterator()
        #expect(await notices.next() == .routes(configuration.id))
    }

    @Test func recordsReachTheNoticesByCredentialName() async throws {
        let gh = try await add()
        let broker = broker()
        await broker.start()
        let configuration = machine([CredentialGrant(credential: gh.id, expiry: .never)])
        _ = try await broker.serve(configuration, gateway: Self.gateway)
        proxy.send(
            CredentialExchange(
                machine: configuration.id, host: Self.api.host, method: "GET", path: "/user?token=x", status: 200,
                used: [gh.id], outcome: .forwarded))
        // Nothing of a request that used, carried or was refused nothing.
        proxy.send(
            CredentialExchange(
                machine: configuration.id, host: Self.api.host, method: "GET", path: "/", status: 200,
                outcome: .forwarded))
        var notices = broker.notices.makeAsyncIterator()
        guard case .records(let machine, let records) = await notices.next() else {
            Issue.record("no records")
            return
        }
        #expect(machine == configuration.id)
        #expect(records.map(\.type) == [.credential])
        #expect(records.first?.credentials == ["gh"])
        #expect(records.first?.target == "/user")
        #expect(records.first?.reason == .credential)
    }
}
