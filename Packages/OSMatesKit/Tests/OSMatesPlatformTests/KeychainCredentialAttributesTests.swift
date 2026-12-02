import Foundation
import OSMatesDomain
import Security
import Testing

@testable import OSMatesPlatform

// What KeychainCredentialStore asks the keychain and reads from its answers; no test here touches a keychain
// (ADR-0160).
@Suite struct KeychainCredentialAttributesTests {
    static let service = KeychainCredentialAttributes.service
    static let definition = CredentialDefinition(
        name: "gh",
        uses: [
            CredentialUse(host: CredentialHost(name: "github.com"), place: .basic),
            CredentialUse(
                host: CredentialHost(name: "api.github.com"), place: .header(field: "Authorization", prefix: "Bearer ")),
        ],
        variable: "GH_TOKEN", createdAt: Date(timeIntervalSince1970: 1_790_000_000))
    static let value = Data("ghp_4f2a9c0e1b7d".utf8)

    // A listing reads attributes and references, never an item's data.
    @Test func listsWithoutReadingAValue() {
        let query = KeychainCredentialAttributes.listing(service: Self.service)
        #expect(query[kSecReturnData] == nil && query[kSecValueData] == nil)
        #expect(query[kSecReturnAttributes] as? Bool == true && query[kSecReturnRef] as? Bool == true)
        #expect(query[kSecAttrService] as? String == "com.osmates.OSMates.credential")
        #expect(query[kSecMatchLimit] as? String == kSecMatchLimitAll as String)
    }

    @Test func addsTheValueAsDataAndTheDefinitionInTheGenericAttribute() throws {
        let item = try KeychainCredentialAttributes.addition(Self.definition, value: Self.value, service: Self.service)
        #expect(item[kSecValueData] as? Data == Self.value)
        #expect(item[kSecAttrAccount] as? String == Self.definition.id.description)
        #expect(item[kSecAttrLabel] as? String == "OSMates credential gh")
        let generic = try #require(item[kSecAttrGeneric] as? Data)
        #expect(!String(decoding: generic, as: UTF8.self).contains("ghp_4f2a9c0e1b7d"))
        var listed = item
        listed[kSecValueData] = nil
        #expect(KeychainCredentialAttributes.definition(from: listed, service: Self.service) == Self.definition)
    }

    @Test func anUpdateCarriesTheValueOnlyWhenOneIsGiven() throws {
        let kept = try KeychainCredentialAttributes.update(Self.definition, value: nil)
        #expect(kept[kSecValueData] == nil && kept[kSecAttrGeneric] is Data)
        let replaced = try KeychainCredentialAttributes.update(Self.definition, value: Self.value)
        #expect(replaced[kSecValueData] as? Data == Self.value)
        #expect(replaced[kSecAttrService] == nil && replaced[kSecAttrAccount] == nil, "the item keeps whose it is")
    }

    @Test func readsOnlyItemsOfItsServiceWhoseDefinitionNamesTheirAccount() throws {
        let generic = try KeychainCredentialAttributes.encoded(Self.definition)
        let account = Self.definition.id.description
        let mine: [CFString: Any] = [kSecAttrService: Self.service, kSecAttrAccount: account, kSecAttrGeneric: generic]
        #expect(KeychainCredentialAttributes.definition(from: mine, service: Self.service) != nil)
        var other = mine
        other[kSecAttrService] = "com.osmates.OSMates.guest-password"
        #expect(KeychainCredentialAttributes.definition(from: other, service: Self.service) == nil)
        var moved = mine
        moved[kSecAttrAccount] = CredentialID().description
        #expect(KeychainCredentialAttributes.definition(from: moved, service: Self.service) == nil)
        var broken = mine
        broken[kSecAttrGeneric] = Data("{".utf8)
        #expect(KeychainCredentialAttributes.definition(from: broken, service: Self.service) == nil)
        var invalid = Self.definition
        invalid.name = "GH"
        var refused = mine
        refused[kSecAttrGeneric] = try KeychainCredentialAttributes.encoded(invalid)
        #expect(KeychainCredentialAttributes.definition(from: refused, service: Self.service) == nil)
    }

    // Found by attributes, then read, changed and deleted by reference alone, whose answer must name the item.
    @Test func actsOnTheItemByItsReferenceAndChecksWhoseDataCameBack() {
        let mine = NSObject()
        let account = Self.definition.id.description
        let items: [[CFString: Any]] = [
            [kSecAttrService: Self.service, kSecAttrAccount: account, kSecValueRef: mine],
            [kSecAttrService: Self.service, kSecAttrAccount: CredentialID().description, kSecValueRef: NSObject()],
            [kSecAttrService: "com.osmates.OSMates.account", kSecAttrAccount: account, kSecValueRef: NSObject()],
            [kSecAttrLabel: "Developer ID Application", kSecValueRef: NSObject()],
        ]
        let owned = KeychainCredentialAttributes.owned(items, service: Self.service, account: account)
        #expect(owned.count == 1 && owned.first === mine)
        let byReference = KeychainCredentialAttributes.byReference(mine)
        #expect(byReference.count == 1 && byReference[kSecValueRef] as AnyObject === mine)
        let reading = KeychainCredentialAttributes.reading(mine)
        #expect(reading[kSecValueRef] as AnyObject === mine && reading[kSecReturnData] as? Bool == true)
        let answer: [CFString: Any] = [
            kSecAttrService: Self.service, kSecAttrAccount: account, kSecValueData: Self.value,
        ]
        #expect(KeychainCredentialAttributes.value(from: answer, service: Self.service, account: account) == Self.value)
        var another = answer
        another[kSecAttrAccount] = "someone-else"
        #expect(KeychainCredentialAttributes.value(from: another, service: Self.service, account: account) == nil)
    }
}
