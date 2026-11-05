import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1))) struct BetaModelTests {
    nonisolated static let code = "Y29kZS1vZi10aGUtbGluay0wMTIzNDU2Nzg5YWJjZGVmZ2g"
    nonisolated static let token = "dG9rZW4tb2YtdGhlLW1hYy0wMTIzNDU2Nzg5YWJjZGVmZ2g"
    nonisolated static let another = "dG9rZW4tb2YtYW5vdGhlci1saW5rLTAxMjM0NTY3ODlhYmNk"
    nonisolated static let header = ["OSMates-Beta-Token": token]

    let service: FakeBetaService
    let web: FakeWebAuthentication
    let secrets = FakeSecretStore()
    let sparkle = FakeSparkleUpdater()
    let updater: SoftwareUpdater
    let account: BetaAccount
    let model: BetaModel

    init() {
        service = FakeBetaService(
            token: Self.issued(Self.token), membership: .success(BetaMembership(name: "tester", access: .active)))
        web = FakeWebAuthentication(.code(Self.code))
        account = BetaAccount(
            site: URL(string: "https://osmates.com") ?? URL(filePath: "/"), service: service, web: web,
            secrets: secrets)
        // As the app delegate starts it, before a view asks /beta/api/me; no token was stored.
        updater = SoftwareUpdater(
            sparkle: sparkle, channel: "beta", suite: "com.osmates.tests.beta.\(UUID().uuidString)")
        updater.start(betaToken: account.token)
        model = BetaModel(account: account, updater: updater)
    }

    nonisolated static func issued(_ token: String) -> Result<BetaToken, BetaServiceError> {
        BetaToken(token: token, name: "tester").map { .success($0) } ?? .failure(.invalidRequest)
    }

    @Test func aLaunchThatCouldNotReadTheKeychainGetsTheHeaderOnceItCan() async throws {
        try secrets.store(Self.token, for: BetaAccount.tokenKey)
        secrets.refusesReads = true

        await model.refresh()

        #expect(model.status == .unchecked)
        #expect(sparkle.httpHeaders == nil && sparkle.resets == 0)
        secrets.refusesReads = false

        await model.refresh()

        #expect(model.status == .connected(BetaMembership(name: "tester", access: .active)))
        #expect(sparkle.events == [.headers(nil), .started, .headers(Self.header), .reset])
    }

    @Test func aMacWithoutATokenShowsConnectAndAsksNothing() async {
        await model.refresh()

        #expect(model.status == .notConnected)
        #expect(service.asked.isEmpty)
        #expect(sparkle.httpHeaders == nil && sparkle.resets == 0)
    }

    @Test func connectSetsTheHeaderAndResetsTheCycle() async {
        await model.connect()

        #expect(model.status == .connected(BetaMembership(name: "tester", access: .active)))
        #expect(model.failure == nil && !model.isBusy)
        #expect(sparkle.httpHeaders == Self.header)
        #expect(sparkle.resets == 1)
    }

    @Test func disconnectClearsTheHeaderAndResetsTheCycle() async {
        await model.connect()

        await model.disconnect()

        #expect(model.status == .notConnected)
        #expect(sparkle.httpHeaders == nil)
        #expect(sparkle.resets == 2)
        #expect(service.forgotten == [Self.token])
    }

    @Test func aDisconnectThatCannotReadTheKeychainStillClearsTheHeader() async {
        await model.connect()
        secrets.refusesReads = true

        await model.disconnect()

        #expect(model.status == .notConnected && model.failure == nil)
        #expect(sparkle.httpHeaders == nil && sparkle.resets == 2)
        #expect(service.forgotten.isEmpty)
        secrets.refusesReads = false
        #expect(account.token == nil)
    }

    @Test func aDisconnectTheKeychainRefusesSaysSoAndKeepsTheHeader() async {
        await model.connect()
        secrets.refusesReads = true
        secrets.refusesRemovals = true

        await model.disconnect()

        guard case .keychain = model.failure else {
            Issue.record("the failure is \(String(describing: model.failure))")
            return
        }
        #expect(model.status == .connected(BetaMembership(name: "tester", access: .active)))
        #expect(sparkle.httpHeaders == Self.header && sparkle.resets == 1)
    }

    @Test func anAnswerFromBeforeADisconnectIsDropped() async {
        await model.connect()
        service.holdMemberships()
        let refresh = Task { await model.refresh() }
        await service.untilAMembershipWaits()

        await model.disconnect()
        service.releaseMemberships()
        await refresh.value

        #expect(model.status == .notConnected)
        #expect(sparkle.httpHeaders == nil && sparkle.resets == 2)
    }

    @Test func aLate401ForAnEarlierTokenLeavesANewLink() async throws {
        await model.connect()
        service.membership = .failure(.notConnected)
        service.holdMemberships()
        let refresh = Task { await model.refresh() }
        await service.untilAMembershipWaits()

        await model.disconnect()
        service.token = Self.issued(Self.another)
        await model.connect()
        service.releaseMemberships()
        await refresh.value

        #expect(model.status == .connected(BetaMembership(name: "tester", access: .active)))
        #expect(try secrets.secret(for: BetaAccount.tokenKey) == Self.another)
        #expect(sparkle.httpHeaders == ["OSMates-Beta-Token": Self.another])
        #expect(sparkle.resets == 3)
    }

    @Test func aDisconnectThatTheSiteFailsStillForgets() async {
        let model = BetaModel(
            account: BetaAccount(
                site: URL(string: "https://osmates.com") ?? URL(filePath: "/"),
                service: FakeBetaService(
                    token: Self.issued(Self.token), membership: .failure(.unavailable),
                    forget: .unreachable("offline")),
                web: FakeWebAuthentication(.code(Self.code)), secrets: secrets),
            updater: updater)
        await model.connect()

        await model.disconnect()

        #expect(model.status == .notConnected && model.failure == nil)
        #expect(sparkle.httpHeaders == nil)
    }

    @Test(arguments: BetaAccess.allCases)
    func refreshShowsWhatMeSays(_ access: BetaAccess) async {
        await model.connect()
        service.membership = .success(BetaMembership(name: "tester", access: access))

        await model.refresh()

        #expect(model.status == .connected(BetaMembership(name: "tester", access: access)))
        #expect(sparkle.resets == 1, "the token did not change")
    }

    @Test func aTokenTheSiteForgotShowsConnectAndLeavesTheHeader() async {
        await model.connect()
        service.membership = .failure(.notConnected)

        await model.refresh()

        #expect(model.status == .notConnected)
        #expect(sparkle.httpHeaders == nil)
        #expect(sparkle.resets == 2)
    }

    @Test(arguments: [
        (BetaServiceError.notATester, BetaModel.Status.ended), (.unavailable, .unchecked),
        (.unreachable("offline"), .unchecked),
    ])
    func refreshSaysWhenItCannotTell(_ error: BetaServiceError, _ status: BetaModel.Status) async {
        await model.connect()
        service.membership = .failure(error)

        await model.refresh()

        #expect(model.status == status)
        #expect(sparkle.httpHeaders == Self.header)
    }

    @Test(arguments: [
        (FakeWebAuthentication.Answer.refusal("access_denied"), BetaLinkFailure.accessDenied),
        (.refusal("temporarily_unavailable"), .temporarilyUnavailable),
        (.otherState(code: code), .stateMismatch),
    ])
    func aRefusedLinkSaysWhyAndChangesNoHeader(_ answer: FakeWebAuthentication.Answer, _ failure: BetaLinkFailure)
        async
    {
        web.answer = answer

        await model.connect()

        #expect(model.failure == failure)
        #expect(!model.isBusy)
        #expect(sparkle.httpHeaders == nil && sparkle.resets == 0)
    }

    @Test func aCancelledLinkSaysNothing() async {
        web.answer = .failure(.cancelled)

        await model.connect()

        #expect(model.failure == nil && !model.isBusy)
        #expect(sparkle.resets == 0)
    }

    @Test func aBuildWithoutSparkleLinksAllTheSame() async throws {
        let model = BetaModel(
            account: BetaAccount(
                site: URL(string: "https://osmates.com") ?? URL(filePath: "/"), service: service, web: web,
                secrets: secrets),
            updater: SoftwareUpdater(sparkle: nil, channel: "beta"))

        await model.connect()

        #expect(model.status == .connected(BetaMembership(name: "tester", access: .active)))
        #expect(try secrets.secret(for: BetaAccount.tokenKey) == Self.token)
    }
}
