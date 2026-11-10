import CommonCrypto
import Crypto
import Foundation
import Network
import OSMatesDomain
import Security
import SwiftASN1
import X509

// The certificate and key Tailscale issues for this Mac's tailnet name, as a TLS identity kept in memory only: no
// keychain holds it, so nothing is written to the person's keychains and no keychain dialog asks (ADR-0174).
public struct TailnetIdentity: @unchecked Sendable {
    public let name: TailnetName
    public let identity: SecIdentity
    // The leaf first, then the intermediates the handshake sends.
    public let chain: [SecCertificate]
    public let notValidAfter: Date

    public enum Failure: Error, Hashable, Sendable, CustomStringConvertible {
        case noCertificate
        case noKey
        case notForName(String)
        case keyMismatch
        case expired
        case importFailed(OSStatus)

        public var description: String {
            switch self {
            case .noCertificate: "Tailscale's answer has no certificate"
            case .noKey: "Tailscale's answer has no P-256 or P-384 key"
            case .notForName(let name): "the certificate isn't for \(name)"
            case .keyMismatch: "the key isn't the certificate's"
            case .expired: "the certificate has expired"
            case .importFailed(let status):
                "Security didn't take the certificate: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")"
            }
        }
    }

    // `tailscale cert`'s standard output: the chain's PEM blocks, then the key's.
    public init(pem: String, name: TailnetName, now: Date = .now) throws(Failure) {
        let blocks = PEMBlocks.parse(pem)
        let certificates = blocks.filter { $0.label == "CERTIFICATE" }.compactMap {
            try? Certificate(derEncoded: $0.der)
        }
        guard let leaf = certificates.first else { throw .noCertificate }
        let keyDER: [UInt8]
        let leafKey: Certificate.PublicKey
        if let block = blocks.first(where: { $0.label.hasSuffix("PRIVATE KEY") }) {
            if let key = try? P256.Signing.PrivateKey(derRepresentation: Data(block.der)) {
                keyDER = Array(key.derRepresentation)
                leafKey = Certificate.PublicKey(key.publicKey)
            } else if let key = try? P384.Signing.PrivateKey(derRepresentation: Data(block.der)) {
                keyDER = Array(key.derRepresentation)
                leafKey = Certificate.PublicKey(key.publicKey)
            } else {
                throw .noKey
            }
        } else {
            throw .noKey
        }
        guard leaf.publicKey == leafKey else { throw .keyMismatch }
        guard Self.names(of: leaf).contains(name.rawValue) else { throw .notForName(name.rawValue) }
        guard leaf.notValidBefore <= now, now < leaf.notValidAfter else { throw .expired }
        var ders: [[UInt8]] = []
        for certificate in certificates {
            var serializer = DER.Serializer()
            guard (try? serializer.serialize(certificate)) != nil else { throw .noCertificate }
            ders.append(serializer.serializedBytes)
        }
        let password = UUID().uuidString
        let pfx: [UInt8]
        do {
            pfx = try PKCS12.make(certificates: ders, key: keyDER, password: password)
        } catch {
            throw .importFailed(errSecParam)
        }
        let options: [CFString: Any] = [kSecImportExportPassphrase: password, kSecImportToMemoryOnly: true]
        var items: CFArray?
        let status = SecPKCS12Import(Data(pfx) as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[CFString: Any]])?.first,
            let found = first[kSecImportItemIdentity], CFGetTypeID(found as CFTypeRef) == SecIdentityGetTypeID()
        else { throw .importFailed(status == errSecSuccess ? errSecItemNotFound : status) }
        self.name = name
        identity = unsafeDowncast(found as CFTypeRef, to: SecIdentity.self)
        chain = ders.compactMap { SecCertificateCreateWithData(nil, Data($0) as CFData) }
        notValidAfter = leaf.notValidAfter
    }

    // The DNS names the leaf is for.
    static func names(of certificate: Certificate) -> [String] {
        guard let names = try? certificate.extensions.subjectAlternativeNames else { return [] }
        return names.compactMap { name in
            if case .dnsName(let text) = name { text.lowercased() } else { nil }
        }
    }

    // TLS 1.2 and 1.3, which browsers speak; no client certificate, since the passkey is the gate.
    func serverOptions() -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        if let local = sec_identity_create_with_certificates(identity, chain as CFArray) {
            sec_protocol_options_set_local_identity(security, local)
        }
        sec_protocol_options_add_tls_application_protocol(security, "http/1.1")
        return options
    }
}

// PEM's armour around DER, RFC 7468.
enum PEMBlocks {
    struct Block {
        var label: String
        var der: [UInt8]
    }

    static func parse(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var label: String?
        var body = ""
        for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("-----BEGIN "), line.hasSuffix("-----") {
                label = String(line.dropFirst(11).dropLast(5))
                body = ""
            } else if line.hasPrefix("-----END "), let open = label {
                if let der = Data(base64Encoded: body) {
                    blocks.append(Block(label: open, der: Array(der)))
                }
                label = nil
            } else if label != nil {
                body += line
            }
        }
        return blocks
    }
}

// RFC 7292's PFX as SecPKCS12Import takes it: the chain in plain cert bags, the key in a PBES2 shrouded bag (PBKDF2
// with HMAC-SHA-256, AES-256-CBC), and a SHA-256 MAC; it never leaves the process.
enum PKCS12 {
    enum Failure: Error {
        case crypto(Int32)
    }

    static let iterations = 2048
    static let data: ASN1ObjectIdentifier = [1, 2, 840, 113_549, 1, 7, 1]
    static let certBag: ASN1ObjectIdentifier = [1, 2, 840, 113_549, 1, 12, 10, 1, 3]
    static let shroudedKeyBag: ASN1ObjectIdentifier = [1, 2, 840, 113_549, 1, 12, 10, 1, 2]
    static let x509Certificate: ASN1ObjectIdentifier = [1, 2, 840, 113_549, 1, 9, 22, 1]
    static let localKeyID: ASN1ObjectIdentifier = [1, 2, 840, 113_549, 1, 9, 21]
    static let pbes2: ASN1ObjectIdentifier = [1, 2, 840, 113_549, 1, 5, 13]
    static let pbkdf2: ASN1ObjectIdentifier = [1, 2, 840, 113_549, 1, 5, 12]
    static let hmacSHA256: ASN1ObjectIdentifier = [1, 2, 840, 113_549, 2, 9]
    static let aes256CBC: ASN1ObjectIdentifier = [2, 16, 840, 1, 101, 3, 4, 1, 42]
    static let sha256: ASN1ObjectIdentifier = [2, 16, 840, 1, 101, 3, 4, 2, 1]
    static let explicit0 = ASN1Identifier(tagWithNumber: 0, tagClass: .contextSpecific)

    static func make(certificates: [[UInt8]], key: [UInt8], password: String) throws -> [UInt8] {
        let keyID = Array(SHA256.hash(data: certificates.first ?? []))
        let certificateBags = try der { s in
            try s.appendConstructedNode(identifier: .sequence) { s in
                for (index, certificate) in certificates.enumerated() {
                    try s.appendConstructedNode(identifier: .sequence) { s in
                        try s.serialize(certBag)
                        try s.appendConstructedNode(identifier: explicit0) { s in
                            try s.appendConstructedNode(identifier: .sequence) { s in
                                try s.serialize(x509Certificate)
                                try s.appendConstructedNode(identifier: explicit0) { s in
                                    try s.serialize(ASN1OctetString(contentBytes: certificate[...]))
                                }
                            }
                        }
                        if index == 0 { try attributes(keyID, into: &s) }
                    }
                }
            }
        }
        let salt = random(16)
        let iv = random(16)
        let encrypted = try encrypt(key, password: password, salt: salt, iv: iv)
        let keyBags = try der { s in
            try s.appendConstructedNode(identifier: .sequence) { s in
                try s.appendConstructedNode(identifier: .sequence) { s in
                    try s.serialize(shroudedKeyBag)
                    try s.appendConstructedNode(identifier: explicit0) { s in
                        try s.appendConstructedNode(identifier: .sequence) { s in
                            try s.appendConstructedNode(identifier: .sequence) { s in
                                try s.serialize(pbes2)
                                try s.appendConstructedNode(identifier: .sequence) { s in
                                    try s.appendConstructedNode(identifier: .sequence) { s in
                                        try s.serialize(pbkdf2)
                                        try s.appendConstructedNode(identifier: .sequence) { s in
                                            try s.serialize(ASN1OctetString(contentBytes: salt[...]))
                                            try s.serialize(iterations)
                                            try algorithm(hmacSHA256, into: &s)
                                        }
                                    }
                                    try s.appendConstructedNode(identifier: .sequence) { s in
                                        try s.serialize(aes256CBC)
                                        try s.serialize(ASN1OctetString(contentBytes: iv[...]))
                                    }
                                }
                            }
                            try s.serialize(ASN1OctetString(contentBytes: encrypted[...]))
                        }
                    }
                    try attributes(keyID, into: &s)
                }
            }
        }
        let authenticatedSafe = try der { s in
            try s.appendConstructedNode(identifier: .sequence) { s in
                try contentInfo(certificateBags, into: &s)
                try contentInfo(keyBags, into: &s)
            }
        }
        let macSalt = random(8)
        let macKey = macKey(password: password, salt: macSalt)
        let mac = Array(HMAC<SHA256>.authenticationCode(for: authenticatedSafe, using: SymmetricKey(data: macKey)))
        return try der { s in
            try s.appendConstructedNode(identifier: .sequence) { s in
                try s.serialize(3)
                try contentInfo(authenticatedSafe, into: &s)
                try s.appendConstructedNode(identifier: .sequence) { s in
                    try s.appendConstructedNode(identifier: .sequence) { s in
                        try algorithm(sha256, into: &s)
                        try s.serialize(ASN1OctetString(contentBytes: mac[...]))
                    }
                    try s.serialize(ASN1OctetString(contentBytes: macSalt[...]))
                    try s.serialize(iterations)
                }
            }
        }
    }

    private static func der(_ body: (inout DER.Serializer) throws -> Void) throws -> [UInt8] {
        var serializer = DER.Serializer()
        try body(&serializer)
        return serializer.serializedBytes
    }

    private static func contentInfo(_ content: [UInt8], into s: inout DER.Serializer) throws {
        try s.appendConstructedNode(identifier: .sequence) { s in
            try s.serialize(data)
            try s.appendConstructedNode(identifier: explicit0) { s in
                try s.serialize(ASN1OctetString(contentBytes: content[...]))
            }
        }
    }

    private static func algorithm(_ oid: ASN1ObjectIdentifier, into s: inout DER.Serializer) throws {
        try s.appendConstructedNode(identifier: .sequence) { s in
            try s.serialize(oid)
            try s.serialize(ASN1Null())
        }
    }

    private static func attributes(_ keyID: [UInt8], into s: inout DER.Serializer) throws {
        try s.appendConstructedNode(identifier: .set) { s in
            try s.appendConstructedNode(identifier: .sequence) { s in
                try s.serialize(localKeyID)
                try s.appendConstructedNode(identifier: .set) { s in
                    try s.serialize(ASN1OctetString(contentBytes: keyID[...]))
                }
            }
        }
    }

    private static func random(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }

    // PBES2's key from the password's UTF-8, as OpenSSL and Security both take it.
    static func encrypt(_ plain: [UInt8], password: String, salt: [UInt8], iv: [UInt8]) throws -> [UInt8] {
        var key = [UInt8](repeating: 0, count: kCCKeySizeAES256)
        let derived = password.withCString { passwordPointer in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), passwordPointer, strlen(passwordPointer), salt, salt.count,
                CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &key, key.count)
        }
        guard derived == kCCSuccess else { throw Failure.crypto(derived) }
        var out = [UInt8](repeating: 0, count: plain.count + kCCBlockSizeAES128)
        var moved = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), key, key.count,
            iv, plain, plain.count, &out, out.count, &moved)
        guard status == kCCSuccess else { throw Failure.crypto(status) }
        return Array(out.prefix(moved))
    }

    // RFC 7292 appendix B with ID 3 and SHA-256: one 32-byte block, so no block of I needs adjusting.
    static func macKey(password: String, salt: [UInt8]) -> [UInt8] {
        let v = 64
        var bmp: [UInt8] = []
        for unit in password.utf16 {
            bmp += [UInt8(unit >> 8), UInt8(unit & 0xFF)]
        }
        bmp += [0, 0]
        func fill(_ bytes: [UInt8]) -> [UInt8] {
            guard !bytes.isEmpty else { return [] }
            let length = v * ((bytes.count + v - 1) / v)
            return (0..<length).map { bytes[$0 % bytes.count] }
        }
        var block = [UInt8](repeating: 3, count: v) + fill(salt) + fill(bmp)
        for _ in 0..<iterations {
            block = Array(SHA256.hash(data: block))
        }
        return block
    }
}
