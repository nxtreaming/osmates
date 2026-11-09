import Foundation
import Network
import OSMatesDomain
import Security
import SwiftASN1
import Synchronization
import X509

// Where the authority's private key lives: the login keychain, or memory for tests.
public protocol AuthorityKeySource: Sendable {
    // The P-256 private key, made on the first call when there is none.
    func key() throws -> SecKey
}

public struct AuthorityFailure: Error, Hashable, Sendable, CustomStringConvertible {
    public var description: String

    public init(_ description: String) {
        self.description = description
    }
}

// The authority's key in the login keychain: P-256, permanent and not extractable (ADR-0160 point 6). The login keychain
// may ignore a query's attributes (2026-11-04), so each key is checked by its tag and label. Nothing here deletes.
public struct KeychainAuthorityKey: AuthorityKeySource {
    public static let tag = Data("com.osmates.OSMates.credential-authority".utf8)
    public static let label = "OSMates credential authority"

    public init() {}

    public func key() throws -> SecKey {
        if let found = try find() { return found }
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
            kSecPrivateKeyAttrs: [
                kSecAttrIsPermanent: true, kSecAttrIsExtractable: false, kSecAttrApplicationTag: Self.tag,
                kSecAttrLabel: Self.label,
            ],
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            let reason = error.map { String(describing: $0.takeRetainedValue()) } ?? "no reason given"
            throw AuthorityFailure("The login keychain did not make the authority's key: \(reason)")
        }
        return key
    }

    private func find() throws -> SecKey? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey, kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecReturnRef: true,
            kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll,
        ]
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        guard status != errSecItemNotFound else { return nil }
        guard status == errSecSuccess, let items = found as? [[CFString: Any]] else {
            throw AuthorityFailure("The login keychain did not list its keys (\(status)).")
        }
        return Self.owned(items)
    }

    // The tag and the label both, a private P-256 key.
    static func owned(_ items: [[CFString: Any]]) -> SecKey? {
        for item in items {
            guard item[kSecAttrApplicationTag] as? Data == tag, item[kSecAttrLabel] as? String == label,
                let reference = item[kSecValueRef], CFGetTypeID(reference as CFTypeRef) == SecKeyGetTypeID()
            else { continue }
            let key = unsafeDowncast(reference as CFTypeRef, to: SecKey.self)
            guard let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
                attributes[kSecAttrKeyType] as? String == kSecAttrKeyTypeECSECPrimeRandom as String,
                attributes[kSecAttrKeySizeInBits] as? Int == 256
            else { continue }
            return key
        }
        return nil
    }
}

// A key made in memory once, for tests and probes.
public final class MemoryAuthorityKey: AuthorityKeySource, @unchecked Sendable {
    private let made: SecKey

    public init() throws {
        made = try MemoryAuthorityKey.make()
    }

    public func key() throws -> SecKey { made }

    static func make() throws -> SecKey {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw AuthorityFailure("No P-256 key could be made: \(String(describing: error?.takeRetainedValue()))")
        }
        return key
    }
}

// One authority for the Mac's user: a self-signed P-256 certificate authority with path length 0, valid 10 years, and
// its empty revocation list, both files in Application Support checked against the key at load. Each machine's
// listener gets a leaf for its hosts with a key made in memory, 30 days of validity and the revocation list's address
// on the gateway (ADR-0160 point 6, RFC 5280).
public final class KeychainAuthority: @unchecked Sendable {
    public static let subject = "OSMates credential authority"
    static let lifetime: TimeInterval = 10 * 365 * 24 * 60 * 60
    // A certificate that ends within a year is made again with the same key.
    static let renewal: TimeInterval = 365 * 24 * 60 * 60
    static let certificateFile = "authority.cer"
    static let revocationFile = "authority.crl"

    public struct Loaded: @unchecked Sendable {
        public var certificate: Data
        public var revocationList: Data
        let parsed: Certificate
        let secCertificate: SecCertificate
        let key: SecKey
        let keyIdentifier: ArraySlice<UInt8>
    }

    public struct Leaf: @unchecked Sendable {
        public var certificate: Data
        public var notAfter: Date
        public let identity: sec_identity_t
        public let secIdentity: SecIdentity
    }

    private let folder: URL
    private let source: any AuthorityKeySource
    private let now: @Sendable () -> Date
    private let loaded = Mutex<Loaded?>(nil)

    public init(folder: URL, key: any AuthorityKeySource, now: @escaping @Sendable () -> Date = { .now }) {
        self.folder = folder
        self.source = key
        self.now = now
    }

    // The files as they are when they still name the key, made again otherwise.
    public func load() throws -> Loaded {
        if let loaded = loaded.withLock({ $0 }) { return loaded }
        let key = try source.key()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let certificateURL = folder.appending(path: Self.certificateFile)
        let revocationURL = folder.appending(path: Self.revocationFile)
        let signer = try Certificate.PrivateKey(key)
        let date = now()
        var certificate = (try? Data(contentsOf: certificateURL)).flatMap {
            Self.authority($0, of: signer.publicKey, at: date)
        }
        if certificate == nil {
            let made = try Self.makeAuthority(signer: signer, at: date)
            try made.der.write(to: certificateURL, options: .atomic)
            certificate = made
        }
        guard let certificate, let secCertificate = SecCertificateCreateWithData(nil, certificate.der as CFData) else {
            throw AuthorityFailure("The authority's certificate does not read.")
        }
        let identifier =
            (try? certificate.parsed.extensions.subjectKeyIdentifier)?.keyIdentifier
            ?? SubjectKeyIdentifier(hash: signer.publicKey).keyIdentifier
        let existing = try? Data(contentsOf: revocationURL)
        var revocationList = existing.flatMap {
            RevocationList.verified($0, issuer: certificate.parsed, key: key)
        }
        if revocationList == nil {
            let number = existing.flatMap(RevocationList.number).map { $0 + 1 } ?? 1
            let made = try RevocationList.make(
                issuer: certificate.parsed, keyIdentifier: identifier, number: number, at: date, key: key)
            try made.write(to: revocationURL, options: .atomic)
            revocationList = made
        }
        let result = Loaded(
            certificate: certificate.der, revocationList: revocationList ?? Data(), parsed: certificate.parsed,
            secCertificate: secCertificate, key: key, keyIdentifier: identifier)
        self.loaded.withLock { $0 = result }
        return result
    }

    // A leaf for `hosts`, the first its subject, whose revocation list is on `gateway`.
    public func leaf(for hosts: [String], gateway: OSMatesDomain.IPAddress, lifetime: TimeInterval) throws -> Leaf {
        guard let first = hosts.first else { throw AuthorityFailure("A leaf names at least one host.") }
        let authority = try load()
        let key = try MemoryAuthorityKey.make()
        let leafSigner = try Certificate.PrivateKey(key)
        let date = now()
        let distribution = try Self.distributionPoint(CredentialRoutes.revocationURL(gateway: gateway))
        let certificate: Certificate
        do {
            certificate = try Certificate(
                version: .v3, serialNumber: Certificate.SerialNumber(), publicKey: leafSigner.publicKey,
                notValidBefore: date.addingTimeInterval(-60 * 60), notValidAfter: date.addingTimeInterval(lifetime),
                issuer: authority.parsed.subject, subject: try DistinguishedName { CommonName(first) },
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: try Certificate.Extensions {
                    Critical(BasicConstraints.notCertificateAuthority)
                    Critical(KeyUsage(digitalSignature: true))
                    try ExtendedKeyUsage([.serverAuth])
                    SubjectAlternativeNames(hosts.map { GeneralName.dnsName($0) })
                    SubjectKeyIdentifier(hash: leafSigner.publicKey)
                    AuthorityKeyIdentifier(keyIdentifier: authority.keyIdentifier)
                    distribution
                },
                issuerPrivateKey: try Certificate.PrivateKey(authority.key))
        } catch {
            throw AuthorityFailure("The leaf could not be made: \(error)")
        }
        let der = try Self.der(certificate)
        guard let secCertificate = SecCertificateCreateWithData(nil, der as CFData),
            let identity = SecIdentityCreate(nil, secCertificate, key),
            let chained = sec_identity_create_with_certificates(
                identity, [secCertificate, authority.secCertificate] as CFArray)
        else { throw AuthorityFailure("The leaf and its key do not make an identity.") }
        return Leaf(certificate: der, notAfter: certificate.notValidAfter, identity: chained, secIdentity: identity)
    }

    // MARK: - Making

    struct Made {
        var der: Data
        var parsed: Certificate
    }

    static func makeAuthority(signer: Certificate.PrivateKey, at date: Date) throws -> Made {
        let name = try DistinguishedName { CommonName(subject) }
        let certificate = try Certificate(
            version: .v3, serialNumber: Certificate.SerialNumber(), publicKey: signer.publicKey,
            notValidBefore: date.addingTimeInterval(-60 * 60), notValidAfter: date.addingTimeInterval(lifetime),
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                Critical(KeyUsage(digitalSignature: true, keyCertSign: true, cRLSign: true))
                SubjectKeyIdentifier(hash: signer.publicKey)
            },
            issuerPrivateKey: signer)
        return Made(der: try der(certificate), parsed: certificate)
    }

    // The file's certificate if it is the authority of this key, self-signed and not ending within a year.
    static func authority(_ der: Data, of key: Certificate.PublicKey, at date: Date) -> Made? {
        guard let parsed = try? Certificate(derEncoded: Array(der)), parsed.publicKey == key,
            parsed.issuer == parsed.subject, key.isValidSignature(parsed.signature, for: parsed),
            parsed.notValidBefore <= date, parsed.notValidAfter > date.addingTimeInterval(renewal),
            (try? parsed.extensions.basicConstraints) == .isCertificateAuthority(maxPathLength: 0)
        else { return nil }
        return Made(der: der, parsed: parsed)
    }

    static func der(_ certificate: Certificate) throws -> Data {
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        return Data(serializer.serializedBytes)
    }

    // cRLDistributionPoints with one full name, the URI (RFC 5280 4.2.1.13).
    static func distributionPoint(_ uri: String) throws -> Certificate.Extension {
        var serializer = DER.Serializer()
        try serializer.appendConstructedNode(identifier: .sequence) { points in
            try points.appendConstructedNode(identifier: .sequence) { point in
                try point.appendConstructedNode(
                    identifier: ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific)
                ) {
                    name in
                    try name.appendConstructedNode(
                        identifier: ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific)
                    ) { full in
                        try full.serialize(GeneralName.uniformResourceIdentifier(uri))
                    }
                }
            }
        }
        return Certificate.Extension(
            oid: distributionPointsOID, critical: false, value: serializer.serializedBytes[...])
    }

    static let distributionPointsOID: ASN1ObjectIdentifier = [2, 5, 29, 31]
}

// An empty v2 CRL with the authority key identifier and a CRL number, signed by the authority's key (RFC 5280 5),
// built with swift-asn1: swift-certificates has no CRL type.
enum RevocationList {
    static let numberOID: ASN1ObjectIdentifier = [2, 5, 29, 20]
    static let ecdsaWithSHA256: ASN1ObjectIdentifier = [1, 2, 840, 10045, 4, 3, 2]

    static func make(
        issuer: Certificate, keyIdentifier: ArraySlice<UInt8>, number: Int, at date: Date, key: SecKey
    ) throws -> Data {
        let tbs = try tbsCertList(
            issuer: issuer.subject, keyIdentifier: keyIdentifier, number: number, thisUpdate: date,
            nextUpdate: issuer.notValidAfter)
        var error: Unmanaged<CFError>?
        guard
            let signature = SecKeyCreateSignature(
                key, .ecdsaSignatureMessageX962SHA256, Data(tbs) as CFData, &error) as Data?
        else {
            throw AuthorityFailure(
                "The authority's key did not sign its revocation list: \(String(describing: error?.takeRetainedValue()))"
            )
        }
        var serializer = DER.Serializer()
        try serializer.appendConstructedNode(identifier: .sequence) { list in
            list.serializeRawBytes(tbs)
            try algorithm(&list)
            try list.serialize(ASN1BitString(bytes: Array(signature)[...]))
        }
        return Data(serializer.serializedBytes)
    }

    static func tbsCertList(
        issuer: DistinguishedName, keyIdentifier: ArraySlice<UInt8>, number: Int, thisUpdate: Date, nextUpdate: Date
    ) throws -> [UInt8] {
        var serializer = DER.Serializer()
        try serializer.appendConstructedNode(identifier: .sequence) { tbs in
            try tbs.serialize(1)
            try algorithm(&tbs)
            try issuer.serialize(into: &tbs)
            try time(thisUpdate, &tbs)
            try time(nextUpdate, &tbs)
            try tbs.appendConstructedNode(identifier: ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific)) {
                explicit in
                try explicit.appendConstructedNode(identifier: .sequence) { extensions in
                    try extensions.serialize(
                        try Certificate.Extension(AuthorityKeyIdentifier(keyIdentifier: keyIdentifier), critical: false)
                    )
                    var value = DER.Serializer()
                    try value.serialize(number)
                    try extensions.serialize(
                        Certificate.Extension(oid: numberOID, critical: false, value: value.serializedBytes[...]))
                }
            }
        }
        return serializer.serializedBytes
    }

    static func algorithm(_ serializer: inout DER.Serializer) throws {
        try serializer.appendConstructedNode(identifier: .sequence) { identifier in
            try identifier.serialize(ecdsaWithSHA256)
        }
    }

    // UTCTime through 2049, GeneralizedTime after (RFC 5280 5.1.2.4).
    static func time(_ date: Date, _ serializer: inout DER.Serializer) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day, let hours = parts.hour,
            let minutes = parts.minute, let seconds = parts.second
        else { throw AuthorityFailure("A date has no parts.") }
        if year < 2050 {
            try serializer.serialize(
                UTCTime(year: year, month: month, day: day, hours: hours, minutes: minutes, seconds: seconds))
        } else {
            try serializer.serialize(
                GeneralizedTime(
                    year: year, month: month, day: day, hours: hours, minutes: minutes, seconds: seconds,
                    fractionalSeconds: 0))
        }
    }

    // Its issuer's subject, a next update at the issuer's end, which a certificate made again moves, and a signature
    // by the key's public half over its TBSCertList.
    static func verified(_ der: Data, issuer: Certificate, key: SecKey) -> Data? {
        var end = DER.Serializer()
        guard let parts = try? parts(of: der), let subject = try? name(issuer.subject), parts.issuer == subject,
            (try? time(issuer.notValidAfter, &end)) != nil, parts.nextUpdate == end.serializedBytes,
            let publicKey = SecKeyCopyPublicKey(key),
            SecKeyVerifySignature(
                publicKey, .ecdsaSignatureMessageX962SHA256, Data(parts.tbs) as CFData, Data(parts.signature) as CFData,
                nil)
        else { return nil }
        return der
    }

    static func number(_ der: Data) -> Int? {
        try? parts(of: der).number
    }

    struct Parts {
        var tbs: [UInt8]
        // The issuer's name as DER.
        var issuer: [UInt8]
        // As DER.
        var nextUpdate: [UInt8]?
        var number: Int?
        var signature: [UInt8]
    }

    static func name(_ name: DistinguishedName) throws -> [UInt8] {
        var serializer = DER.Serializer()
        try name.serialize(into: &serializer)
        return serializer.serializedBytes
    }

    static func parts(of der: Data) throws -> Parts {
        let root = try DER.parse(Array(der))
        return try DER.sequence(root, identifier: .sequence) { nodes in
            guard let tbsNode = nodes.next(), nodes.next() != nil, let signatureNode = nodes.next() else {
                throw ASN1Error.invalidASN1Object(reason: "A CRL has three parts.")
            }
            let signature = try ASN1BitString(derEncoded: signatureNode)
            var tbsBytes = DER.Serializer()
            tbsBytes.serialize(tbsNode)
            let (issuer, nextUpdate, number) = try DER.sequence(tbsNode, identifier: .sequence) {
                fields -> ([UInt8], [UInt8]?, Int?) in
                _ = try Int(derEncoded: &fields)
                _ = fields.next()
                guard let issuerNode = fields.next(), fields.next() != nil else {
                    throw ASN1Error.invalidASN1Object(reason: "A CRL names its issuer and its update.")
                }
                var issuerBytes = DER.Serializer()
                issuerBytes.serialize(issuerNode)
                let issuer = issuerBytes.serializedBytes
                var nextUpdate: [UInt8]?
                var number: Int?
                while let node = fields.next() {
                    if nextUpdate == nil, node.identifier == .utcTime || node.identifier == .generalizedTime {
                        var bytes = DER.Serializer()
                        bytes.serialize(node)
                        nextUpdate = bytes.serializedBytes
                        continue
                    }
                    guard node.identifier == ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific) else {
                        continue
                    }
                    number = try DER.explicitlyTagged(node, tagNumber: 0, tagClass: .contextSpecific) { inner in
                        try DER.sequence(of: Certificate.Extension.self, identifier: .sequence, rootNode: inner)
                            .first { $0.oid == numberOID }
                            .map { try Int(derEncoded: $0.value) }
                    }
                }
                return (issuer, nextUpdate, number)
            }
            return Parts(
                tbs: tbsBytes.serializedBytes, issuer: issuer, nextUpdate: nextUpdate, number: number,
                signature: Array(signature.bytes))
        }
    }
}
