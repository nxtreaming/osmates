import AuthenticationServices
import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

@Suite struct SystemWebAuthenticationTests {
    @Test func aClaimedHTTPSCallbackTakesOnlyItsHostAndPath() throws {
        let callback = SystemWebAuthentication.sessionCallback(
            .https(host: "account.tablepro.app", path: "/oauth/callback/osmates-macos"))
        #expect(
            callback.matchesURL(
                try #require(URL(string: "https://account.tablepro.app/oauth/callback/osmates-macos?code=c"))))
        #expect(!callback.matchesURL(try #require(URL(string: "https://account.tablepro.app/oauth/callback?code=c"))))
        #expect(
            !callback.matchesURL(
                try #require(URL(string: "https://account.tablepro.app/oauth/callback/tablepro-macos?code=c"))))
        #expect(
            !callback.matchesURL(try #require(URL(string: "https://example.com/oauth/callback/osmates-macos?code=c"))))
        #expect(!callback.matchesURL(try #require(URL(string: "com.osmates:/oauth/callback?code=c"))))
    }

    @Test func aSchemeCallbackTakesItsScheme() throws {
        let callback = SystemWebAuthentication.sessionCallback(.customScheme("com.osmates"))
        #expect(callback.matchesURL(try #require(URL(string: "com.osmates:/oauth/callback?code=c"))))
        #expect(!callback.matchesURL(try #require(URL(string: "osmates://account/sign-in?code=c"))))
        let claimed = try #require(URL(string: "https://account.tablepro.app/oauth/callback/osmates-macos"))
        #expect(!callback.matchesURL(claimed))
    }
}
