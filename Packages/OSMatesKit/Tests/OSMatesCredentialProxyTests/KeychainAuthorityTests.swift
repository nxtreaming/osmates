import Foundation
import OSMatesDomain
import Security
import SwiftASN1
import Testing
import X509

@testable import OSMatesCredentialProxy

// With a key made in memory and files in a temporary folder: no test touches a keychain.
@Suite struct KeychainAuthorityTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "authority-\(UUID().uuidString)")
    let gateway = IPAddress("192.168.64.1")!

    func authority(key: MemoryAuthorityKey? = nil, now: Date = .now) throws -> KeychainAuthority {
        KeychainAuthority(folder: folder, key: try key ?? MemoryAuthorityKey(), now: { now })
    }

    func trust(_ leaf: Data, anchor: Data, host: String, at date: Date = .now) -> Bool {
        let certificates = [leaf].compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        guard let anchor = SecCertificateCreateWithData(nil, anchor as CFData) else { return false }
        var trust: SecTrust?
        guard
            SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateSSL(true, host as CFString), &trust)
                == errSecSuccess,
            let trust
        else { return false }
        SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        SecTrustSetVerifyDate(trust, date as CFDate)
        // The revocation list's address is the gateway's, which no test serves.
        SecTrustSetNetworkFetchAllowed(trust, false)
        return SecTrustEvaluateWithError(trust, nil)
    }

    @Test func makesASelfSignedAuthorityWithPathLengthZero() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let loaded = try authority().load()
        let certificate = try Certificate(derEncoded: Array(loaded.certificate))
        #expect(certificate.issuer == certificate.subject)
        #expect(try certificate.extensions.basicConstraints == .isCertificateAuthority(maxPathLength: 0))
        #expect(try certificate.extensions.keyUsage?.keyCertSign == true)
        #expect(try certificate.extensions.keyUsage?.cRLSign == true)
        #expect(certificate.publicKey.isValidSignature(certificate.signature, for: certificate))
        #expect(certificate.notValidAfter.timeIntervalSince(certificate.notValidBefore) > 9 * 365 * 86400)
        #expect(SecCertificateCreateWithData(nil, loaded.certificate as CFData) != nil)
    }

    @Test func issuesLeavesTrustedForEachGrantedHostOnly() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try authority()
        let loaded = try store.load()
        let leaf = try store.leaf(
            for: ["api.example.com", "github.com"], gateway: gateway, lifetime: 30 * 24 * 60 * 60)
        #expect(trust(leaf.certificate, anchor: loaded.certificate, host: "api.example.com"))
        #expect(trust(leaf.certificate, anchor: loaded.certificate, host: "github.com"))
        #expect(!trust(leaf.certificate, anchor: loaded.certificate, host: "example.org"))
        let parsed = try Certificate(derEncoded: Array(leaf.certificate))
        #expect(try parsed.extensions.extendedKeyUsage?.contains(.serverAuth) == true)
        #expect(try parsed.extensions.basicConstraints == .notCertificateAuthority)
        #expect(
            try parsed.extensions.subjectAlternativeNames.map(Array.init)
                == [.dnsName("api.example.com"), .dnsName("github.com")])
        let lifetime = parsed.notValidAfter.timeIntervalSince(.now)
        #expect(lifetime > 29 * 86400 && lifetime <= 30 * 86400 + 1)
        #expect(parsed.notValidAfter.timeIntervalSince(parsed.notValidBefore) < 825 * 86400)
        let identifier = try #require(try parsed.extensions.authorityKeyIdentifier?.keyIdentifier)
        #expect(identifier == loaded.keyIdentifier)
    }

    @Test func aLeafNamesTheRevocationListOnTheGateway() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let leaf = try authority().leaf(for: ["api.example.com"], gateway: gateway, lifetime: 86400)
        let parsed = try Certificate(derEncoded: Array(leaf.certificate))
        let points = try #require(parsed.extensions[oid: KeychainAuthority.distributionPointsOID])
        #expect(!points.critical)
        let text = String(decoding: points.value, as: UTF8.self)
        #expect(text.contains("http://192.168.64.1:49152/osmates/authority.crl"))
        // SEQUENCE { SEQUENCE { [0] { [0] { [6] uri } } } }
        let root = try DER.parse(points.value)
        guard case .constructed(let points) = root.content, let point = points.first(where: { _ in true }),
            case .constructed(let names) = point.content, let name = names.first(where: { _ in true }),
            name.identifier == ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific),
            case .constructed(let full) = name.content, let fullName = full.first(where: { _ in true }),
            fullName.identifier == ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific),
            case .constructed(let generals) = fullName.content, let uri = generals.first(where: { _ in true })
        else {
            Issue.record("the distribution point does not read")
            return
        }
        #expect(uri.identifier == ASN1Identifier(tagWithNumber: 6, tagClass: .contextSpecific))
        #expect(
            try GeneralName(derEncoded: uri)
                == .uniformResourceIdentifier("http://192.168.64.1:49152/osmates/authority.crl"))
        let v6 = try authority().leaf(for: ["api.example.com"], gateway: IPAddress("fd00::1")!, lifetime: 86400)
        #expect(
            String(decoding: v6.certificate, as: UTF8.self).contains("http://[fd00::1]:49152/osmates/authority.crl"))
    }

    @Test func theRevocationListIsSignedByTheAuthority() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = try MemoryAuthorityKey()
        let loaded = try authority(key: key).load()
        let parts = try RevocationList.parts(of: loaded.revocationList)
        let issuer = try Certificate(derEncoded: Array(loaded.certificate))
        #expect(parts.issuer == (try RevocationList.name(issuer.subject)))
        #expect(parts.number == 1)
        let publicKey = try #require(SecKeyCopyPublicKey(try key.key()))
        #expect(
            SecKeyVerifySignature(
                publicKey, .ecdsaSignatureMessageX962SHA256, Data(parts.tbs) as CFData, Data(parts.signature) as CFData,
                nil))
        #expect(RevocationList.verified(loaded.revocationList, issuer: issuer, key: try key.key()) != nil)
        let other = try MemoryAuthorityKey()
        #expect(RevocationList.verified(loaded.revocationList, issuer: issuer, key: try other.key()) == nil)
    }

    @Test func keepsItsFilesWhileTheyNameTheKey() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = try MemoryAuthorityKey()
        let first = try authority(key: key).load()
        let again = try authority(key: key).load()
        #expect(again.certificate == first.certificate)
        #expect(again.revocationList == first.revocationList)
    }

    @Test func refusesACertificateFileOfAnotherKey() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let mine = try MemoryAuthorityKey()
        _ = try authority(key: try MemoryAuthorityKey()).load()
        let replaced = try Data(contentsOf: folder.appending(path: "authority.cer"))
        let loaded = try authority(key: mine).load()
        #expect(loaded.certificate != replaced)
        let certificate = try Certificate(derEncoded: Array(loaded.certificate))
        #expect(certificate.publicKey == (try Certificate.PrivateKey(try mine.key())).publicKey)
        #expect(try RevocationList.parts(of: loaded.revocationList).number == 2)
    }

    // A certificate made again within a year of its end moves the list's next update to its own end.
    @Test func makesTheListAgainWithACertificateMadeAgain() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = try MemoryAuthorityKey()
        let first = try authority(key: key).load()
        let renewed = try authority(key: key, now: .now.addingTimeInterval(KeychainAuthority.lifetime - 180 * 86400))
            .load()
        #expect(renewed.certificate != first.certificate)
        let certificate = try Certificate(derEncoded: Array(renewed.certificate))
        var end = DER.Serializer()
        try RevocationList.time(certificate.notValidAfter, &end)
        let parts = try RevocationList.parts(of: renewed.revocationList)
        #expect(parts.nextUpdate == end.serializedBytes)
        #expect(parts.number == 2)
        #expect(RevocationList.verified(first.revocationList, issuer: certificate, key: try key.key()) == nil)
    }

    @Test func pairsALeafWithItsKey() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let leaf = try authority().leaf(for: ["api.example.com"], gateway: gateway, lifetime: 86400)
        var certificate: SecCertificate?
        #expect(SecIdentityCopyCertificate(leaf.secIdentity, &certificate) == errSecSuccess)
        #expect(certificate.map { SecCertificateCopyData($0) as Data } == leaf.certificate)
        var key: SecKey?
        #expect(SecIdentityCopyPrivateKey(leaf.secIdentity, &key) == errSecSuccess)
    }
}
