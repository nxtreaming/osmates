import Foundation
import OSMatesDomain
import Testing

// The person's tokens and the ids of remote sessions (ADR-0150 points 7 and 8).
struct RemoteTests {
    struct Counting: RandomNumberGenerator {
        var value: UInt64 = 0

        mutating func next() -> UInt64 {
            value &+= 0x9E37_79B9_7F4A_7C15
            return value
        }
    }

    @Test func secretsAreOsmAnd52Base32CharactersOf256Bits() throws {
        var generator = Counting()
        let secret = RemoteTokenSecret.make(using: &generator)
        #expect(secret.text.hasPrefix("osm_") && secret.text.count == 56)
        #expect(secret.text.dropFirst(4).allSatisfy { "abcdefghijklmnopqrstuvwxyz234567".contains($0) })
        #expect(RemoteTokenSecret(secret.text) == secret)
        // The last character carries one bit, so it is one of two.
        #expect(["a", "q"].contains(secret.text.last))
        #expect(secret.description == "osm_…", "a description never carries the secret")

        let zeros = RemoteTokenSecret.make(using: &generator)
        #expect(zeros != secret)
        for refused in [
            "osm_", "osm_" + String(repeating: "a", count: 51), "OSM_" + String(repeating: "a", count: 52),
            "osm_" + String(repeating: "A", count: 52), "osm_" + String(repeating: "1", count: 52),
        ] {
            #expect(RemoteTokenSecret(refused) == nil, "\(refused)")
        }
    }

    @Test func onlyTheDigestIsKeptAndItMatchesItsSecretAlone() throws {
        let secret = RemoteTokenSecret.make()
        let other = RemoteTokenSecret.make()
        #expect(secret.digest.hex.count == 64 && RemoteTokenDigest(hex: secret.digest.hex) == secret.digest)
        #expect(secret.digest.matches(RemoteTokenDigest(of: secret.text)))
        #expect(!secret.digest.matches(other.digest))
        #expect(RemoteTokenDigest(hex: String(repeating: "G", count: 64)) == nil)

        let token = RemoteToken(name: "ci", profile: .operator, createdAt: Date(timeIntervalSince1970: 100.7))
        let book = RemoteTokenBook(tokens: [RemoteTokenRecord(token: token, digest: secret.digest)])
        let stored = String(decoding: try JSONEncoder().encode(book), as: UTF8.self)
        #expect(!stored.contains(secret.text) && stored.contains(secret.digest.hex))
        #expect(book.record(matching: secret.digest)?.token == token)
        #expect(book.record(matching: other.digest) == nil)
        #expect(book.index(of: "ci") == 0 && book.index(of: token.id.rawValue) == 0 && book.index(of: "cd") == nil)
        #expect(token.createdAt == Date(timeIntervalSince1970: 100))
    }

    @Test func aTokensClientIsThePersonsNameNeverTheClients() {
        let token = RemoteToken(name: "build\u{1B}[31m", profile: .readOnly, createdAt: .now)
        let client = token.client
        #expect(client.key == "remote:" + token.id.rawValue && client.kind == .remote)
        #expect(!client.name.contains("\u{1B}"))
        #expect(client.kind.durations == [.session, .day, .always] && client.kind.limit == nil)
        #expect(client.displayName.hasPrefix("token “"))
    }

    @Test func requestsAreCheckedBeforeAnythingIsMade() {
        let made = RemoteToken(name: "ci", profile: .operator, createdAt: .now)
        #expect(throws: Never.self) { try RemoteTokenRequest(name: "claude", days: 30).check(against: [made]) }
        #expect(throws: RemoteTokenProblem.nameTaken("ci")) {
            try RemoteTokenRequest(name: "ci").check(against: [made])
        }
        for name in ["", " ci", "ci ", "a\u{7}", String(repeating: "x", count: 65)] {
            #expect(throws: RemoteTokenProblem.badName, "\(name)") {
                try RemoteTokenRequest(name: name).check(against: [])
            }
        }
        for days in [0, 366, -1] {
            #expect(throws: RemoteTokenProblem.badDays(days)) {
                try RemoteTokenRequest(name: "n", days: days).check(against: [])
            }
        }
        let expiring = RemoteToken(
            name: "x", profile: .full, createdAt: .now, expiresAt: Date(timeIntervalSince1970: 1000))
        #expect(expiring.hasExpired(at: Date(timeIntervalSince1970: 1000)))
        #expect(!expiring.hasExpired(at: Date(timeIntervalSince1970: 999)))
        #expect(!made.hasExpired(at: .distantFuture))
    }

    @Test func agentSessionIDTrailFormsAndCodable() throws {
        let process = AgentSessionID.process(
            MachineOwner(processIdentifier: 4242, startedAt: Date(timeIntervalSince1970: 1_700_000_000.9)))
        #expect(process.description == "4242@1700000000")
        #expect(AgentSessionID("4242@1700000000") == process)
        let id = RemoteSessionID()
        let remote = AgentSessionID.remote(id)
        #expect(remote.description == "remote:" + id.rawValue && id.rawValue.count == 32)
        #expect(AgentSessionID(remote.description) == remote && remote.remote == id && remote.process == nil)

        for value in [process, remote] {
            let data = try JSONEncoder().encode([value])
            #expect(try JSONDecoder().decode([AgentSessionID].self, from: data) == [value])
        }
        for refused in [
            "", "4242", "@1", "-1@2", "4242@", "remote:", "remote:ABC", "remote:" + String(repeating: "g", count: 32),
            "4242@1@2", "99999999999@1",
        ] {
            #expect(AgentSessionID(refused) == nil, "\(refused)")
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([AgentSessionID].self, from: Data(#"["x"]"#.utf8))
        }
    }

    @Test func tokenIdsAreTokAnd12HexDigits() {
        let id = RemoteTokenID()
        #expect(id.rawValue.hasPrefix("tok-") && id.rawValue.count == 16 && RemoteTokenID(id.rawValue) == id)
        #expect(RemoteTokenID("tok-ABCDEF012345") == nil && RemoteTokenID("tok-12") == nil)
    }

    // ADR-0150 point 4: both loopback addresses, and the URL clients are given stays on 127.0.0.1.
    @Test func localListensOnLoopbackPort7330Alone() {
        #expect(LocalListener.url == "http://127.0.0.1:7330/mcp")
        #expect(LocalListener.host == "127.0.0.1" && LocalListener.ipv6Host == "::1")
        #expect(LocalListener.hosts == ["127.0.0.1:7330", "[::1]:7330", "localhost:7330"])
        #expect(LocalListener.origins == ["http://127.0.0.1:7330", "http://[::1]:7330", "http://localhost:7330"])
        #expect(!RemoteSettings().local && !RemoteSettings().servesAnything, "off until the person turns it on")
    }

    // ADR-0150 point 6.
    @Test func aChangeTurnsOnlyTheSwitchesItNames() throws {
        let both = RemoteSettings(local: true, network: true)
        #expect(RemoteSettingsChange(local: false).applied(to: both) == RemoteSettings(local: false, network: true))
        #expect(RemoteSettingsChange(network: false).applied(to: both) == RemoteSettings(local: true, network: false))
        #expect(RemoteSettingsChange().applied(to: both) == both)
        #expect(RemoteSettingsChange(local: true, network: true).applied(to: RemoteSettings()) == both)
        let encoded = try JSONEncoder().encode(RemoteSettingsChange(local: false))
        #expect(String(decoding: encoded, as: UTF8.self) == #"{"local":false}"#)
    }
}
