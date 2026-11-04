import CryptoKit
import Foundation
import OSMatesDomain
import Security
import SwiftASN1
import Synchronization
import Testing
import X509

@testable import OSMatesRemote

@Suite(.timeLimit(.minutes(1))) struct DeviceKeychainTests {
    @Test func aRefusalWithTheDialogsOffNeedsThePersonAndWithOneShownIsTheirNo() {
        // What probe nw-tls-identity got for a rebuilt helper: errSecAuthFailed, CSSMERR_CSP_OPERATION_AUTH_DENIED.
        for status in [errSecAuthFailed, errSecInteractionNotAllowed, -2_147_416_032] {
            #expect(KeychainIdentities.problem(of: status, withDialog: false) == .needsPermission)
            #expect(KeychainIdentities.problem(of: status, withDialog: true) == .denied)
        }
        #expect(KeychainIdentities.problem(of: errSecUserCanceled, withDialog: true) == .needsPermission)
        #expect(KeychainIdentities.problem(of: errSecItemNotFound, withDialog: false) == .missing)
        #expect(KeychainIdentities.problem(of: errSecDecode, withDialog: false) == .unreadable)
    }

    // While the person's dialog shows, no other read starts, and a second dialog doesn't either.
    @Test func noReadStartsWhileThePersonsDialogShows() throws {
        let keychain = DeviceKeychain()
        let (entered, leave, done) = (
            DispatchSemaphore(value: 0), DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)
        )
        let answered = Mutex<Int?>(nil)
        DispatchQueue.global().async {
            let value = try? keychain.withDialog { () -> Int in
                entered.signal()
                leave.wait()
                return 1
            }
            answered.withLock { $0 = value }
            done.signal()
        }
        #expect(entered.wait(timeout: .now() + 10) == .success)
        let reads = Mutex(0)
        #expect(throws: DeviceKeyFailure(.needsPermission)) {
            try keychain.quietly { reads.withLock { $0 += 1 } }
        }
        #expect(throws: DeviceKeyFailure(.needsPermission)) {
            try keychain.withDialog { reads.withLock { $0 += 1 } }
        }
        #expect(reads.withLock { $0 } == 0)
        leave.signal()
        #expect(done.wait(timeout: .now() + 10) == .success)
        #expect(answered.withLock { $0 } == 1)
        #expect(try keychain.quietly { 2 } == 2)
    }

    static func certificate(
        subject: String, issuer: String? = nil, key: Certificate.PrivateKey, signer: Certificate.PrivateKey? = nil,
        notValidAfter: Date = .now.addingTimeInterval(86400)
    ) throws -> SecCertificate {
        let certificate = try Certificate(
            version: .v3, serialNumber: Certificate.SerialNumber(), publicKey: key.publicKey,
            notValidBefore: notValidAfter.addingTimeInterval(-2 * 86400), notValidAfter: notValidAfter,
            issuer: try DistinguishedName { CommonName(issuer ?? subject) },
            subject: try DistinguishedName { CommonName(subject) }, extensions: Certificate.Extensions(),
            issuerPrivateKey: signer ?? key)
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        return try #require(SecCertificateCreateWithData(nil, Data(serializer.serializedBytes) as CFData))
    }

    // A key in memory, which no keychain holds.
    static func key() throws -> SecKey {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        ]
        return try #require(
            SecKeyCreateWithData(
                P256.Signing.PrivateKey().x963Representation as CFData, attributes as CFDictionary, nil))
    }

    static func p256() -> Certificate.PrivateKey {
        Certificate.PrivateKey(P256.Signing.PrivateKey())
    }

    // 2026-11-04: a delete by identity and label took every identity.
    @Test func onlyTheCertificatesAndTheKeyTheHelperMadeAreDeleted() throws {
        let label = KeychainIdentities.label
        let made = try Self.certificate(subject: label, key: Self.p256())
        let expired = try Self.certificate(
            subject: label, key: Self.p256(), notValidAfter: .now.addingTimeInterval(-86400))
        let others = [
            try Self.certificate(subject: "Apple Development: Someone (ABCDE12345)", key: Self.p256()),
            try Self.certificate(subject: label, key: Certificate.PrivateKey(P384.Signing.PrivateKey())),
            try Self.certificate(subject: label, issuer: "Some CA", key: Self.p256(), signer: Self.p256()),
            try Self.certificate(subject: label, key: Self.p256(), signer: Self.p256()),
        ]
        let certificates: [[CFString: Any]] =
            [
                [kSecAttrLabel: label, kSecValueRef: made],
                [kSecAttrLabel: "Developer ID Application: Someone (ABCDE12345)", kSecValueRef: made],
                [kSecValueRef: made],
                [kSecAttrLabel: label, kSecValueRef: try Self.key()],
                [kSecAttrLabel: label, kSecValueRef: expired],
            ] + others.map { [kSecAttrLabel: label, kSecValueRef: $0] }
        let certificatesGoing = KeychainIdentities.owned(certificates: certificates, label: label)
        #expect(
            certificatesGoing.map { SecCertificateCopyData($0) as Data }
                == [made, expired].map {
                    SecCertificateCopyData($0) as Data
                })

        let tag = KeychainIdentities.tag
        let key = try Self.key()
        let keys: [[CFString: Any]] = [
            [kSecAttrLabel: label, kSecAttrApplicationTag: Data("com.apple.other".utf8), kSecValueRef: try Self.key()],
            [kSecAttrLabel: label, kSecValueRef: try Self.key()],
            [kSecAttrApplicationTag: tag, kSecValueRef: try Self.key()],
            [kSecAttrLabel: "Apple Development: Someone", kSecAttrApplicationTag: tag, kSecValueRef: try Self.key()],
            [kSecAttrLabel: label, kSecAttrApplicationTag: tag, kSecValueRef: made],
            [kSecAttrLabel: label, kSecAttrApplicationTag: tag, kSecValueRef: key],
        ]
        let keysGoing = KeychainIdentities.owned(keys: keys, label: label)
        #expect(keysGoing.count == 1 && keysGoing.first === key)
    }
}
