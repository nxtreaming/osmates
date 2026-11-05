import Foundation
import Testing

@testable import OSMatesDomain

// The link's request and callback as osmates.com's README states them, and the token and name it answers (ADR-0154).
@Suite struct BetaTests {
    static let site = URL(string: "https://osmates.com") ?? URL(filePath: "/")
    static let state = "c3RhdGUtb2YtdGhlLWxpbmstMDEyMzQ1Njc4OWFiY2RlZg"
    static let code = "Y29kZS1vZi10aGUtbGluay0wMTIzNDU2Nzg5YWJjZGVmZ2g"

    // RFC 7636 appendix B.
    @Test func theChallengeIsTheVerifiersSHA256InBase64url() {
        let link = BetaLink(state: Self.state, verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")

        #expect(link.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test func aRandomLinkHasA43CharacterStateAndVerifierOfItsOwn() {
        let first = BetaLink.random()
        let second = BetaLink.random()

        for value in [first.state, first.verifier, first.challenge] {
            #expect(value.count == 43 && BetaLink.isUnreserved(value, length: 43...43), "\(value)")
        }
        #expect(first.state != first.verifier)
        #expect(first.state != second.state && first.verifier != second.verifier)
    }

    @Test func theAuthorizationNamesTheStateAndTheS256Challenge() throws {
        let link = BetaLink(state: Self.state, verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")

        let url = link.authorization(at: Self.site)

        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https" && components.host == "osmates.com")
        #expect(components.path == "/beta/app/authorize")
        #expect(
            components.queryItems == [
                URLQueryItem(name: "state", value: Self.state),
                URLQueryItem(name: "code_challenge", value: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
            ])
    }

    @Test func aLinkDescribesNoneOfItsSecrets() throws {
        let link = BetaLink.random()
        let callback = BetaCallback(
            try #require(URL(string: "osmates://beta/linked?code=\(Self.code)&state=\(Self.state)")))
        let token = BetaToken(token: Self.code, name: "tester")

        for text in [
            String(describing: link), String(reflecting: link), String(describing: callback),
            String(describing: token), String(reflecting: token),
        ] {
            #expect(!text.contains(link.verifier) && !text.contains(link.state) && !text.contains(Self.code), "\(text)")
        }
    }

    @Test func readsACode() throws {
        let url = try #require(URL(string: "osmates://beta/linked?code=\(Self.code)&state=\(Self.state)"))
        let callback = try #require(BetaCallback(url))

        #expect(callback.state == Self.state)
        #expect(callback.answer == .code(Self.code))
    }

    @Test(arguments: BetaCallback.Refusal.allCases)
    func readsARefusal(_ refusal: BetaCallback.Refusal) throws {
        let url = try #require(URL(string: "osmates://beta/linked?error=\(refusal.rawValue)&state=\(Self.state)"))
        let callback = try #require(BetaCallback(url))

        #expect(callback.answer == .refused(refusal) && callback.state == Self.state)
    }

    @Test(arguments: [
        "osmates://beta/linked?code=\(code)",
        "osmates://beta/linked?state=\(state)",
        "osmates://beta/linked?code=\(code)&state=short",
        "osmates://beta/linked?code=\(code)&state=\(state)&state=\(state)",
        "osmates://beta/linked?code=\(code)&error=access_denied&state=\(state)",
        "osmates://beta/linked?error=server_error&state=\(state)",
        "osmates://beta/linked?code=a%20b%0Ac-0123456789abcdef&state=\(state)",
        "osmates://beta/linked?code=\(code)&state=\(state)#more",
        "osmates://user@beta/linked?code=\(code)&state=\(state)",
        "osmates://beta:80/linked?code=\(code)&state=\(state)",
        "osmates://beta/linked/more?code=\(code)&state=\(state)",
        "osmates://update?code=\(code)&state=\(state)",
        "https://beta/linked?code=\(code)&state=\(state)",
    ])
    func refusesAnythingElse(_ link: String) throws {
        #expect(BetaCallback(try #require(URL(string: link))) == nil, "\(link)")
    }

    // The app's own handler drops these, whatever else they carry.
    @Test func knowsEveryCallbackLink() throws {
        for link in [
            "osmates://beta/linked", "OSMATES://BETA/linked?anything", "osmates://beta/linked?error=x#y",
        ] {
            #expect(BetaCallback.isCallback(try #require(URL(string: link))), "\(link)")
        }
        for link in ["osmates://beta/other", "osmates://update", "osmates://beta/linked/x", "https://beta/linked"] {
            #expect(!BetaCallback.isCallback(try #require(URL(string: link))), "\(link)")
        }
    }

    @Test func takesATokenOfUnreservedCharactersAndAPlainName() {
        #expect(BetaToken(token: Self.code, name: "tester") != nil)
        #expect(BetaToken(token: "short", name: "tester") == nil)
        #expect(BetaToken(token: Self.code + "\r\nX-Other: 1", name: "tester") == nil)
        for name in ["", " tester", "a\u{0}b", "a\u{202E}b", "a\nb", String(repeating: "a", count: 101)] {
            #expect(BetaToken(token: Self.code, name: name) == nil, "\(name.debugDescription)")
        }
    }

    @Test func readsTheAccessOfMe() throws {
        for access in BetaAccess.allCases {
            let data = Data(#""\#(access.rawValue)""#.utf8)
            #expect(try JSONDecoder().decode(BetaAccess.self, from: data) == access)
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(BetaAccess.self, from: Data(#""pending""#.utf8))
        }
    }
}
