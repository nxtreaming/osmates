import Foundation
import OSMatesDomain
import Testing

// The account's values cross XPC and the command line's JSON whole, in ADR-0169's shapes.
@Suite struct AccountTests {
    static let day = Date(timeIntervalSince1970: 1_800_000_000)

    static func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    // A Mac's ID goes into the account service's path, so only a TypeID of its own prefix reads.
    @Test func aMacIDIsADevicesTypeID() throws {
        let id = try #require(AccountMacID("dev_01jbvh7pn9e3sv4bzq4rqk4kzh"))
        #expect(id.description == "dev_01jbvh7pn9e3sv4bzq4rqk4kzh")
        #expect(try Self.roundTrip(id) == id)
        for wrong in [
            "", "dev_", "acc_01jbvh7pn9e3sv4bzq4rqk4kzh", "dev_01jbvh7pn9e3sv4bzq4rqk4kz",
            "dev_01jbvh7pn9e3sv4bzq4rqk4kzhh", "dev_81jbvh7pn9e3sv4bzq4rqk4kzh", "dev_01JBVH7PN9E3SV4BZQ4RQK4KZH",
            "dev_01ibvh7pn9e3sv4bzq4rqk4kzh", "dev_01jbvh7pn9e3sv4bzq4rqk4kz/", "dev_01jbvh7pn9e3sv4bzq4rq%2Fkz",
        ] {
            #expect(AccountMacID(wrong) == nil, "\(wrong)")
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AccountMacID.self, from: Data(#""dev_../../account""#.utf8))
        }
    }

    // The trail names an account by the entitlement's subject, a TypeID of the account's own prefix.
    @Test func anAccountIDIsAnAccountsTypeID() throws {
        let id = try #require(AccountID("acct_01jbvh7pn9e3sv4bzq4rqk4kzh"))
        #expect(id.description == "acct_01jbvh7pn9e3sv4bzq4rqk4kzh")
        #expect(try Self.roundTrip(id) == id)
        for wrong in [
            "", "acct_", "dev_01jbvh7pn9e3sv4bzq4rqk4kzh", "acc_01jbvh7pn9e3sv4bzq4rqk4kzh",
            "acct_81jbvh7pn9e3sv4bzq4rqk4kzh", "acct_01jbvh7pn9e3sv4bzq4rqk4kz/",
        ] {
            #expect(AccountID(wrong) == nil, "\(wrong)")
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AccountID.self, from: Data(#""acct_x""#.utf8))
        }
        #expect(
            try Self.json(AccountStatus(availability: .signedIn, accountID: id))
                == #"{"accountID":"acct_01jbvh7pn9e3sv4bzq4rqk4kzh","availability":"signedIn","teams":[]}"#)
    }

    @Test func aStatusLeavesOutWhatItDoesNotKnow() throws {
        #expect(try Self.json(AccountStatus.notInThisBuild) == #"{"availability":"notInThisBuild","teams":[]}"#)
        let mac = AccountMac(
            id: try #require(AccountMacID("dev_01jbvh7pn9e3sv4bzq4rqk4kzh")), name: "Build Mac", lastSeen: Self.day,
            isThisMac: true)
        let status = AccountStatus(
            availability: .signedIn, email: "ada@example.com", teams: ["Acme"], thisMac: mac, macsInUse: 1,
            macLimit: 3, machineID: String(repeating: "ab", count: 32), lastConfirmed: Self.day,
            manageURL: URL(string: "https://account.tablepro.app"), problem: .unreachable(since: Self.day))
        #expect(try Self.roundTrip(status) == status)
        #expect(try Self.json(status).contains(#""problem":{"unreachable":{"since":"2027-01-15T08:00:00Z"}}"#))
        #expect(try Self.json(mac).contains(#""isThisMac":true"#))
    }

    // Words name the account's page by its host, with a port only when the page has one.
    @Test func theManageHostIsThePagesHost() {
        let status = { (page: String?) in
            AccountStatus(availability: .signedIn, manageURL: page.flatMap { URL(string: $0) }).manageHost
        }
        #expect(status("https://account.tablepro.app") == "account.tablepro.app")
        #expect(status("https://account.tablepro.app/") == "account.tablepro.app")
        #expect(status("http://account.localhost:8080") == "account.localhost:8080")
        #expect(status(nil) == nil)
        #expect(status("file:///tmp/page") == nil)
        #expect(AccountStatus.notInThisBuild.manageHost == nil)
    }

    // A case without values is its name; one with values an object of one key that holds them by label.
    @Test func casesAreNamesOrObjectsByLabel() throws {
        #expect(try Self.json(AccountProblem.keychainUnavailable) == #""keychainUnavailable""#)
        #expect(try Self.json(AccountDeviceCodeOutcome.waiting) == #""waiting""#)
        #expect(
            try Self.json(AccountDeviceCodeOutcome.failed(.refused(code: "slow_down")))
                == #"{"failed":{"problem":{"refused":{"code":"slow_down"}}}}"#)
        #expect(
            try Self.json(AccountFileProblem.expired(on: Self.day)) == #"{"expired":{"on":"2027-01-15T08:00:00Z"}}"#)
        let values: [AccountDeviceCodeOutcome] = [
            .waiting, .signedIn(.notInThisBuild), .failed(.denied), .failed(.expired), .failed(.cancelled),
            .failed(.notOpen), .failed(.callbackRefused), .failed(.unreachable),
        ]
        for value in values {
            #expect(try Self.roundTrip(value) == value)
        }
        for problem in [AccountProblem.unreachable(since: Self.day), .keychainUnavailable, .revokeFailed] {
            #expect(try Self.roundTrip(problem) == problem)
        }
        for problem in [AccountFileProblem.otherMac, .expired(on: Self.day), .damaged, .notOSMates] {
            #expect(try Self.roundTrip(problem) == problem)
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AccountProblem.self, from: Data(#""unreachable""#.utf8))
        }
    }

    @Test func aSignInsStepsCrossWhole() throws {
        let flow = AccountFlowID()
        #expect(try Self.json(flow) == "\"\(flow.uuid.uuidString)\"")
        let authorize = try #require(URL(string: "https://account.tablepro.app/oauth/authorize"))
        for callback in [
            BrowserCallback.https(host: "account.tablepro.app", path: "/oauth/callback/osmates-macos"),
            .customScheme("com.osmates"),
        ] {
            let browser = AccountBrowserSignIn(flow: flow, authorizationURL: authorize, callback: callback)
            #expect(try Self.roundTrip(browser) == browser)
        }
        let page = try #require(URL(string: "https://account.tablepro.app/device"))
        let code = AccountDeviceCode(flow: flow, userCode: "BCDF-GHJK", verificationURI: page, expiresAt: Self.day)
        #expect(try Self.roundTrip(code) == code)
    }
}
