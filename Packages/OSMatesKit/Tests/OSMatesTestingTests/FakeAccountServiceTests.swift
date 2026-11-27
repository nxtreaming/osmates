import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The fake answers as the official account would, so the app's and osmatesd's tests can lean on it.
@Suite(.timeLimit(.minutes(1))) struct FakeAccountServiceTests {
    @Test func aBrowserSignInFinishesOnceAndChangesTheEdition() async throws {
        let account = FakeAccountService()
        var changes = account.changes.makeAsyncIterator()
        let callback = try #require(URL(string: "com.osmates:/oauth/callback?code=c&state=s&iss=i"))

        let signIn = try await account.beginBrowserSignIn()
        let status = try await account.finishBrowserSignIn(signIn.flow, callback: callback)

        #expect(status == FakeAccountService.signedIn)
        #expect(try await account.entitlement() == .pro())
        #expect(await changes.next() != nil)
        await #expect(throws: ServiceError.accountSignInFailed(.notOpen)) {
            try await account.finishBrowserSignIn(signIn.flow, callback: callback)
        }
        #expect(
            account.calls == [
                .beginBrowserSignIn, .finishBrowserSignIn(signIn.flow, callback: callback),
                .finishBrowserSignIn(signIn.flow, callback: callback),
            ])
    }

    @Test func aDeviceCodeWaitsUntilTheTestSettlesIt() async throws {
        let account = FakeAccountService()
        let code = try await account.beginDeviceCode()

        #expect(try await account.deviceCodeOutcome(code.flow, waitingUpTo: .milliseconds(20)) == .waiting)
        account.settle(code.flow, as: .signedIn(FakeAccountService.signedIn))

        #expect(
            try await account.deviceCodeOutcome(code.flow, waitingUpTo: .seconds(5))
                == .signedIn(FakeAccountService.signedIn))
        #expect(try await account.accountStatus() == FakeAccountService.signedIn)
    }

    @Test func aCancelEndsAWaitingCode() async throws {
        let account = FakeAccountService()
        let code = try await account.beginDeviceCode()

        await account.cancelSignIn(code.flow)

        #expect(try await account.deviceCodeOutcome(code.flow, waitingUpTo: .seconds(5)) == .failed(.cancelled))
        await #expect(throws: ServiceError.accountSignInFailed(.notOpen)) {
            try await account.deviceCodeOutcome(AccountFlowID(), waitingUpTo: .zero)
        }
    }

    @Test func aSignOutWhoseRevokeFailsStillSignsOut() async throws {
        let account = FakeAccountService(status: FakeAccountService.signedIn, entitlement: .pro())
        account.failRevokes()

        let status = await account.signOut(removingThisMac: true)

        #expect(status.availability == .signedOut && status.problem == .revokeFailed)
        #expect(status.machineID == FakeHostIdentity.sampleID)
        #expect(account.accountMacs == [FakeAccountService.otherMac])
        #expect(try await account.entitlement() == .free(.account))
    }

    @Test func aMacWithAnActivationFileIsNotRemoved() async throws {
        var held = FakeAccountService.otherMac
        held.offlineUntil = Date(timeIntervalSince1970: 1_827_619_200)
        let account = FakeAccountService(status: FakeAccountService.signedIn, macs: [FakeAccountService.thisMac, held])

        await #expect(throws: ServiceError.accountMacHeldOffline(name: "Studio", until: held.offlineUntil ?? .now)) {
            try await account.removeMac(held.id)
        }
        try await account.removeMac(FakeAccountService.thisMac.id)
        #expect(try await account.macs() == [held])
    }

    @Test func signedOutTheAccountsCallsAreRefused() async {
        let account = FakeAccountService()

        await #expect(throws: ServiceError.accountSignInRequired) { try await account.macs() }
        await #expect(throws: ServiceError.accountSignInRequired) { try await account.refresh() }
    }

    @Test func aFailureSetIsThrownUntilItSucceeds() async throws {
        let account = FakeAccountService(status: FakeAccountService.signedIn)
        account.fail(.refresh, with: ServiceError.accountUnreachable)

        await #expect(throws: ServiceError.accountUnreachable) { try await account.refresh() }
        account.succeed(.refresh)
        #expect(try await account.refresh() == FakeAccountService.signedIn)
    }
}
