import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The person's credentials are checked before the Keychain keeps them, and a value only goes in (ADR-0160).
@Suite(.timeLimit(.minutes(1))) struct CredentialLibraryTests {
    let store = FakeCredentialStore()
    let library: CredentialLibrary
    static let value = Data("ghp_4f2a9c0e1b7d".utf8)
    static let api = CredentialUse(
        host: CredentialHost(name: "api.github.com"), place: .header(field: "Authorization", prefix: "Bearer "))
    static let web = CredentialUse(host: CredentialHost(name: "github.com"), place: .basic)

    init() {
        library = CredentialLibrary(store: store, now: { Date(timeIntervalSince1970: 1_790_000_000) })
    }

    @Test func addsADefinitionAndItsValueReachesTheStoreAlone() async throws {
        let added = try await library.add(
            CredentialRequest(name: "gh", uses: [Self.api, Self.web], variable: "GH_TOKEN"), value: Self.value)
        #expect(added.name == "gh" && added.uses == [Self.api, Self.web] && added.variable == "GH_TOKEN")
        #expect(added.createdAt == Date(timeIntervalSince1970: 1_790_000_000) && added.changedAt == added.createdAt)
        #expect(store.values == [added.id: Self.value])
        #expect(try await library.definitions() == [added])
        let summary = String(decoding: try JSONEncoder().encode(CredentialSummary(added)), as: UTF8.self)
        #expect(!summary.contains("ghp_4f2a9c0e1b7d"))
        #expect(store.valueReads.isEmpty, "nothing read a value")
        #expect(try await library.value(of: added.id) == Self.value)
    }

    @Test func refusesATakenNameABadDefinitionAndABadValue() async throws {
        _ = try await library.add(CredentialRequest(name: "gh", uses: [Self.api]), value: Self.value)
        await #expect(throws: ServiceError.credentialExists("gh")) {
            try await library.add(CredentialRequest(name: "gh", uses: [Self.web]), value: Self.value)
        }
        await #expect(throws: ServiceError.invalidCredential(CredentialError.invalidName("GH").description)) {
            try await library.add(CredentialRequest(name: "GH", uses: [Self.web]), value: Self.value)
        }
        await #expect(throws: ServiceError.invalidCredential(CredentialError.valueTooShort(7).description)) {
            try await library.add(CredentialRequest(name: "short", uses: [Self.web]), value: Data("1234567".utf8))
        }
        await #expect(throws: ServiceError.invalidCredential(CredentialError.noUses.description)) {
            try await library.add(CredentialRequest(name: "none", uses: []), value: Self.value)
        }
        #expect(store.values.count == 1)
    }

    // Two credentials under one variable would hide one from the guest, whose Windows reads names without case.
    @Test func refusesAVariableAnotherCredentialHas() async throws {
        _ = try await library.add(CredentialRequest(name: "gh", uses: [Self.api], variable: "TOKEN"), value: Self.value)
        await #expect(throws: ServiceError.self) {
            try await library.add(
                CredentialRequest(name: "other", uses: [Self.web], variable: "token"), value: Self.value)
        }
        _ = try await library.add(CredentialRequest(name: "other", uses: [Self.web]), value: Self.value)
        await #expect(throws: ServiceError.self) {
            try await library.change(named: "other", CredentialChange(variable: .set("Token")), value: nil)
        }
    }

    @Test func aChangeOfUsesTakesANewValueAndReplacesIt() async throws {
        let added = try await library.add(CredentialRequest(name: "gh", uses: [Self.api]), value: Self.value)
        await #expect(throws: ServiceError.invalidCredential(CredentialError.usesNeedValue.description)) {
            try await library.change(named: "gh", CredentialChange(uses: [Self.web]), value: nil)
        }
        let kept = try await library.definitions()
        #expect(kept == [added] && store.values[added.id] == Self.value)
        let replaced = Data("glpat-0000-1111".utf8)
        let (before, after) = try await library.change(
            named: "gh", CredentialChange(uses: [Self.web], value: true), value: replaced)
        #expect(before == added && after.uses == [Self.web] && after.id == added.id)
        #expect(store.values == [added.id: replaced])
    }

    @Test func aChangeOfTheVariableKeepsTheValueAndAValueComesOnlyWithItsChange() async throws {
        let added = try await library.add(
            CredentialRequest(name: "gh", uses: [Self.api], variable: "GH_TOKEN"), value: Self.value)
        let (_, after) = try await library.change(named: "gh", CredentialChange(variable: .remove), value: nil)
        #expect(after.variable == nil && store.values[added.id] == Self.value)
        await #expect(throws: ServiceError.self) {
            try await library.change(named: "gh", CredentialChange(variable: .set("GH")), value: Self.value)
        }
        await #expect(throws: ServiceError.self) {
            try await library.change(named: "gh", CredentialChange(value: true), value: nil)
        }
        // A new value is checked against the uses it goes to.
        await #expect(throws: ServiceError.invalidCredential(CredentialError.valueHasControlCharacters.description)) {
            try await library.change(named: "gh", CredentialChange(value: true), value: Data("line\nbreaks".utf8))
        }
        await #expect(throws: ServiceError.noSuchCredential("nope")) {
            try await library.change(named: "nope", CredentialChange(value: true), value: Self.value)
        }
    }

    @Test func removesTheItemAndAKeychainRefusalSaysSo() async throws {
        let added = try await library.add(CredentialRequest(name: "gh", uses: [Self.api]), value: Self.value)
        try await library.remove(added.id)
        let left = try await library.definitions()
        #expect(store.values.isEmpty && left.isEmpty)
        store.refuses = true
        await #expect(throws: ServiceError.credentialKeychainFailed(String(describing: FakeCredentialStore.Refusal())))
        {
            try await library.definitions()
        }
    }
}
