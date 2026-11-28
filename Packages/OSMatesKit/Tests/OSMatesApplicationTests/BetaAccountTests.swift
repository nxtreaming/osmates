import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// No test here reaches the keychain (ADR-0154).
@Suite(.timeLimit(.minutes(1))) struct BetaAccountTests {
    static let site = URL(string: "https://osmates.com") ?? URL(filePath: "/")
    static let code = "Y29kZS1vZi10aGUtbGluay0wMTIzNDU2Nzg5YWJjZGVmZ2g"
    static let token = "dG9rZW4tb2YtdGhlLW1hYy0wMTIzNDU2Nzg5YWJjZGVmZ2g"

    struct Setup {
        let service: FakeBetaService
        let web: FakeWebAuthentication
        let secrets = FakeSecretStore()
        let account: BetaAccount

        init(
            _ answer: FakeWebAuthentication.Answer = .code(BetaAccountTests.code),
            token: Result<BetaToken, BetaServiceError>? = nil,
            membership: Result<BetaMembership, BetaServiceError> = .success(
                BetaMembership(name: "tester", access: .active)),
            forget: BetaServiceError? = nil
        ) {
            let issued = BetaToken(token: BetaAccountTests.token, name: "tester").map {
                Result<BetaToken, BetaServiceError>.success($0)
            }
            service = FakeBetaService(
                token: token ?? issued ?? .failure(.invalidRequest), membership: membership, forget: forget)
            web = FakeWebAuthentication(answer)
            account = BetaAccount(site: BetaAccountTests.site, service: service, web: web, secrets: secrets)
        }

        func failure() async -> BetaLinkFailure? {
            do {
                _ = try await account.link()
                return nil
            } catch {
                return error as? BetaLinkFailure
            }
        }
    }

    @Test func linksWithTheVerifierOfTheChallengeItSent() async throws {
        let setup = Setup()

        let name = try await setup.account.link()

        #expect(name == "tester")
        #expect(setup.account.token == Self.token)
        #expect(setup.web.callbacks == [.customScheme("osmates")])
        let opened = try #require(setup.web.opened.first)
        let items = URLComponents(url: opened, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(opened.absoluteString.hasPrefix("https://osmates.com/beta/app/authorize?"))
        let trade = try #require(setup.service.trades.first)
        #expect(trade.code == Self.code)
        let challenge = items.first { $0.name == "code_challenge" }?.value
        let state = try #require(items.first { $0.name == "state" }?.value)
        #expect(challenge == BetaLink(state: state, verifier: trade.verifier).challenge)
        #expect(items.first { $0.name == "code_challenge_method" }?.value == "S256")
    }

    @Test func eachLinkHasAStateAndAVerifierOfItsOwn() async throws {
        let setup = Setup()

        _ = try await setup.account.link()
        _ = try await setup.account.link()

        let states = setup.web.opened.compactMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value
        }
        #expect(states.count == 2 && states[0] != states[1])
        #expect(setup.service.trades.count == 2 && setup.service.trades[0].verifier != setup.service.trades[1].verifier)
    }

    @Test func aCallbackOfAnotherStateTradesNothing() async {
        let setup = Setup(.otherState(code: Self.code))

        #expect(await setup.failure() == .stateMismatch)
        #expect(setup.service.trades.isEmpty)
        #expect(setup.account.token == nil)
    }

    @Test func accessDeniedSaysSoAndTradesNothing() async {
        let setup = Setup(.refusal("access_denied"))

        #expect(await setup.failure() == .accessDenied)
        #expect(setup.service.trades.isEmpty && setup.account.token == nil)
    }

    @Test func temporarilyUnavailableSaysSo() async {
        let setup = Setup(.refusal("temporarily_unavailable"))

        #expect(await setup.failure() == .temporarilyUnavailable)
        #expect(setup.service.trades.isEmpty && setup.account.token == nil)
    }

    @Test func anUnknownErrorIsAnUnexpectedAnswer() async {
        let setup = Setup(.refusal("server_error"))

        #expect(await setup.failure() == .unexpectedAnswer)
        #expect(setup.service.trades.isEmpty)
    }

    @Test func aCancelledSignInIsNoFailureToShow() async {
        let setup = Setup(.failure(.cancelled))

        #expect(await setup.failure() == .cancelled)
        #expect(setup.service.trades.isEmpty && setup.account.token == nil)
    }

    @Test func aBrowserThatFailsSaysWhy() async {
        let setup = Setup(.failure(.failed("no browser")))

        #expect(await setup.failure() == .browser("no browser"))
    }

    @Test(arguments: [
        (BetaServiceError.invalidGrant, BetaLinkFailure.expired), (.slowDown, .slowDown), (.invalidRequest, .refused),
        (.unavailable, .temporarilyUnavailable), (.unreachable("offline"), .unreachable("offline")),
    ])
    func aRefusedTradeKeepsNoToken(_ error: BetaServiceError, _ failure: BetaLinkFailure) async {
        let setup = Setup(token: .failure(error))

        #expect(await setup.failure() == failure)
        #expect(setup.service.trades.count == 1)
        #expect(setup.account.token == nil)
    }

    @Test func aNewLinkReplacesTheToken() async throws {
        let setup = Setup()
        try setup.secrets.store("an-earlier-token-0123456789", for: BetaAccount.tokenKey)

        _ = try await setup.account.link()

        #expect(setup.account.token == Self.token)
    }

    @Test func unlinkAsksTheSiteThenForgets() async throws {
        let setup = Setup()
        _ = try await setup.account.link()

        try await setup.account.unlink()

        #expect(setup.service.forgotten == [Self.token])
        #expect(setup.account.token == nil)
    }

    @Test(arguments: [BetaServiceError.unreachable("offline"), .unavailable, .notConnected])
    func unlinkForgetsAlsoWhenTheSiteFails(_ error: BetaServiceError) async throws {
        let setup = Setup(forget: error)
        _ = try await setup.account.link()

        try await setup.account.unlink()

        #expect(setup.service.forgotten == [Self.token])
        #expect(setup.account.token == nil)
    }

    @Test func unlinkDeletesATokenTheKeychainCannotRead() async throws {
        let setup = Setup()
        _ = try await setup.account.link()
        setup.secrets.refusesReads = true

        try await setup.account.unlink()

        #expect(setup.service.forgotten.isEmpty)
        setup.secrets.refusesReads = false
        #expect(setup.account.token == nil)
    }

    @Test func unlinkSaysWhenTheKeychainKeepsTheToken() async throws {
        let setup = Setup()
        _ = try await setup.account.link()
        setup.secrets.refusesRemovals = true

        await #expect(throws: FakeSecretStore.Refusal.self) { try await setup.account.unlink() }

        #expect(setup.service.forgotten == [Self.token])
        #expect(setup.account.token == Self.token)
    }

    @Test func unlinkSaysWhenTheKeychainNeitherReadsNorDeletes() async throws {
        let setup = Setup()
        _ = try await setup.account.link()
        setup.secrets.refusesReads = true
        setup.secrets.refusesRemovals = true

        await #expect(throws: FakeSecretStore.Refusal.self) { try await setup.account.unlink() }

        setup.secrets.refusesReads = false
        #expect(setup.account.token == Self.token)
    }

    @Test func aKeychainThatCannotBeReadIsUncheckedAndAsksNothing() async throws {
        let setup = Setup()
        _ = try await setup.account.link()
        setup.secrets.refusesReads = true

        #expect(await setup.account.connection() == .unchecked)
        #expect(setup.service.asked.isEmpty)
        #expect(throws: FakeSecretStore.Refusal.self) { try setup.account.storedToken() }
    }

    @Test func a401ForAnEarlierTokenLeavesTheOneStoredSince() async throws {
        let setup = Setup(membership: .failure(.notConnected))
        _ = try await setup.account.link()
        setup.service.holdMemberships()
        let connection = Task { await setup.account.connection() }
        await setup.service.untilAMembershipWaits()

        try setup.secrets.store("dG9rZW4tb2YtYW5vdGhlci1saW5rLTAxMjM0NTY3ODlhYmNk", for: BetaAccount.tokenKey)
        setup.service.releaseMemberships()

        #expect(await connection.value == .notConnected)
        #expect(setup.account.token == "dG9rZW4tb2YtYW5vdGhlci1saW5rLTAxMjM0NTY3ODlhYmNk")
    }

    @Test func aMacWithoutATokenAsksNothing() async throws {
        let setup = Setup()

        #expect(await setup.account.connection() == .notConnected)
        try await setup.account.unlink()

        #expect(setup.service.asked.isEmpty && setup.service.forgotten.isEmpty)
    }

    @Test(arguments: BetaAccess.allCases)
    func meSaysTheAccess(_ access: BetaAccess) async throws {
        let setup = Setup(membership: .success(BetaMembership(name: "tester", access: access)))
        _ = try await setup.account.link()

        #expect(await setup.account.connection() == .connected(BetaMembership(name: "tester", access: access)))
        #expect(setup.service.asked == [Self.token])
    }

    @Test func aMacTheSiteDoesNotKnowForgetsItsToken() async throws {
        let setup = Setup(membership: .failure(.notConnected))
        _ = try await setup.account.link()

        #expect(await setup.account.connection() == .notConnected)
        #expect(setup.account.token == nil)
    }

    @Test func aRefusedTesterKeepsTheToken() async throws {
        let setup = Setup(membership: .failure(.notATester))
        _ = try await setup.account.link()

        #expect(await setup.account.connection() == .ended)
        #expect(setup.account.token == Self.token)
    }

    @Test(arguments: [BetaServiceError.unavailable, .unreachable("offline"), .slowDown])
    func noAnswerKeepsTheToken(_ error: BetaServiceError) async throws {
        let setup = Setup(membership: .failure(error))
        _ = try await setup.account.link()

        #expect(await setup.account.connection() == .unchecked)
        #expect(setup.account.token == Self.token)
    }

    @Test func noFailureNamesTheCodeOrTheToken() {
        let failures: [BetaLinkFailure] = [
            .cancelled, .browser("x"), .unexpectedAnswer, .stateMismatch, .accessDenied, .temporarilyUnavailable,
            .expired, .slowDown, .refused, .unreachable("x"), .keychain("x"),
        ]
        for failure in failures {
            #expect(!failure.description.contains(Self.code) && !failure.description.contains(Self.token))
        }
    }
}
