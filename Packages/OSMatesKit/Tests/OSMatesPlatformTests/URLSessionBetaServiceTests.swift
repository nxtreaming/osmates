import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesPlatform

// osmates.com's beta API as its README states it, against FakeBetaSite (ADR-0154).
@Suite(.timeLimit(.minutes(1))) struct URLSessionBetaServiceTests {
    static let code = "Y29kZS1vZi10aGUtbGluay0wMTIzNDU2Nzg5YWJjZGVmZ2g"
    static let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    static let token = "dG9rZW4tb2YtdGhlLW1hYy0wMTIzNDU2Nzg5YWJjZGVmZ2g"

    func service(_ answers: [FakeBetaSite.Answer]) -> (URLSessionBetaService, URL) {
        let site = FakeBetaSite.site(answering: answers)
        return (URLSessionBetaService(site: site, version: "0.2.0", configuration: FakeBetaSite.configuration), site)
    }

    func error(_ work: () async throws -> some Any) async -> BetaServiceError? {
        do {
            _ = try await work()
            return nil
        } catch {
            return error as? BetaServiceError
        }
    }

    @Test func tradesTheCodeAndVerifierAsAForm() async throws {
        let (service, site) = service([FakeBetaSite.json(200, #"{"token":"\#(Self.token)","name":"tester"}"#)])

        let token = try await service.token(code: Self.code, verifier: Self.verifier)

        #expect(token.token == Self.token && token.name == "tester")
        let request = try #require(FakeBetaSite.seen(site).first)
        #expect(request.method == "POST" && request.path == "/beta/api/token")
        #expect(request.headers["Content-Type"] == "application/x-www-form-urlencoded")
        #expect(String(decoding: request.body, as: UTF8.self) == "code=\(Self.code)&code_verifier=\(Self.verifier)")
        #expect(request.headers["User-Agent"] == "OSMates/0.2.0")
        #expect(request.headers.keys.allSatisfy { !["authorization", "cookie"].contains($0.lowercased()) })
    }

    @Test(arguments: [
        (#"{"error":"invalid_grant"}"#, BetaServiceError.invalidGrant),
        (#"{"error":"invalid_request"}"#, .invalidRequest), ("not json", .invalidRequest),
    ])
    func aRefusedTradeSaysWhich(_ body: String, _ expected: BetaServiceError) async {
        let (service, _) = service([FakeBetaSite.json(400, body)])

        #expect(await error { try await service.token(code: Self.code, verifier: Self.verifier) } == expected)
    }

    @Test func slowDownSaysToWait() async {
        let (service, _) = service([FakeBetaSite.json(429, #"{"error":"slow_down"}"#, headers: ["Retry-After": "60"])])

        #expect(await error { try await service.token(code: Self.code, verifier: Self.verifier) } == .slowDown)
    }

    @Test(arguments: [
        #"{"token":"short","name":"tester"}"#, #"{"token":"\#(token)\r\nX: 1","name":"tester"}"#,
        #"{"token":"\#(token)","name":""}"#, #"{"token":"\#(token)"}"#, "[]",
    ])
    func aTokenOutsideTheContractIsRefused(_ body: String) async {
        let (service, _) = service([FakeBetaSite.json(200, body)])

        guard case .unreachable = await error({ try await service.token(code: Self.code, verifier: Self.verifier) })
        else {
            Issue.record("took \(body)")
            return
        }
    }

    @Test func readsAnAnswerOf4KiBAtMost() async {
        let padded =
            #"{"token":"\#(Self.token)","name":"tester","pad":""# + String(repeating: "a", count: 5000) + #""}"#
        let (service, _) = service([FakeBetaSite.json(200, padded)])

        #expect(
            await error { try await service.token(code: Self.code, verifier: Self.verifier) }
                == .unreachable("its answer is past 4096 bytes"))
    }

    @Test func meSendsTheTokenInItsOwnHeader() async throws {
        let (service, site) = service([FakeBetaSite.json(200, #"{"name":"tester","access":"rules"}"#)])

        let membership = try await service.membership(token: Self.token)

        #expect(membership == BetaMembership(name: "tester", access: .rules))
        let request = try #require(FakeBetaSite.seen(site).first)
        #expect(request.method == "GET" && request.path == "/beta/api/me")
        #expect(request.headers["OSMates-Beta-Token"] == Self.token)
        #expect(request.headers.keys.allSatisfy { $0.lowercased() != "authorization" })
    }

    @Test(arguments: [
        (401, BetaServiceError.notConnected), (403, .notATester), (503, .unavailable), (429, .slowDown),
        (500, .unreachable("it answered 500")),
    ])
    func meSaysWhyItHasNoAnswer(_ status: Int, _ expected: BetaServiceError) async {
        var answer = FakeBetaSite.json(status, #"{"error":"unknown_token"}"#)
        if status == 503 {
            answer.headers["Retry-After"] = "600"
        }
        let (service, _) = service([answer])

        #expect(await error { try await service.membership(token: Self.token) } == expected)
    }

    // A redirect followed would take the token, or the code and its verifier, to another host.
    @Test(arguments: [301, 302, 303, 307, 308])
    func followsNoRedirect(_ status: Int) async throws {
        let elsewhere = FakeBetaSite.site(answering: [
            FakeBetaSite.json(200, #"{"token":"\#(Self.token)","name":"tester","access":"active"}"#)
        ])
        let moved = FakeBetaSite.Answer(status: status, location: elsewhere.appending(path: "beta/api/token"))
        let (service, site) = service([moved])

        #expect(
            await error { try await service.token(code: Self.code, verifier: Self.verifier) }
                == .unreachable("it answered \(status)"))
        #expect(
            await error { try await service.membership(token: Self.token) } == .unreachable("it answered \(status)"))
        #expect(await error { try await service.forget(token: Self.token) } == .unreachable("it answered \(status)"))
        #expect(FakeBetaSite.seen(site).map(\.method) == ["POST", "GET", "DELETE"])
        #expect(FakeBetaSite.seen(elsewhere).isEmpty)
    }

    @Test(arguments: [#"{"name":"tester","access":"pending"}"#, #"{"name":"a\u0000b","access":"active"}"#, "{}"])
    func aMeOutsideTheContractIsRefused(_ body: String) async {
        let (service, _) = service([FakeBetaSite.json(200, body)])

        #expect(
            await error { try await service.membership(token: Self.token) }
                == .unreachable("its answer is not a tester's"))
    }

    @Test func forgetDeletesWithTheToken() async throws {
        let (service, site) = service([FakeBetaSite.Answer(status: 204)])

        try await service.forget(token: Self.token)

        let request = try #require(FakeBetaSite.seen(site).first)
        #expect(request.method == "DELETE" && request.path == "/beta/api/token")
        #expect(request.headers["OSMates-Beta-Token"] == Self.token)
    }

    @Test func aFailedForgetSaysSo() async {
        let (service, _) = service([FakeBetaSite.json(503, "{}")])

        #expect(await error { try await service.forget(token: Self.token) } == .unavailable)
    }

    @Test func escapesEveryReservedByteOfAForm() {
        #expect(URLSessionBetaService.form([("a", "b c&d=e+f/é")]) == "a=b%20c%26d%3De%2Bf%2F%C3%A9")
    }
}
