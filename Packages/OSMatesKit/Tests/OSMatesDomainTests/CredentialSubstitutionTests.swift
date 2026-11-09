import Foundation
import OSMatesDomain
import Testing

// Where osmatesd's proxy puts a value in a request and what it turns back in the response (ADR-0160).
@Suite struct CredentialSubstitutionTests {
    typealias Refused = CredentialSubstitution.Refusal

    static let api = CredentialHost(name: "api.github.com")
    static let web = CredentialHost(name: "github.com")
    static let token = Data("ghp_s3cr3t/value+1".utf8)
    static let bearer = CredentialPlace.header(field: "Authorization", prefix: "Bearer ")

    // One credential: Basic on github.com, a header on api.github.com.
    static let github = CredentialPlanEntry(
        credential: CredentialID(), placeholder: CredentialPlaceholder.make(),
        uses: [CredentialUse(host: web, place: .basic), CredentialUse(host: api, place: bearer)], value: token)

    static func head(
        _ method: String = "GET", _ target: String = "/user", host: String = "api.github.com",
        fields: [(String, String)] = []
    ) -> ProxyRequestHead {
        ProxyRequestHead(
            method: method, target: target, fields: [ProxyField("Host", host)] + fields.map { ProxyField($0.0, $0.1) })
    }

    static func forward(
        _ head: ProxyRequestHead, on host: CredentialHost = api, _ entries: [CredentialPlanEntry] = [github]
    ) throws -> CredentialSubstitution.Forward {
        try CredentialSubstitution.apply(to: head, on: host, entries: entries).get()
    }

    static func refusal(
        _ head: ProxyRequestHead, on host: CredentialHost = api, _ entries: [CredentialPlanEntry] = [github]
    ) -> CredentialSubstitution.Refusal? {
        if case .failure(let refusal) = CredentialSubstitution.apply(to: head, on: host, entries: entries) {
            return refusal
        }
        return nil
    }

    static func value(_ head: ProxyRequestHead, _ name: String) -> String? {
        head.fields.first { $0.isNamed(name) }.map { String(decoding: $0.value, as: UTF8.self) }
    }

    static var placeholder: String { github.placeholder }

    @Test func replacesABearerPlaceholderInItsField() throws {
        let forward = try Self.forward(Self.head(fields: [("Authorization", "Bearer \(Self.placeholder)")]))
        #expect(Self.value(forward.head, "Authorization") == "Bearer ghp_s3cr3t/value+1")
        #expect(forward.used == [Self.github.credential] && forward.misplaced.isEmpty)
        #expect(forward.head.target == "/user")
    }

    @Test func leavesThePlaceholderInAnotherFieldAndSaysWhere() throws {
        let forward = try Self.forward(Self.head(fields: [("X-Token", Self.placeholder)]))
        #expect(Self.value(forward.head, "X-Token") == Self.placeholder && forward.used.isEmpty)
        #expect(forward.misplaced == [.init(credential: Self.github.credential, location: .field("X-Token"))])
    }

    @Test func leavesAFieldWhosePrefixDiffers() throws {
        let forward = try Self.forward(Self.head(fields: [("Authorization", "token \(Self.placeholder)")]))
        #expect(Self.value(forward.head, "Authorization") == "token \(Self.placeholder)" && forward.used.isEmpty)
        #expect(forward.misplaced.map(\.location) == [.field("Authorization")])
    }

    @Test func leavesARepeatedField() throws {
        let field = ("Authorization", "Bearer \(Self.placeholder)")
        let forward = try Self.forward(Self.head(fields: [field, field]))
        #expect(forward.used.isEmpty && forward.misplaced.count == 2)
        #expect(!forward.head.fields.contains { $0.value.contains(Array(Self.token)) })
    }

    @Test func replacesTheBasicPasswordAndKeepsTheGuestsUser() throws {
        let guest = Data("git:\(Self.placeholder)".utf8).base64EncodedString()
        let forward = try Self.forward(
            Self.head("GET", "/o/r.git/info/refs", host: "github.com", fields: [("Authorization", "Basic \(guest)")]),
            on: Self.web)
        let written = Data("git:ghp_s3cr3t/value+1".utf8).base64EncodedString()
        #expect(Self.value(forward.head, "Authorization") == "Basic \(written)")
        #expect(forward.used == [Self.github.credential] && forward.misplaced.isEmpty)
        #expect(
            forward.responsePatterns.contains(
                .init(match: Array(written.utf8), replacement: Array(guest.utf8))))
    }

    // A user-id has no colon (RFC 7617 2), so the password starts after the first one.
    @Test func leavesBasicWhoseUserHasAColon() throws {
        let guest = Data("a:b:\(Self.placeholder)".utf8).base64EncodedString()
        let forward = try Self.forward(
            Self.head("GET", "/", host: "github.com", fields: [("Authorization", "basic   \(guest)")]), on: Self.web)
        #expect(forward.used.isEmpty && forward.misplaced.map(\.location) == [.basic])
    }

    @Test func usesThePlaceOfTheConnectionsHost() throws {
        // A Basic field on api.github.com, whose place is a header.
        let guest = Data("x:\(Self.placeholder)".utf8).base64EncodedString()
        let forward = try Self.forward(Self.head(fields: [("Authorization", "Basic \(guest)")]))
        #expect(forward.used.isEmpty && forward.misplaced.map(\.location) == [.basic])
        // And a Bearer field on github.com, whose place is Basic.
        let web = try Self.forward(
            Self.head("GET", "/", host: "github.com", fields: [("Authorization", "Bearer \(Self.placeholder)")]),
            on: Self.web)
        #expect(web.used.isEmpty && web.misplaced.map(\.location) == [.field("Authorization")])
    }

    @Test func replacesAQueryParameterPercentEncoded() throws {
        let entry = CredentialPlanEntry(
            credential: CredentialID(), placeholder: CredentialPlaceholder.make(),
            uses: [CredentialUse(host: Self.api, place: .query(parameter: "key"))], value: Self.token)
        let forward = try Self.forward(
            Self.head("GET", "/search?q=a%20b&key=\(entry.placeholder)&page=2"), [entry])
        #expect(forward.head.target == "/search?q=a%20b&key=ghp_s3cr3t%2Fvalue%2B1&page=2")
        #expect(forward.used == [entry.credential])
        // Its name and value may come percent-encoded too.
        let encoded = try Self.forward(Self.head("GET", "/?k%65y=\(entry.placeholder)"), [entry])
        #expect(encoded.head.target == "/?k%65y=ghp_s3cr3t%2Fvalue%2B1")
        let repeated = try Self.forward(
            Self.head("GET", "/?key=\(entry.placeholder)&key=\(entry.placeholder)"), [entry])
        #expect(repeated.used.isEmpty && repeated.misplaced.map(\.location) == [.target])
    }

    @Test func refusesAnEndedGrantsPlaceholderWith403() {
        var ended = Self.github
        ended.value = nil
        let refusal = Self.refusal(Self.head(fields: [("Authorization", "Bearer \(Self.placeholder)")]), [ended])
        #expect(refusal == Refused(403, .grantEnded, credential: ended.credential))
        // Anywhere in the head, Basic included.
        let guest = Data("git:\(Self.placeholder)".utf8).base64EncodedString()
        let basic = Self.refusal(
            Self.head("GET", "/", host: "github.com", fields: [("Authorization", "Basic \(guest)")]), on: Self.web,
            [ended])
        #expect(basic?.status == 403)
        #expect(Self.refusal(Self.head("GET", "/x?p=\(Self.placeholder)"), [ended])?.reason == .grantEnded)
        // Without its placeholder the request goes on, with nothing to put in.
        #expect(Self.refusal(Self.head(), [ended]) == nil)
    }

    @Test func leavesAnotherMachinesPlaceholderAsItIs() throws {
        let other = CredentialPlaceholder.make()
        let forward = try Self.forward(Self.head(fields: [("Authorization", "Bearer \(other)")]))
        #expect(Self.value(forward.head, "Authorization") == "Bearer \(other)")
        #expect(forward.used.isEmpty && forward.misplaced.isEmpty)
    }

    // Each value granted on the host, both percent-encoded forms, longest first, all turned back to the placeholder.
    @Test func scansResponsesForTheValueAndItsEncodedForms() throws {
        let forward = try Self.forward(Self.head())
        let placeholder = Array(Self.placeholder.utf8)
        let matches = forward.responsePatterns.map { String(decoding: $0.match, as: UTF8.self) }
        #expect(Set(matches) == ["ghp_s3cr3t/value+1", "ghp_s3cr3t%2Fvalue%2B1", "ghp_s3cr3t%2fvalue%2b1"])
        #expect(forward.responsePatterns.allSatisfy { $0.replacement == placeholder })
        #expect(
            zip(forward.responsePatterns, forward.responsePatterns.dropFirst()).allSatisfy {
                $0.match.count >= $1.match.count
            })
        #expect(forward.placeholders == [Self.placeholder])
        // A value without reserved bytes has one form.
        var plain = Self.github
        plain.value = Data("abcdefgh".utf8)
        #expect(try Self.forward(Self.head(), [plain]).responsePatterns.count == 1)
        // A host the credential does not go to scans for nothing.
        let elsewhere = try Self.forward(Self.head(host: "example.com"), on: CredentialHost(name: "example.com"))
        #expect(elsewhere.responsePatterns.isEmpty)
    }

    @Test func rewritesTheConnectionsAbsoluteTargetToOriginForm() throws {
        #expect(try Self.forward(Self.head("GET", "https://api.github.com/user?a=1")).head.target == "/user?a=1")
        #expect(try Self.forward(Self.head("GET", "HTTPS://API.GITHUB.COM:443")).head.target == "/")
        #expect(Self.refusal(Self.head("GET", "https://example.com/user")) == Refused(421, .otherTarget))
        #expect(Self.refusal(Self.head("GET", "http://api.github.com/user")) == Refused(421, .otherTarget))
        #expect(Self.refusal(Self.head("GET", "https://api.github.com:8443/")) == Refused(421, .otherTarget))
        #expect(Self.refusal(Self.head("GET", "https://u:p@api.github.com/")) == Refused(400, .userinfo))
    }

    @Test func refusesAMissingRepeatedOrOtherHost() {
        let none = ProxyRequestHead(method: "GET", target: "/", fields: [])
        #expect(Self.refusal(none) == Refused(400, .noHost))
        let twice = Self.head(fields: [("host", "api.github.com")])
        #expect(Self.refusal(twice) == Refused(400, .repeatedHost))
        #expect(Self.refusal(Self.head(host: "example.com")) == Refused(421, .otherHost))
        #expect(Self.refusal(Self.head(host: "api.github.com:8443")) == Refused(421, .otherHost))
        #expect(Self.refusal(Self.head(host: "u@api.github.com")) == Refused(400, .invalidHost))
        #expect(Self.refusal(Self.head(host: "API.GitHub.com:443")) == nil)
        #expect(Self.refusal(Self.head(host: "api.github.com:")) == nil)
    }

    @Test func takesTheAsteriskOnlyWithOptionsAndNoTunnel() {
        #expect(Self.refusal(Self.head("OPTIONS", "*")) == nil)
        #expect(Self.refusal(Self.head("GET", "*")) == Refused(400, .asteriskWithoutOptions))
        #expect(Self.refusal(Self.head("CONNECT", "api.github.com:443")) == Refused(405, .connect))
        #expect(Self.refusal(Self.head("GET", "api.github.com:443")) == Refused(400, .invalidTarget))
        #expect(Self.refusal(Self.head("GET", "/a b")) == Refused(400, .invalidTarget))
        #expect(Self.refusal(Self.head("GET", "/a#b")) == Refused(400, .invalidTarget))
    }

    @Test func readsTheFourTargetForms() {
        #expect(RequestTarget("/a/b?c=d") == .origin(path: "/a/b", query: "c=d"))
        #expect(
            RequestTarget("https://h:8443/p?q")
                == .absolute(scheme: "https", authority: "h:8443", path: "/p", query: "q"))
        #expect(RequestTarget("https://h") == .absolute(scheme: "https", authority: "h", path: "", query: nil))
        #expect(RequestTarget("h:443") == .authority("h:443"))
        #expect(RequestTarget("*") == .asterisk)
        #expect(RequestTarget("1h://x/") == nil)
        #expect(RequestTarget("https:///p") == nil)
        #expect(RequestTarget("") == nil)
    }

    @Test func encodesAndDecodesPercentsAsRFC3986Has() {
        #expect(
            String(
                decoding: CredentialSubstitution.percentEncoded(Array("a b/~é".utf8), uppercase: true), as: UTF8.self)
                == "a%20b%2F~%C3%A9")
        #expect(CredentialSubstitution.percentDecoded("a%20b%2f%C3%A9") == Array("a b/é".utf8))
        #expect(CredentialSubstitution.percentDecoded("%2") == nil)
        #expect(CredentialSubstitution.percentDecoded("%zz") == nil)
    }

    // No description of what the proxy holds carries a value.
    @Test func anEntryDescribesItselfWithoutItsValue() {
        #expect(!String(describing: Self.github).contains("ghp_s3cr3t"))
        #expect(String(describing: Self.github).contains(Self.placeholder))
    }
}
