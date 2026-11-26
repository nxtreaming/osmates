import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

// A build without the private package says it has no account and refuses everything else, sending nothing.
@Suite(.timeLimit(.minutes(1))) struct UnavailableAccountTests {
    let account: any AccountService = UnavailableAccount()
    let flow = AccountFlowID()

    @Test func itHasNoAccount() async throws {
        #expect(try await account.accountStatus() == .notInThisBuild)
        #expect(try await account.signOut(removingThisMac: true) == .notInThisBuild)
        try await account.cancelSignIn(flow)
    }

    @Test func everyOtherRequestIsRefused() async throws {
        let id = try #require(AccountMacID("dev_01jbvh7pn9e3sv4bzq4rqk4kzh"))
        let callback = try #require(URL(string: "com.osmates:/oauth/callback?code=c&state=s&iss=x"))
        await #expect(throws: ServiceError.accountUnavailable) { try await account.beginBrowserSignIn() }
        await #expect(throws: ServiceError.accountUnavailable) {
            try await account.finishBrowserSignIn(flow, callback: callback)
        }
        await #expect(throws: ServiceError.accountUnavailable) { try await account.beginDeviceCode() }
        await #expect(throws: ServiceError.accountUnavailable) {
            try await account.deviceCodeOutcome(flow, waitingUpTo: .seconds(1))
        }
        await #expect(throws: ServiceError.accountUnavailable) { try await account.macs() }
        await #expect(throws: ServiceError.accountUnavailable) { try await account.removeMac(id) }
        await #expect(throws: ServiceError.accountUnavailable) { try await account.refresh() }
        await #expect(throws: ServiceError.accountUnavailable) { try await account.importFile(Data()) }
    }
}
