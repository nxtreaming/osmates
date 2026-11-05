import Foundation
import Security
import Testing

@testable import OSMatesPlatform

// What KeychainSecretStore deletes, read from the attributes a search returns; no test here touches a keychain.
@Suite struct KeychainSecretStoreTests {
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

    @Test func deletesByTheReferenceAlone() {
        let item = NSObject()

        let query = KeychainSecretStore.deletion(of: item)

        #expect(query.count == 1)
        #expect(query[kSecValueRef] as AnyObject === item)
    }
}
