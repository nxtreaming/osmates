import OSMatesDomain
import OSMatesInterface
import Testing

// The security key's question on the machine window (ADR-0199).
@Suite struct SecurityKeyWordsTests {
    @Test func wordsNameTheMachineAndTheSite() {
        let question = SecurityKeyQuestion(
            machine: "win11", purpose: .register(site: "webauthn.io", account: "alice"))
        #expect(SecurityKeyWords.title(question.purpose) == "Create a passkey for “webauthn.io”?")
        #expect(
            SecurityKeyWords.message(question)
                == "“win11” asks its security key for a passkey for the account “alice”.")
        #expect(
            SecurityKeyWords.reason(question) == "create a passkey for webauthn.io on the security key of “win11”")
        #expect(SecurityKeyWords.account("") == "Unnamed account")
        let picks = SecurityKeyQuestion(machine: "win11", purpose: .signIn(site: "webauthn.io", accounts: ["a", "b"]))
        #expect(SecurityKeyWords.message(picks) == "“win11” asks its security key to sign in. Choose the account.")
    }
}
