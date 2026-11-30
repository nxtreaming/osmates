import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The app's step of a browser sign-in: osmatesd's page in the browser's sheet, and its answer handed back as it came.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct AccountCallbackTests {
    static let callback = URL(
        string: "com.osmates:/oauth/callback?code=c0de&state=s7ate&iss=https%3A%2F%2Faccount.tablepro.app")

    func until(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    func page(of flow: AccountFlowID) -> URL? {
        URL(string: "https://account.example.com/oauth/authorize?state=\(flow)")
    }

    @Test func handsTheBrowsersAnswerToOsmatesdAsItCame() async throws {
        let callback = try #require(Self.callback)
        let account = FakeAccountService()
        let web = FakeWebAuthentication(.link(callback))
        let model = AccountModel(source: account, account: account, web: web)
        await model.refresh()

        await model.signIn()
        guard case .finishBrowserSignIn(let flow, _)? = account.calls.last else {
            Issue.record("\(account.calls)")
            return
        }
        #expect(account.calls == [.beginBrowserSignIn, .finishBrowserSignIn(flow, callback: callback)])
        #expect(web.opened == [try #require(page(of: flow))] && web.callbacks == [FakeAccountService.callback])
        #expect(model.isSignedIn && model.entitlement == .pro() && model.failure == nil && !model.isSigningIn)
    }

    // A link may ask before the pane read the account: the sign-in reads it, and a signed-in Mac opens no page.
    @Test func aSignedInMacOpensNoPage() async {
        let account = FakeAccountService(status: FakeAccountService.signedIn, entitlement: .pro())
        let web = FakeWebAuthentication(.open)
        let model = AccountModel(source: account, account: account, web: web)

        await model.signIn()
        #expect(web.opened.isEmpty && account.calls.isEmpty && model.isSignedIn && model.failure == nil)
    }

    @Test func aClosedPageEndsOsmatesdsFlowAndIsNoFailure() async {
        let account = FakeAccountService()
        let model = AccountModel(source: account, account: account, web: FakeWebAuthentication(.failure(.cancelled)))
        await model.refresh()

        await model.signIn()
        guard case .cancelSignIn(let flow)? = account.calls.last else {
            Issue.record("\(account.calls)")
            return
        }
        #expect(account.calls == [.beginBrowserSignIn, .cancelSignIn(flow)])
        #expect(model.offersSignIn && model.failure == nil && !model.isSigningIn)
    }

    @Test func aPageThatFailsSaysSoAndEndsTheFlow() async {
        let account = FakeAccountService()
        let failure = WebAuthenticationError.failed("the browser's page did not open")
        let model = AccountModel(source: account, account: account, web: FakeWebAuthentication(.failure(failure)))
        await model.refresh()

        await model.signIn()
        guard case .cancelSignIn(let flow)? = account.calls.last else {
            Issue.record("\(account.calls)")
            return
        }
        #expect(account.calls == [.beginBrowserSignIn, .cancelSignIn(flow)])
        #expect(model.failure?.action == .signIn && model.failure?.error as? WebAuthenticationError == failure)
        #expect(model.offersSignIn)
    }

    // osmatesd checks the answer and ends its flow, so the app only says why.
    @Test func anAnswerOsmatesdRefusesSaysWhy() async throws {
        let callback = try #require(Self.callback)
        let account = FakeAccountService()
        account.fail(.finishBrowserSignIn, with: ServiceError.accountSignInFailed(.callbackRefused))
        let model = AccountModel(source: account, account: account, web: FakeWebAuthentication(.link(callback)))
        await model.refresh()

        await model.signIn()
        #expect(account.calls.count == 2 && account.calls.first == .beginBrowserSignIn)
        #expect(model.failure?.error as? ServiceError == .accountSignInFailed(.callbackRefused))
        #expect(model.offersSignIn && model.entitlement == .free(.account))
    }

    // As when osmatesd isn't registered yet: the begin's failure is the reason shown.
    @Test func aStatusOsmatesdDidNotAnswerStillAsksAndSaysWhy() async {
        let account = FakeAccountService()
        account.fail(.status, with: ServiceError.launchFailed("osmatesd"))
        account.fail(.beginBrowserSignIn, with: ServiceError.launchFailed("osmatesd"))
        let web = FakeWebAuthentication(.open)
        let model = AccountModel(source: account, account: account, web: web)

        await model.signIn()
        #expect(model.status == nil && web.opened.isEmpty && account.calls == [.beginBrowserSignIn])
        #expect(model.failure?.action == .signIn)
        #expect(model.failure?.error as? ServiceError == .launchFailed("osmatesd"))
    }

    @Test func aSignInOsmatesdCannotBeginOpensNoPage() async {
        let account = FakeAccountService()
        account.fail(.beginBrowserSignIn, with: ServiceError.accountSignInFailed(.unreachable))
        let web = FakeWebAuthentication(.open)
        let model = AccountModel(source: account, account: account, web: web)
        await model.refresh()

        await model.signIn()
        #expect(web.opened.isEmpty && account.calls == [.beginBrowserSignIn])
        #expect(model.failure?.error as? ServiceError == .accountSignInFailed(.unreachable))
    }

    @Test func cancellingClosesThePageAndEndsItsFlow() async throws {
        let account = FakeAccountService()
        let web = FakeWebAuthentication(.open)
        let model = AccountModel(source: account, account: account, web: web)
        await model.refresh()

        let signIn = Task { await model.signIn() }
        try await until { model.isSigningIn && !web.opened.isEmpty }
        model.cancelSignIn()
        await signIn.value
        guard case .cancelSignIn(let flow)? = account.calls.last else {
            Issue.record("\(account.calls)")
            return
        }
        #expect(web.opened == [try #require(page(of: flow))])
        #expect(model.offersSignIn && model.failure == nil && !model.isSigningIn)
    }

    // A link that asks while the page is open, as a second `osmates account sign-in`, opens no second page.
    @Test func aSecondSignInWaitsForTheOpenOne() async throws {
        let account = FakeAccountService()
        let web = FakeWebAuthentication(.open)
        let model = AccountModel(source: account, account: account, web: web)
        await model.refresh()

        let first = Task { await model.signIn() }
        try await until { !web.opened.isEmpty }
        let second = Task { await model.signIn() }
        try await Task.sleep(for: .milliseconds(50))
        model.cancelSignIn()
        await first.value
        await second.value
        #expect(web.opened.count == 1 && account.calls.filter { $0 == .beginBrowserSignIn }.count == 1)
        #expect(!model.isSigningIn)
    }
}
