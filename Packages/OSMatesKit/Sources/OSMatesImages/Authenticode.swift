import CryptoKit
import Foundation
import OSMatesDomain
import Security
import SwiftASN1
import X509

// A boot loader's Authenticode signatures, checked as EDK2's DxeImageVerificationLib checks them at each boot: a
// WIN_CERTIFICATE of PKCS#7 signed data whose SpcIndirectDataContent holds the PE image's digest, a signer whose
// signature over the authenticated attributes verifies, and a chain of issuers that reaches a db certificate, with no
// time checked. An image whose SHA-256 digest is in dbx has no signer (ADR-0167).
enum Authenticode {
    static let largestTable = 256 << 10
    static let mostEntries = 8
    static let mostSections = 96
    static let mostCertificates = 16
    static let mostSigners = 4
    static let mostAttributes = 32
    static let longestChain = 4

    // The db certificates a signature of `image` reaches, de-duplicated in db order; none for an image that is unsigned,
    // malformed, revoked, or whose signatures do not verify.
    static func signers(
        of image: Data, trusting database: [SecureBootCertificate], revoked: [String]
    ) -> [SecureBootCertificate] {
        guard let pe = try? PEImage(image) else { return [] }
        guard !revoked.contains(pe.digest(SHA256.self).map { String(format: "%02x", $0) }.joined()) else { return [] }
        let trusted = database.compactMap(TrustedCertificate.init)
        var found: Set<String> = []
        for signature in pe.table.map({ entries(in: pe.bytes[$0]) }) ?? [] {
            guard let reached = try? signers(of: signature, digest: { $0.digest(of: pe) }, trusting: trusted) else {
                continue
            }
            found.formUnion(reached.map(\.name))
        }
        return database.filter { found.contains($0.name) }
    }

    // The PKCS#7 signatures of a certificate table's WIN_CERTIFICATE entries of revision 2.0 and type
    // PKCS_SIGNED_DATA, each 8-byte aligned; anything else ends the walk.
    static func entries(in table: Data) -> [Data] {
        let table = Data(table)
        var signatures: [Data] = []
        var offset = 0
        while signatures.count < mostEntries, offset + 8 <= table.count {
            let header = [UInt8](table[offset..<offset + 8])
            let length = Int(LittleEndian.read32(header, 0))
            let revision = LittleEndian.read16(header, 4)
            let type = LittleEndian.read16(header, 6)
            guard length > 8, length <= table.count - offset, revision == 0x0200, type == 0x0002 else { break }
            signatures.append(table[offset + 8..<offset + length])
            offset += (length + 7) & ~7
        }
        return signatures
    }

    // One PKCS#7 signature: the db certificates its verified signers reach, when the image's digest by its algorithm
    // is the one it signs.
    static func signers(
        of signature: Data, digest: (AuthenticodeDigest) -> Data, trusting trusted: [TrustedCertificate]
    ) throws -> [SecureBootCertificate] {
        let signed = try SignedData(signature)
        guard let algorithm = AuthenticodeDigest(signed.content.digestAlgorithm),
            digest(algorithm) == signed.content.digest
        else { throw AuthenticodeError.digestMismatch }
        let carried = signed.certificates.map(\.certificate)
        var reached: [SecureBootCertificate] = []
        for signer in signed.signers {
            guard let certificate = signed.certificates.first(where: { signer.names($0.certificate) }),
                signer.verifies(signed.contentBytes, with: certificate)
            else { continue }
            if let anchor = chain(from: certificate.certificate, through: carried, to: trusted) {
                reached.append(anchor)
            }
        }
        return reached
    }

    // The db certificate `certificate` is, or that issued it through at most `longestChain` certificates of the
    // signature. Like the firmware, any db certificate is an anchor and no validity period is checked.
    static func chain(
        from certificate: Certificate, through others: [Certificate], to trusted: [TrustedCertificate]
    ) -> SecureBootCertificate? {
        var current = certificate
        for _ in 0..<longestChain {
            if let anchor = trusted.first(where: { $0.certificate == current }) { return anchor.source }
            if let anchor = trusted.first(where: { current.isIssued(by: $0.certificate) }) { return anchor.source }
            guard let issuer = others.first(where: { $0 != current && current.isIssued(by: $0) }) else { return nil }
            current = issuer
        }
        return nil
    }

    // A db certificate as the chain reads it.
    struct TrustedCertificate: Sendable {
        var source: SecureBootCertificate
        var certificate: Certificate

        init?(_ source: SecureBootCertificate) {
            guard let certificate = try? Certificate(derEncoded: [UInt8](source.der)) else { return nil }
            self.source = source
            self.certificate = certificate
        }
    }
}

enum AuthenticodeError: Error, Equatable {
    case malformed(String)
    case digestMismatch
}

// MARK: - The PE image

// A PE32 or PE32+ image's headers, sections and certificate table, as EDK2's HashPeImage reads them.
struct PEImage {
    let bytes: Data
    let checksum: Int
    // The certificate table's data directory entry; nil when the header has fewer than five.
    let directory: Int?
    let headers: Int
    let sections: [Range<Int>]
    let table: Range<Int>?

    init(_ bytes: Data) throws {
        let bytes = Data(bytes)
        func malformed(_ reason: String) -> AuthenticodeError { .malformed(reason) }
        func read16(_ offset: Int) throws -> Int {
            guard offset >= 0, offset + 2 <= bytes.count else { throw malformed("a header runs past the file") }
            return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        }
        func read32(_ offset: Int) throws -> Int {
            try read16(offset) | read16(offset + 2) << 16
        }
        guard try read16(0) == 0x5A4D else { throw malformed("no MZ header") }
        let pe = try read32(0x3C)
        guard try read32(pe) == 0x4550 else { throw malformed("no PE header") }
        let count = try read16(pe + 6)
        guard count <= Authenticode.mostSections else { throw malformed("\(count) sections") }
        let optionalSize = try read16(pe + 20)
        let optional = pe + 24
        let magic = try read16(optional)
        let directories: Int
        let firstDirectory: Int
        switch magic {
        case 0x10B:
            directories = try read32(optional + 92)
            firstDirectory = optional + 96
        case 0x20B:
            directories = try read32(optional + 108)
            firstDirectory = optional + 112
        default:
            throw malformed("optional header magic 0x\(String(magic, radix: 16))")
        }
        guard directories <= 16, firstDirectory + directories * 8 <= optional + optionalSize else {
            throw malformed("\(directories) data directories")
        }
        let headers = try read32(optional + 60)
        guard headers <= bytes.count, headers >= optional + optionalSize + count * 40 else {
            throw malformed("headers of \(headers) bytes")
        }
        checksum = optional + 64
        var table: Range<Int>?
        if directories > 4 {
            directory = firstDirectory + 4 * 8
            let offset = try read32(firstDirectory + 32)
            let size = try read32(firstDirectory + 36)
            if size > 0 {
                guard size <= Authenticode.largestTable, offset >= headers, offset <= bytes.count,
                    size <= bytes.count - offset
                else { throw malformed("a certificate table of \(size) bytes at \(offset)") }
                table = offset..<offset + size
            }
        } else {
            directory = nil
        }
        var sections: [Range<Int>] = []
        for index in 0..<count {
            let header = optional + optionalSize + index * 40
            let size = try read32(header + 16)
            let start = try read32(header + 20)
            guard size > 0 else { continue }
            guard start <= bytes.count, size <= bytes.count - start else {
                throw malformed("section \(index + 1) runs past the file")
            }
            sections.append(start..<start + size)
        }
        self.bytes = bytes
        self.headers = headers
        self.table = table
        self.sections = sections.sorted { $0.lowerBound < $1.lowerBound }
    }

    // The Authenticode digest: the headers without the checksum and the certificate table's entry, the sections in
    // file order, and what follows them but the table.
    func digest<Hash: HashFunction>(_: Hash.Type) -> Data {
        var hash = Hash()
        if let directory {
            hash.update(data: bytes[0..<checksum])
            hash.update(data: bytes[checksum + 4..<directory])
            hash.update(data: bytes[directory + 8..<headers])
        } else {
            hash.update(data: bytes[0..<checksum])
            hash.update(data: bytes[checksum + 4..<headers])
        }
        var hashed = headers
        for section in sections {
            hash.update(data: bytes[section])
            hashed += section.count
        }
        let tableSize = table?.count ?? 0
        if bytes.count > hashed + tableSize {
            hash.update(data: bytes[hashed..<bytes.count - tableSize])
        }
        return Data(hash.finalize())
    }
}

// MARK: - PKCS#7

enum AuthenticodeOID {
    static let signedData: ASN1ObjectIdentifier = "1.2.840.113549.1.7.2"
    static let indirectData: ASN1ObjectIdentifier = "1.3.6.1.4.1.311.2.1.4"
    static let contentType: ASN1ObjectIdentifier = "1.2.840.113549.1.9.3"
    static let messageDigest: ASN1ObjectIdentifier = "1.2.840.113549.1.9.4"
}

enum AuthenticodeDigest {
    case sha1, sha256, sha384, sha512

    init?(_ identifier: ASN1ObjectIdentifier) {
        switch identifier {
        case "1.3.14.3.2.26": self = .sha1
        case "2.16.840.1.101.3.4.2.1": self = .sha256
        case "2.16.840.1.101.3.4.2.2": self = .sha384
        case "2.16.840.1.101.3.4.2.3": self = .sha512
        default: return nil
        }
    }

    func digest(of image: PEImage) -> Data {
        switch self {
        case .sha1: image.digest(Insecure.SHA1.self)
        case .sha256: image.digest(SHA256.self)
        case .sha384: image.digest(SHA384.self)
        case .sha512: image.digest(SHA512.self)
        }
    }

    func digest(of data: Data) -> Data {
        switch self {
        case .sha1: Data(Insecure.SHA1.hash(data: data))
        case .sha256: Data(SHA256.hash(data: data))
        case .sha384: Data(SHA384.hash(data: data))
        case .sha512: Data(SHA512.hash(data: data))
        }
    }

    // RSA PKCS #1 v1.5 or ECDSA over a message this algorithm hashes.
    func signature(_ key: KeyKind) -> SecKeyAlgorithm {
        switch (key, self) {
        case (.rsa, .sha1): .rsaSignatureMessagePKCS1v15SHA1
        case (.rsa, .sha256): .rsaSignatureMessagePKCS1v15SHA256
        case (.rsa, .sha384): .rsaSignatureMessagePKCS1v15SHA384
        case (.rsa, .sha512): .rsaSignatureMessagePKCS1v15SHA512
        case (.ecdsa, .sha1): .ecdsaSignatureMessageX962SHA1
        case (.ecdsa, .sha256): .ecdsaSignatureMessageX962SHA256
        case (.ecdsa, .sha384): .ecdsaSignatureMessageX962SHA384
        case (.ecdsa, .sha512): .ecdsaSignatureMessageX962SHA512
        }
    }

    enum KeyKind {
        case rsa, ecdsa
    }

    // A signer's signature algorithm: its key kind and, for one that names it, its digest.
    static func signing(_ identifier: ASN1ObjectIdentifier) -> (KeyKind, AuthenticodeDigest?)? {
        switch identifier {
        case "1.2.840.113549.1.1.1": (.rsa, nil)
        case "1.2.840.113549.1.1.5": (.rsa, .sha1)
        case "1.2.840.113549.1.1.11": (.rsa, .sha256)
        case "1.2.840.113549.1.1.12": (.rsa, .sha384)
        case "1.2.840.113549.1.1.13": (.rsa, .sha512)
        case "1.2.840.10045.4.1": (.ecdsa, .sha1)
        case "1.2.840.10045.4.3.2": (.ecdsa, .sha256)
        case "1.2.840.10045.4.3.3": (.ecdsa, .sha384)
        case "1.2.840.10045.4.3.4": (.ecdsa, .sha512)
        default: nil
        }
    }
}

// A ContentInfo of signedData whose content is SpcIndirectDataContent, walked on swift-asn1's nodes: Security's
// CMSDecoder refuses that content, and swift-certificates' CMS types are not public API.
struct SignedData {
    struct IndirectData {
        var digestAlgorithm: ASN1ObjectIdentifier
        var digest: Data
    }

    struct Signer {
        var issuer: DistinguishedName
        var serial: Certificate.SerialNumber
        var digestAlgorithm: ASN1ObjectIdentifier
        // The attributes as their SET is signed, and the content type and message digest they hold.
        var attributes: Data
        var contentType: ASN1ObjectIdentifier
        var messageDigest: Data
        var signatureAlgorithm: ASN1ObjectIdentifier
        var signature: Data

        func names(_ certificate: Certificate) -> Bool {
            certificate.issuer == issuer && certificate.serialNumber == serial
        }

        // The signature over the attributes, and the attributes' digest of the content.
        func verifies(_ content: Data, with certificate: CarriedCertificate) -> Bool {
            guard contentType == AuthenticodeOID.indirectData, let digest = AuthenticodeDigest(digestAlgorithm),
                digest.digest(of: content) == messageDigest,
                let (kind, named) = AuthenticodeDigest.signing(signatureAlgorithm)
            else { return false }
            return certificate.verifies(signature, of: attributes, with: (named ?? digest).signature(kind))
        }
    }

    var content: IndirectData
    // The content's value without its tag and length, as PKCS#7 version 1.5 digests it.
    var contentBytes: Data
    var certificates: [CarriedCertificate]
    var signers: [Signer]
}

extension SignedData {
    init(_ data: Data) throws {
        let signed = try DER.sequence(Self.root([UInt8](data)), identifier: .sequence) { nodes in
            guard try ASN1ObjectIdentifier(derEncoded: &nodes) == AuthenticodeOID.signedData else {
                throw AuthenticodeError.malformed("not signed data")
            }
            return try DER.explicitlyTagged(&nodes, tagNumber: 0, tagClass: .contextSpecific) { $0 }
        }
        self = try DER.sequence(signed, identifier: .sequence) { nodes in
            _ = try Int(derEncoded: &nodes)
            guard try Self.next(&nodes).identifier == .set else { throw AuthenticodeError.malformed("no digest set") }
            let (content, contentBytes) = try Self.indirectData(Self.next(&nodes))
            let certificates = try DER.optionalImplicitlyTagged(&nodes, tagNumber: 0, tagClass: .contextSpecific) {
                try Self.elements(of: $0, tagged: $0.identifier, limit: Authenticode.mostCertificates).compactMap {
                    try? CarriedCertificate($0)
                }
            }
            _ = DER.optionalImplicitlyTagged(&nodes, tagNumber: 1, tagClass: .contextSpecific) { $0 }
            let infos = try Self.elements(of: Self.next(&nodes), limit: Authenticode.mostSigners)
            return SignedData(
                content: content, contentBytes: contentBytes, certificates: certificates ?? [],
                signers: infos.compactMap { try? Self.signer($0) })
        }
    }

    // A WIN_CERTIFICATE's length may count the zeros that pad its signature to 8 bytes, which the DER leaves out. A
    // shorter prefix fails at the outer length, so at most one parses.
    static func root(_ bytes: [UInt8]) throws -> ASN1Node {
        for padding in stride(from: min(7, bytes.count), to: 0, by: -1) {
            if let root = try? DER.parse(bytes.dropLast(padding)) { return root }
        }
        return try DER.parse(bytes)
    }

    // SpcIndirectDataContent's DigestInfo, and its value as the signer's message digest covers it.
    static func indirectData(_ node: ASN1Node) throws -> (IndirectData, Data) {
        try DER.sequence(node, identifier: .sequence) { nodes in
            guard try ASN1ObjectIdentifier(derEncoded: &nodes) == AuthenticodeOID.indirectData else {
                throw AuthenticodeError.malformed("content that is not SpcIndirectDataContent")
            }
            return try DER.explicitlyTagged(&nodes, tagNumber: 0, tagClass: .contextSpecific) { indirect in
                try DER.sequence(indirect, identifier: .sequence) { parts in
                    let data = try next(&parts)
                    let content = try DER.sequence(next(&parts), identifier: .sequence) { info in
                        IndirectData(
                            digestAlgorithm: try algorithm(&info),
                            digest: Data(try ASN1OctetString(derEncoded: &info).bytes))
                    }
                    let value = indirect.encodedBytes[data.encodedBytes.startIndex...]
                    return (content, Data(value))
                }
            }
        }
    }

    static func signer(_ node: ASN1Node) throws -> Signer {
        try DER.sequence(node, identifier: .sequence) { nodes in
            _ = try Int(derEncoded: &nodes)
            let (issuer, serial) = try DER.sequence(next(&nodes), identifier: .sequence) { parts in
                (try DistinguishedName(derEncoded: next(&parts)), try ArraySlice<UInt8>(derEncoded: &parts))
            }
            let digestAlgorithm = try algorithm(&nodes)
            guard let tagged = DER.optionalImplicitlyTagged(&nodes, tagNumber: 0, tagClass: .contextSpecific, { $0 })
            else { throw AuthenticodeError.malformed("no authenticated attributes") }
            let attributes = try elements(of: tagged, tagged: tagged.identifier, limit: Authenticode.mostAttributes)
            var contentType: ASN1ObjectIdentifier?
            var messageDigest: Data?
            for attribute in attributes {
                try DER.sequence(attribute, identifier: .sequence) { parts in
                    let type = try ASN1ObjectIdentifier(derEncoded: &parts)
                    let values = try elements(of: next(&parts), limit: Authenticode.mostAttributes)
                    guard values.count == 1, let value = values.first else { return }
                    switch type {
                    case AuthenticodeOID.contentType:
                        contentType = try ASN1ObjectIdentifier(derEncoded: value)
                    case AuthenticodeOID.messageDigest:
                        messageDigest = Data(try ASN1OctetString(derEncoded: value).bytes)
                    default:
                        break
                    }
                }
            }
            guard let contentType, let messageDigest else {
                throw AuthenticodeError.malformed("attributes without a digest")
            }
            let signatureAlgorithm = try algorithm(&nodes)
            let signature = try ASN1OctetString(derEncoded: &nodes)
            _ = DER.optionalImplicitlyTagged(&nodes, tagNumber: 1, tagClass: .contextSpecific) { $0 }
            // The attributes are signed as a SET OF, whose tag replaces the [0] IMPLICIT one.
            var signed = DER.Serializer()
            signed.appendConstructedNode(identifier: .set) { coder in
                for attribute in attributes { coder.serialize(attribute) }
            }
            return Signer(
                issuer: issuer, serial: Certificate.SerialNumber(bytes: serial), digestAlgorithm: digestAlgorithm,
                attributes: Data(signed.serializedBytes), contentType: contentType, messageDigest: messageDigest,
                signatureAlgorithm: signatureAlgorithm, signature: Data(signature.bytes))
        }
    }

    // An AlgorithmIdentifier's algorithm; its parameters, NULL or absent, are not read.
    static func algorithm(_ nodes: inout ASN1NodeCollection.Iterator) throws -> ASN1ObjectIdentifier {
        try DER.sequence(next(&nodes), identifier: .sequence) { parts in
            let algorithm = try ASN1ObjectIdentifier(derEncoded: &parts)
            _ = parts.next()
            return algorithm
        }
    }

    // The elements of a SET OF, at most `limit`.
    static func elements(
        of node: ASN1Node, tagged identifier: ASN1Identifier = .set, limit: Int
    ) throws -> [ASN1Node] {
        try DER.set(node, identifier: identifier) { nodes in
            var elements: [ASN1Node] = []
            while let element = nodes.next() {
                guard elements.count < limit else { throw AuthenticodeError.malformed("more than \(limit) elements") }
                elements.append(element)
            }
            return elements
        }
    }

    static func next(_ nodes: inout ASN1NodeCollection.Iterator) throws -> ASN1Node {
        guard let node = nodes.next() else { throw AuthenticodeError.malformed("a short sequence") }
        return node
    }
}

// MARK: - Certificates

// A certificate the signature carries, read by swift-certificates. Security verifies a signer's signature over its
// attributes with the certificate's key: swift-certificates does that only inside its CMS code, which is not public API.
struct CarriedCertificate {
    let certificate: Certificate
    let der: Data

    init(_ node: ASN1Node) throws {
        certificate = try Certificate(derEncoded: node)
        der = Data(node.encodedBytes)
    }

    func verifies(_ signature: Data, of message: Data, with algorithm: SecKeyAlgorithm) -> Bool {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData),
            let key = SecCertificateCopyKey(certificate), SecKeyIsAlgorithmSupported(key, .verify, algorithm)
        else { return false }
        var error: Unmanaged<CFError>?
        return SecKeyVerifySignature(key, algorithm, message as CFData, signature as CFData, &error)
    }
}

extension Certificate {
    // Whether `issuer`'s subject is this certificate's issuer and its key signed this certificate.
    func isIssued(by issuer: Certificate) -> Bool {
        self.issuer == issuer.subject && issuer.publicKey.isValidSignature(signature, for: self)
    }
}
