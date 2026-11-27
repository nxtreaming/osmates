import Foundation
import OSMatesContracts
import OSMatesDomain
import Testing

// Settings > Account and its Sign In, each in the one spelling it makes (ADR-0164 point 18).
extension AppLinkTests {
    @Test func theAccountsLinksReadBackAsTheyAreMade() throws {
        #expect(AccountLink.settings.url.absoluteString == "osmates://account")
        #expect(AccountLink.signIn.url.absoluteString == "osmates://account/sign-in")
        for link in AccountLink.allCases {
            #expect(AccountLink(link.url) == link)
            #expect(
                AppLink(link.url) == nil && ApprovalID(url: link.url) == nil && CloudConsentID(url: link.url) == nil)
        }
        #expect(AccountLink(try #require(URL(string: "OSMATES://account"))) == .settings)
        #expect(AccountLink(try #require(URL(string: "OSMATES://account/sign-in"))) == .signIn)
    }

    @Test(arguments: [
        "osmates://account/", "osmates://account?", "osmates://account?pane=plans", "osmates://account#x",
        "osmates://account/x", "osmates://account/sign-in/", "osmates://account/sign-in?flow=0123",
        "osmates://account/sign-in?", "osmates://account/sign-in#top", "osmates://account/sign%2Din",
        "osmates://account/%73ign-in", "osmates://account/Sign-In", "osmates://account//sign-in",
        "osmates://account/sign-in/extra", "osmates://account/./sign-in", "osmates://ACCOUNT/sign-in",
        "osmates://acc%6Funt/sign-in", "osmates://account:80/sign-in", "osmates://user@account/sign-in",
        "osmates://@account", "osmates://user@account", "other://account", "other://account/sign-in",
        "osmates:/account/sign-in", "osmates:account", "osmates://update", "osmates://machine/sign-in",
        "osmates://machine/6F1C0000-0000-0000-0000-000000000001/settings", "com.osmates:/oauth/callback?code=c&state=s",
    ])
    func refusesEveryOtherSpelling(_ text: String) throws {
        #expect(AccountLink(try #require(URL(string: text))) == nil)
    }
}
