import Foundation
import OSMatesApplication
import OSMatesTesting
import Security
import Testing

@testable import OSMatesPlatform

// What KeychainSecretStore asks the keychain and reads from its answers; no test here touches a keychain.
@Suite struct KeychainSecretStoreTests {
    static let service = "com.osmates.OSMates.account"

    @Test func deletesOnlyTheItemsOfItsServiceAndAccount() {
        let mine = NSObject()
        let items: [[CFString: Any]] = [
            [kSecAttrService: "com.osmates.OSMates.beta", kSecAttrAccount: "token", kSecValueRef: mine],
            [kSecAttrService: "com.osmates.OSMates.beta", kSecAttrAccount: "other", kSecValueRef: NSObject()],
            [kSecAttrService: "com.example", kSecAttrAccount: "token", kSecValueRef: NSObject()],
            [kSecAttrLabel: "Developer ID Application", kSecValueRef: NSObject()],
            [kSecAttrService: "com.osmates.OSMates.beta", kSecAttrAccount: "token"],
        ]

        let owned = KeychainSecretStore.owned(items, service: "com.osmates.OSMates.beta", key: "token")

        #expect(owned.count == 1 && owned.first === mine)
    }

    @Test func deletesAndChangesByTheReferenceAlone() {
        let item = NSObject()

        let query = KeychainSecretStore.byReference(item)

        #expect(query.count == 1)
        #expect(query[kSecValueRef] as AnyObject === item)
    }

    // A replacement changes the data alone, so the item keeps its attributes and its access list.
    @Test func aReplacementChangesOnlyTheData() {
        let change = KeychainSecretStore.change(to: Data("rotated".utf8))

        #expect(change.count == 1)
        #expect(change[kSecValueData] as? Data == Data("rotated".utf8))
    }

    @Test func anAdditionIsOneGenericPasswordOfTheServiceAndAccount() {
        let addition = KeychainSecretStore.addition(Data("s".utf8), service: Self.service, key: "refresh-token")

        #expect(Set(addition.keys) == [kSecClass, kSecAttrService, kSecAttrAccount, kSecValueData])
        #expect(addition[kSecClass] as? String == kSecClassGenericPassword as String)
        #expect(addition[kSecAttrService] as? String == Self.service)
        #expect(addition[kSecAttrAccount] as? String == "refresh-token")
    }

    // A quiet search skips an item the keychain would ask about instead of showing a dialog, and reads no data.
    @Test func aQuietSearchShowsNoDialogAndReadsNoData() {
        let quiet = KeychainSecretStore.search(service: Self.service, key: "refresh-token", quiet: true)
        let asking = KeychainSecretStore.search(service: Self.service, key: "refresh-token", quiet: false)

        #expect(quiet[kSecUseAuthenticationUI] as? String == kSecUseAuthenticationUISkip as String)
        #expect(asking[kSecUseAuthenticationUI] == nil)
        for query in [quiet, asking] {
            #expect(query[kSecClass] as? String == kSecClassGenericPassword as String)
            #expect(query[kSecReturnRef] as? Bool == true && query[kSecReturnAttributes] as? Bool == true)
            #expect(query[kSecReturnData] == nil)
            #expect(query[kSecMatchLimit] as? String == kSecMatchLimitAll as String)
        }
    }

    @Test func aReadGoesByTheReferenceTheSearchFound() {
        let item = NSObject()

        let quiet = KeychainSecretStore.reading(item, quiet: true)
        let asking = KeychainSecretStore.reading(item, quiet: false)

        #expect(quiet[kSecValueRef] as AnyObject === item && quiet[kSecReturnData] as? Bool == true)
        #expect(quiet[kSecUseAuthenticationUI] as? String == kSecUseAuthenticationUISkip as String)
        #expect(asking[kSecUseAuthenticationUI] == nil)
        #expect(quiet[kSecAttrService] == nil && quiet[kSecAttrAccount] == nil)
    }

    // The login keychain may answer with another item than the one asked for (2026-11-04).
    @Test func aReadTakesOnlyTheItemOfItsServiceAndAccount() {
        let data = Data("secret".utf8)
        let answer: [CFString: Any] = [
            kSecAttrService: Self.service, kSecAttrAccount: "refresh-token", kSecValueData: data,
        ]
        var other = answer
        other[kSecAttrService] = "com.example"
        var otherKey = answer
        otherKey[kSecAttrAccount] = "guest"

        #expect(KeychainSecretStore.value(from: answer, service: Self.service, key: "refresh-token") == data)
        #expect(KeychainSecretStore.value(from: other, service: Self.service, key: "refresh-token") == nil)
        #expect(KeychainSecretStore.value(from: otherKey, service: Self.service, key: "refresh-token") == nil)
    }

    // The port's contract, through the fake that stands in for the keychain.
    @Test func aReplacementKeepsOneSecretAndALockedKeychainSaysSo() throws {
        let store = FakeSecretStore()
        let secrets: any ReplaceableSecretStore = store

        try secrets.replaceSecret("first", for: "refresh-token")
        try secrets.replaceSecret("second", for: "refresh-token")

        #expect(try secrets.secret(for: "refresh-token") == "second")
        #expect(store.keys == ["refresh-token"] && store.replaced == 2)
        store.isLocked = true
        #expect(throws: SecretLocked(key: "refresh-token")) { try secrets.replaceSecret("third", for: "refresh-token") }
        #expect(throws: SecretLocked(key: "refresh-token")) { try secrets.secret(for: "refresh-token") }
        store.isLocked = false
        #expect(try secrets.secret(for: "refresh-token") == "second")
    }

    // Only the caller that stored the secret can tell a skipped item from none.
    @Test func aSkippedSecretReadsAsNoneAndStays() throws {
        let store = FakeSecretStore()
        let secrets: any ReplaceableSecretStore = store
        try secrets.replaceSecret("first", for: "refresh-token")
        store.skipsSecrets = true

        #expect(try secrets.secret(for: "refresh-token") == nil)
        try secrets.removeSecret(for: "refresh-token")
        #expect(throws: SecretLocked(key: "refresh-token")) {
            try secrets.replaceSecret("second", for: "refresh-token")
        }

        store.skipsSecrets = false
        #expect(try secrets.secret(for: "refresh-token") == "first")
        #expect(store.replaced == 1)
    }
}
