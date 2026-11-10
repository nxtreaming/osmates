import Foundation
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import Testing

@Suite struct CredentialWordsTests {
    static let end = Date(timeIntervalSince1970: 2_000_000_000)

    @Test func aPlaceSaysWhereInTheRequestTheValueGoes() {
        #expect(
            CredentialWords.place(.header(field: "Authorization", prefix: "Bearer "))
                == "Authorization header after “Bearer ”")
        #expect(CredentialWords.place(.header(field: "x-api-key", prefix: nil)) == "x-api-key header")
        #expect(CredentialWords.place(.basic) == "Basic authentication password")
        #expect(CredentialWords.place(.query(parameter: "key")) == "key query parameter")
        let use = CredentialUse(host: CredentialHost(name: "registry.example.com", port: 8443), place: .basic)
        #expect(CredentialWords.use(use) == "registry.example.com:8443, Basic authentication password")
    }

    @Test func aGrantSaysUntilWhen() {
        #expect(CredentialWords.state(.until(Self.end), machine: "dev") == "Until \(Formats.precise(Self.end))")
        #expect(CredentialWords.state(.untilStop, machine: "dev") == "Until “dev” stops")
        #expect(CredentialWords.state(.always, machine: "dev") == "Until revoked")
        #expect(CredentialWords.state(.expired(Self.end), machine: "dev") == "Expired \(Formats.precise(Self.end))")
        #expect(
            CredentialWords.state(.endedAtStop(Self.end), machine: "dev")
                == "Ended when “dev” stopped, \(Formats.precise(Self.end))")
    }

    @Test func removingSaysWhereItIsRevokedFirst() throws {
        let definition = CredentialDefinition(
            name: "gh", uses: [CredentialUse(host: CredentialHost(name: "github.com"), place: .basic)])
        var credential = CredentialSummary(definition)
        #expect(
            CredentialWords.removeMessage(credential)
                == "Its value is deleted from your Keychain. This can’t be undone.")
        let grant = CredentialGrant(credential: definition.id, expiry: .never)
        credential.grants = [
            CredentialGrantSummary(machine: "dev", machineID: VirtualMachineID(), grant: grant, at: .now),
            CredentialGrantSummary(machine: "web", machineID: VirtualMachineID(), grant: grant, at: .now),
        ]
        let list = ["“dev”", "“web”"].formatted(.list(type: .and))
        #expect(
            CredentialWords.removeMessage(credential)
                == "It is revoked on \(list) first, then its value is deleted from your Keychain. This can’t be undone."
        )
    }

    // The guest's reason is its own, escaped (ADR-0102).
    @Test func theAuthoritysStateIsTheGuestsClaim() {
        #expect(CredentialWords.trust(.trusted) == "Trusted")
        #expect(CredentialWords.trust(.awaitingApproval) == "Waiting for an administrator")
        #expect(CredentialWords.trust(.unavailable(reason: "no tool\u{1B}[31m")).contains("\u{1B}") == false)
    }
}
