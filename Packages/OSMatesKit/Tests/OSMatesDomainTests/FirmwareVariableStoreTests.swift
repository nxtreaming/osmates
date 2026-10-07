import CryptoKit
import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct FirmwareVariableStoreTests {
    static let global = SecureBoot.globalVariable
    static let storeStart = 72 + 28

    // A firmware volume of two 4 KiB blocks whose first holds an empty authenticated variable store, as EDK2
    // formats one; the second stands for the blocks the firmware keeps for its own writes.
    static func blank() -> Data {
        var volume = Data(count: 16)
        volume.append(UUID(uuidString: "FFF12B8D-7696-4C8B-A985-2747075B4F50")!.efi)
        volume.append(little: UInt64(0x2000))
        volume.append(Data("_FVH".utf8))
        volume.append(little: UInt32(0x0004_FEFF))
        volume.append(little: UInt16(72))
        volume.append(Data(count: 5))
        volume.append(2)
        for (blocks, length) in [(UInt32(2), UInt32(0x1000)), (0, 0)] {
            volume.append(little: blocks)
            volume.append(little: length)
        }
        volume.append(UUID(uuidString: "AAF32C78-947B-439A-A180-2E144EC37792")!.efi)
        volume.append(little: UInt32(0x1000 - 72))
        volume.append(contentsOf: [0x5A, 0xFE])
        volume.append(Data(count: 6))
        volume.append(Data(repeating: 0xFF, count: 0x1000 - volume.count))
        return volume + Data(repeating: 0xA5, count: 0x1000)
    }

    static func variable(_ name: String, _ data: [UInt8], attributes: UInt32 = 0x7) -> FirmwareVariableStore.Variable {
        FirmwareVariableStore.Variable(name: name, vendor: global, attributes: attributes, data: Data(data))
    }

    @Test func readsABlankStoreAndWritesItBackUnchanged() throws {
        let store = try FirmwareVariableStore(image: Self.blank())
        #expect(store.variables.isEmpty)
        #expect(try store.image() == Self.blank())
    }

    @Test func writesVariablesAsEDK2LaysThemOut() throws {
        var store = try FirmwareVariableStore(image: Self.blank())
        store.set(Self.variable("Timeout", [3, 0]))
        store.set(Self.variable("Lang", [0x65, 0x6E, 0x67]))
        let image = try store.image()

        // StartId, state, attributes, no counter, time or key index, then the sizes of the name and the data.
        let header = image.subdata(in: Self.storeStart..<Self.storeStart + 44)
        #expect(Array(header[..<8]) == [0xAA, 0x55, 0x3F, 0, 0x07, 0, 0, 0])
        #expect(header[8..<36].allSatisfy { $0 == 0 })
        #expect(Array(header[36...]) == [16, 0, 0, 0, 2, 0, 0, 0])
        #expect(image.subdata(in: Self.storeStart + 44..<Self.storeStart + 60) == Self.global.efi)
        let name = Data("Timeout\0".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        #expect(image.subdata(in: Self.storeStart + 60..<Self.storeStart + 78) == name + Data([3, 0]))
        // The next variable starts on a 4-byte boundary, after erased bytes.
        #expect(Array(image[Self.storeStart + 78..<Self.storeStart + 82]) == [0xFF, 0xFF, 0xAA, 0x55])
        let end = Self.storeStart + 80 + 60 + 10 + 3
        #expect(image[(end + 3) & ~3..<0x1000].allSatisfy { $0 == 0xFF })
        #expect(image[0x1000...].allSatisfy { $0 == 0xA5 }, "the other blocks are as they were")
        #expect(image[..<Self.storeStart] == Self.blank()[..<Self.storeStart])

        let read = try FirmwareVariableStore(image: image)
        #expect(read.variables == store.variables)
        #expect(read["Lang", Self.global]?.data == Data([0x65, 0x6E, 0x67]))
    }

    @Test func replacesAVariableInPlaceAndDropsDeletedOnes() throws {
        var store = try FirmwareVariableStore(image: Self.blank())
        store.set(Self.variable("BootOrder", [0, 0]))
        store.set(Self.variable("Timeout", [3, 0]))
        store.set(Self.variable("BootOrder", [1, 0, 0, 0]))
        #expect(store.variables.map(\.name) == ["BootOrder", "Timeout"])

        // The firmware deletes a variable by clearing bits of its state.
        var image = try store.image()
        image[Self.storeStart + 2] = 0x3C
        let read = try FirmwareVariableStore(image: image)
        #expect(read.variables.map(\.name) == ["Timeout"])
        let compacted = try read.image()
        #expect(compacted.subdata(in: Self.storeStart + 60..<Self.storeStart + 76).starts(with: [0x54, 0]), "Timeout")
    }

    @Test func refusesWhatIsNotAHealthyStoreOrDoesNotFit() throws {
        #expect(throws: FirmwareVariableStoreError.notAVariableVolume) {
            try FirmwareVariableStore(image: Data(count: 0x2000))
        }
        var unformatted = Self.blank()
        unformatted[72 + 20] = 0xFF
        #expect(throws: FirmwareVariableStoreError.notAnAuthenticatedStore) {
            try FirmwareVariableStore(image: unformatted)
        }
        var damaged = Self.blank()
        damaged.replaceSubrange(Self.storeStart..<Self.storeStart + 2, with: [0xAA, 0x55])
        #expect(throws: FirmwareVariableStoreError.damaged(Self.storeStart)) {
            try FirmwareVariableStore(image: damaged)
        }
        var store = try FirmwareVariableStore(image: Self.blank())
        store.set(Self.variable("db", [UInt8](repeating: 0, count: 0x1000)))
        #expect(throws: FirmwareVariableStoreError.self) { try store.image() }
    }

    @Test func enrollsThePlatformKeyAndMicrosoftsCertificates() throws {
        var store = try FirmwareVariableStore(image: Self.blank())
        store.set(Self.variable("PK", [1, 2, 3], attributes: 0x27))
        store.set(
            FirmwareVariableStore.Variable(
                name: "SecureBootEnable", vendor: UUID(uuidString: "F0A30BC7-AF08-4556-99C4-001009C93A44")!,
                attributes: 0x3, data: Data([1])))
        let platformKey = Data([0x30, 0x82, 0x01, 0x00] + [UInt8](repeating: 7, count: 256))

        store.enrollSecureBoot(platformKey: platformKey, at: Date(timeIntervalSince1970: 1_791_460_800))
        // The store of this test is too small for the certificates; the variables are what counts here.
        #expect(store.variables.map(\.name) == ["PK", "SecureBootEnable", "db", "KEK"])
        #expect(store.variables[1].data == Data([1]))
        let digests = { (variable: FirmwareVariableStore.Variable?) in
            SecureBoot.certificates(in: variable?.data ?? Data()).map {
                SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined()
            }
        }
        #expect(SecureBoot.certificates(in: store["PK", Self.global]?.data ?? Data()) == [platformKey])
        #expect(digests(store["KEK", Self.global]) == SecureBoot.keyExchangeKeys.map(\.sha256))
        #expect(digests(store["db", SecureBoot.imageSecurityDatabase]) == SecureBoot.signatureDatabase.map(\.sha256))
        for variable in store.variables where variable.name != "SecureBootEnable" {
            #expect(variable.attributes == 0x27, "non-volatile, for boot and run time, with time-based authentication")
            // 12:00:00 on 8 October 2026, UTC.
            #expect(Array(variable.timestamp) == [0xEA, 0x07, 10, 8, 12, 0, 0] + [UInt8](repeating: 0, count: 9))
        }

        // The signature list of the platform key: the X.509 type, the sizes, no header, and OSMates as the owner.
        let list = try #require(store["PK", Self.global]?.data)
        #expect(list.prefix(16) == UUID(uuidString: "A5C059A1-94E4-4AA7-87B5-AB155C2BF072")!.efi)
        #expect(Array(list[16..<28]) == [0x30, 0x01, 0, 0, 0, 0, 0, 0, 0x14, 0x01, 0, 0], "304, 0 and 276 bytes")
        #expect(list.subdata(in: 28..<44) == UUID(uuidString: "86FCE729-3A3C-47FB-B108-53D0534B50F0")!.efi)
    }

    @Test func trustsTheCertificatesMicrosoftPublishes() {
        let all = SecureBoot.keyExchangeKeys + SecureBoot.signatureDatabase
        #expect(
            all.map(\.name) == [
                "Microsoft Corporation KEK CA 2011", "Microsoft Corporation KEK 2K CA 2023",
                "Microsoft Windows Production PCA 2011", "Microsoft Corporation UEFI CA 2011", "Windows UEFI CA 2023",
                "Microsoft UEFI CA 2023",
            ])
        for certificate in all {
            let digest = SHA256.hash(data: certificate.der).map { String(format: "%02x", $0) }.joined()
            #expect(digest == certificate.sha256, "\(certificate.name)")
            // Its name is in the certificate, as ASCII.
            #expect(certificate.der.range(of: Data(certificate.name.utf8)) != nil, "\(certificate.name)")
        }
    }
}
