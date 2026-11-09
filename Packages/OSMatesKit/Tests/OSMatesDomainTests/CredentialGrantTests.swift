import Foundation
import OSMatesDomain
import Testing

// A grant's placeholder, its end and its place in a machine's configuration (ADR-0160).
@Suite struct CredentialGrantTests {
    static let start = Date(timeIntervalSince1970: 1_790_000_000)
    static let credential = CredentialID()

    @Test func placeholdersAreOsmAnd32Base32CharactersAndDifferEachTime() {
        var seen: Set<String> = []
        for _ in 0..<10_000 {
            let placeholder = CredentialPlaceholder.make()
            #expect(placeholder.utf8.count == 36 && placeholder.hasPrefix("osm_"))
            #expect(CredentialPlaceholder.isValid(placeholder))
            seen.insert(placeholder)
        }
        #expect(seen.count == 10_000)
    }

    // 160 bits make 32 characters exactly: all zeros and all ones fill each end of the alphabet.
    @Test func placeholdersSpellTheirBitsFiveAtATime() {
        var zeros = Fixed(byte: 0x00)
        var ones = Fixed(byte: 0xFF)
        #expect(CredentialPlaceholder.make(using: &zeros) == "osm_" + String(repeating: "a", count: 32))
        #expect(CredentialPlaceholder.make(using: &ones) == "osm_" + String(repeating: "7", count: 32))
    }

    @Test(arguments: [
        "", "osm_", "osm_" + String(repeating: "a", count: 31), "osm_" + String(repeating: "a", count: 33),
        "OSM_" + String(repeating: "a", count: 32), "osm_" + String(repeating: "A", count: 32),
        "osm_" + String(repeating: "1", count: 32), "ghp_" + String(repeating: "a", count: 32),
    ])
    func refusesWhatIsNoPlaceholder(_ text: String) {
        #expect(!CredentialPlaceholder.isValid(text))
    }

    @Test func aGrantLastsOneMinuteToThirtyDaysUntilStopOrAlways() throws {
        #expect(try CredentialLifetime.standard.expiry(from: Self.start) == .at(Self.start.addingTimeInterval(86_400)))
        #expect(
            try CredentialLifetime.duration(seconds: 60).expiry(from: Self.start)
                == .at(Self.start.addingTimeInterval(60)))
        #expect(
            try CredentialLifetime.duration(seconds: 30 * 86_400).expiry(from: Self.start)
                == .at(Self.start.addingTimeInterval(30 * 86_400)))
        for seconds in [59, 30 * 86_400 + 1, 0, -60] {
            #expect(throws: CredentialError.self) {
                try CredentialLifetime.duration(seconds: seconds).expiry(from: Self.start)
            }
        }
        #expect(try CredentialLifetime.untilStop.expiry(from: Self.start) == .machineStop)
        #expect(try CredentialLifetime.always.expiry(from: Self.start) == .never)
    }

    @Test func aGrantIsActiveUntilItsEndAndNotAfterItEnded() {
        let end = Self.start.addingTimeInterval(3600)
        let grant = CredentialGrant(credential: Self.credential, grantedAt: Self.start, expiry: .at(end))
        #expect(grant.isActive(at: Self.start))
        #expect(grant.isActive(at: end.addingTimeInterval(-1)))
        #expect(!grant.isActive(at: end))
        #expect(!grant.isActive(at: end.addingTimeInterval(1)))
        for expiry in [CredentialExpiry.machineStop, .never] {
            var open = CredentialGrant(credential: Self.credential, grantedAt: Self.start, expiry: expiry)
            #expect(open.isActive(at: Self.start.addingTimeInterval(400 * 86_400)))
            open.ended = CredentialGrantEnd(at: Self.start, reason: .machineStopped)
            #expect(!open.isActive(at: Self.start))
        }
    }

    @Test func aGrantChecksItsPlaceholderAndItsEnd() throws {
        try CredentialGrant(credential: Self.credential, grantedAt: Self.start, expiry: .never).validate()
        #expect(throws: CredentialError.invalidPlaceholder("osm_x")) {
            try CredentialGrant(credential: Self.credential, placeholder: "osm_x", expiry: .never).validate()
        }
        for end in [Self.start, Self.start.addingTimeInterval(-1), Self.start.addingTimeInterval(30 * 86_400 + 1)] {
            #expect(throws: CredentialError.self) {
                try CredentialGrant(credential: Self.credential, grantedAt: Self.start, expiry: .at(end)).validate()
            }
        }
    }

    @Test func grantingAgainRenewsItsEndAndKeepsItsPlaceholderInItsPlace() {
        let other = CredentialGrant(credential: CredentialID(), grantedAt: Self.start, expiry: .never)
        var first = CredentialGrant(
            credential: Self.credential, grantedAt: Self.start, expiry: .at(Self.start.addingTimeInterval(60)))
        first.ended = CredentialGrantEnd(at: Self.start.addingTimeInterval(60), reason: .expired)
        let later = Self.start.addingTimeInterval(120)
        let again = CredentialGrant(credential: Self.credential, grantedAt: later, expiry: .never, includesClones: true)
        let grants = MachineSettingChange.grantCredential(again).applied(to: [first, other])
        #expect(grants.count == 2 && grants[1] == other)
        #expect(grants[0].placeholder == first.placeholder && grants[0].placeholder != again.placeholder)
        #expect(grants[0].expiry == .never && grants[0].grantedAt == later && grants[0].includesClones)
        #expect(grants[0].ended == nil && grants[0].isActive(at: later))
    }

    @Test func aRevokeRemovesAndAnEndKeepsTheGrantWithWhy() {
        let grant = CredentialGrant(credential: Self.credential, grantedAt: Self.start, expiry: .machineStop)
        #expect(MachineSettingChange.revokeCredential(Self.credential).applied(to: [grant]).isEmpty)
        let stopped = CredentialGrantEnd(at: Self.start.addingTimeInterval(10), reason: .machineStopped)
        let ended = MachineSettingChange.endCredential(Self.credential, stopped).applied(to: [grant])
        #expect(ended.first?.ended == stopped && ended.first?.placeholder == grant.placeholder)
        let later = CredentialGrantEnd(at: Self.start.addingTimeInterval(20), reason: .expired)
        #expect(MachineSettingChange.endCredential(Self.credential, later).applied(to: ended) == ended)
    }

    // Grants are configuration: osmatesd records them at any time, and the worker never takes one.
    @Test func grantChangesApplyToTheConfigurationAndLeaveTheSpecAsItIs() throws {
        var configuration = Self.machine()
        let grant = CredentialGrant(credential: Self.credential, grantedAt: Self.start, expiry: .never)
        let changes: [MachineSettingChange] = [
            .grantCredential(grant),
            .endCredential(Self.credential, CredentialGrantEnd(at: Self.start, reason: .expired)),
            .revokeCredential(Self.credential),
        ]
        let bundle = MachineBundle(library: URL(filePath: "/"), id: configuration.id)
        for change in changes {
            #expect(change.timing == .anyTime && change.credential == Self.credential)
            var spec = configuration.spec(in: bundle)
            let before = spec
            change.apply(to: &spec)
            #expect(spec == before)
            try change.validate(for: spec)
        }
        changes[0].apply(to: &configuration)
        #expect(configuration.credentials == [grant])
        changes[1].apply(to: &configuration)
        #expect(configuration.credentials?.first?.ended?.reason == .expired)
        changes[2].apply(to: &configuration)
        #expect(configuration.credentials == nil, "config.json carries no empty list")
        #expect(MachineSettingChange.clipboard(.off).credential == nil)
        #expect(throws: CredentialError.self) {
            try MachineSettingChange.grantCredential(
                CredentialGrant(credential: Self.credential, placeholder: "x", expiry: .never)
            ).validate(for: configuration.spec(in: bundle))
        }
    }

    @Test func aConfigurationKeepsItsGrantsThroughConfigJSON() throws {
        var configuration = Self.machine()
        configuration.credentials = [
            CredentialGrant(
                credential: Self.credential, grantedAt: Self.start, expiry: .at(Self.start.addingTimeInterval(60)),
                includesClones: true, ended: CredentialGrantEnd(at: Self.start.addingTimeInterval(60), reason: .expired)
            ),
            CredentialGrant(credential: CredentialID(), grantedAt: Self.start, expiry: .machineStop),
            CredentialGrant(credential: CredentialID(), grantedAt: Self.start, expiry: .never),
        ]
        try configuration.validate()
        #expect(try MachineConfiguration.decode(configuration.encoded()) == configuration)
        #expect(try MachineConfiguration.decode(Self.machine().encoded()).credentials == nil)
    }

    @Test func aConfigurationHoldsOneGrantOfACredentialAndEachPlaceholderOnce() throws {
        var configuration = Self.machine()
        let grant = CredentialGrant(credential: Self.credential, grantedAt: Self.start, expiry: .never)
        configuration.credentials = [
            grant, CredentialGrant(credential: Self.credential, grantedAt: Self.start, expiry: .never),
        ]
        #expect(throws: CredentialError.repeatedGrant(Self.credential.description)) { try configuration.validate() }
        let copy = CredentialGrant(credential: CredentialID(), placeholder: grant.placeholder, expiry: .never)
        configuration.credentials = [grant, copy]
        #expect(throws: CredentialError.repeatedGrant(copy.credential.description)) { try configuration.validate() }
    }

    @Test func eventsNameTheCredentialAndReachTheTrail() {
        let granted = VirtualMachineEvent.Kind.credential(CredentialEvent(credential: "gh", change: .granted))
        #expect(granted.description == "credential gh granted")
        #expect(granted.audited?.op == "credential")
        #expect(granted.audited?.detail == ["credential": "gh", "change": "granted"])
        let expired = VirtualMachineEvent.Kind.credential(
            CredentialEvent(credential: "gh", change: .ended, reason: .expired))
        #expect(expired.description == "credential gh's grant expired")
        #expect(expired.audited?.detail["reason"] == "expired")
        let stopped = CredentialEvent(credential: "gh", change: .ended, reason: .machineStopped)
        #expect(stopped.description == "credential gh's grant ended as the machine stopped")
        #expect(!granted.concernsRecordings)
    }

    static func machine() -> MachineConfiguration {
        MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: .randomLocallyAdministered()), account: GuestAccount(user: "dat"),
            createdAt: start)
    }

    // Every draw the same byte.
    struct Fixed: RandomNumberGenerator {
        var byte: UInt8

        mutating func next() -> UInt64 {
            UInt64(byte) * 0x0101_0101_0101_0101
        }
    }
}
