import CryptoKit
import Foundation
import Security

/// Verifies the OpenPGP signatures vendors put on their checksum files (RFC 9580), with keys pinned by fingerprint.
/// It covers what Ubuntu and Fedora use: version 4 RSA keys, and version 4 signatures with SHA-256, SHA-384 or
/// SHA-512 over binary data (detached) or canonical text (cleartext signed). Anything else is refused.
enum OpenPGP {
    struct PublicKey {
        /// The version 4 fingerprint: 40 uppercase hex digits.
        var fingerprint: String
        var key: SecKey

        /// The low 64 bits of the fingerprint, which older signatures name their issuer by.
        var keyID: String { String(fingerprint.suffix(16)) }
    }

    struct Signature: Equatable {
        var type: UInt8
        var hashAlgorithm: UInt8
        /// The signature packet from its version through its hashed subpackets, which the signature covers.
        var hashedPart: Data
        /// The issuer's key ID or fingerprint, in uppercase hex.
        var issuers: [String]
        var leftBits: Data
        var value: Data
    }

    // MARK: - Verifying

    /// Checks `signature`, binary or ASCII-armored, over `data` against `keys`.
    static func verify(detached signature: Data, of data: Data, keys: [PublicKey]) throws {
        let packets = try packets(in: isArmored(signature) ? try dearmor(signature) : signature)
        let signatures = try packets.filter { $0.tag == 2 }.map { try parseSignature($0.body) }
        guard !signatures.isEmpty else { throw OpenPGPError.malformed("no signature packet") }
        try verifyAny(signatures, data: data, keys: keys)
    }

    /// Checks a cleartext-signed message and returns the text that was signed.
    static func verify(cleartext message: String, keys: [PublicKey]) throws -> String {
        let (text, signature) = try splitCleartext(message)
        let signatures = try packets(in: dearmor(Data(signature.utf8))).filter { $0.tag == 2 }.map {
            try parseSignature($0.body)
        }
        guard !signatures.isEmpty else { throw OpenPGPError.malformed("no signature packet") }
        try verifyAny(signatures, data: Data(text.utf8), keys: keys)
        return text
    }

    /// Succeeds when one of the signatures was made by one of the keys.
    private static func verifyAny(_ signatures: [Signature], data: Data, keys: [PublicKey]) throws {
        var lastError: any Error = OpenPGPError.unknownSigner
        for signature in signatures {
            let signers = keys.filter { key in
                signature.issuers.contains { $0 == key.fingerprint || $0 == key.keyID }
            }
            for signer in signers {
                do {
                    try verify(signature, data: data, key: signer)
                    return
                } catch {
                    lastError = error
                }
            }
        }
        throw lastError
    }

    private static func verify(_ signature: Signature, data: Data, key: PublicKey) throws {
        let content: Data
        switch signature.type {
        case 0x00: content = data
        case 0x01: content = canonicalText(data)
        default: throw OpenPGPError.unsupported("signature type \(signature.type)")
        }
        var trailer = Data([0x04, 0xFF])
        trailer.append(contentsOf: withUnsafeBytes(of: UInt32(signature.hashedPart.count).bigEndian, Array.init))
        let hashed = content + signature.hashedPart + trailer
        let (digest, algorithm): (Data, SecKeyAlgorithm) =
            switch signature.hashAlgorithm {
            case 8: (Data(SHA256.hash(data: hashed)), .rsaSignatureDigestPKCS1v15SHA256)
            case 9: (Data(SHA384.hash(data: hashed)), .rsaSignatureDigestPKCS1v15SHA384)
            case 10: (Data(SHA512.hash(data: hashed)), .rsaSignatureDigestPKCS1v15SHA512)
            default: throw OpenPGPError.unsupported("hash algorithm \(signature.hashAlgorithm)")
            }
        guard digest.prefix(2) == signature.leftBits else { throw OpenPGPError.badSignature }
        // The signature is an MPI without leading zeros; RSA wants it as long as the modulus.
        let length = SecKeyGetBlockSize(key.key)
        let value = Data(count: max(0, length - signature.value.count)) + signature.value
        var error: Unmanaged<CFError>?
        guard SecKeyVerifySignature(key.key, algorithm, digest as CFData, value as CFData, &error) else {
            throw OpenPGPError.badSignature
        }
    }

    // MARK: - Keys

    /// The primary keys and subkeys in an ASCII-armored or binary key block.
    static func publicKeys(_ block: Data) throws -> [PublicKey] {
        try packets(in: isArmored(block) ? dearmor(block) : block)
            .filter { $0.tag == 6 || $0.tag == 14 }
            .map { try parsePublicKey($0.body) }
    }

    private static func parsePublicKey(_ body: Data) throws -> PublicKey {
        var reader = Reader(body)
        guard try reader.byte() == 4 else { throw OpenPGPError.unsupported("a key that is not version 4") }
        _ = try reader.bytes(4)  // creation time
        let algorithm = try reader.byte()
        // 1 is RSA for encryption and signing, 3 RSA for signing only.
        guard algorithm == 1 || algorithm == 3 else {
            throw OpenPGPError.unsupported("public key algorithm \(algorithm)")
        }
        let modulus = try reader.mpi()
        let exponent = try reader.mpi()

        var fingerprintInput = Data([0x99])
        fingerprintInput.append(contentsOf: withUnsafeBytes(of: UInt16(body.count).bigEndian, Array.init))
        fingerprintInput.append(body)
        let fingerprint = Insecure.SHA1.hash(data: fingerprintInput).map { String(format: "%02X", $0) }.joined()

        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: modulus.count * 8,
        ]
        var error: Unmanaged<CFError>?
        guard
            let key = SecKeyCreateWithData(
                DER.sequence([DER.integer(modulus), DER.integer(exponent)]) as CFData, attributes as CFDictionary,
                &error)
        else { throw OpenPGPError.malformed("an RSA key the Security framework does not accept") }
        return PublicKey(fingerprint: fingerprint, key: key)
    }

    // MARK: - Signatures

    private static func parseSignature(_ body: Data) throws -> Signature {
        var reader = Reader(body)
        guard try reader.byte() == 4 else { throw OpenPGPError.unsupported("a signature that is not version 4") }
        let type = try reader.byte()
        let algorithm = try reader.byte()
        guard algorithm == 1 || algorithm == 3 else {
            throw OpenPGPError.unsupported("signature algorithm \(algorithm)")
        }
        let hashAlgorithm = try reader.byte()
        let hashedLength = Int(try reader.uint16())
        let hashed = try reader.bytes(hashedLength)
        let hashedPart = body.prefix(6 + hashedLength)
        let unhashed = try reader.bytes(Int(try reader.uint16()))
        let leftBits = try reader.bytes(2)
        let value = try reader.mpi()
        let issuers = try subpacketIssuers(hashed) + subpacketIssuers(unhashed)
        return Signature(
            type: type, hashAlgorithm: hashAlgorithm, hashedPart: Data(hashedPart), issuers: issuers,
            leftBits: leftBits, value: value)
    }

    /// The issuer key IDs (subpacket 16) and fingerprints (subpacket 33) in a subpacket area.
    private static func subpacketIssuers(_ area: Data) throws -> [String] {
        var reader = Reader(area)
        var issuers: [String] = []
        while !reader.isAtEnd {
            let first = Int(try reader.byte())
            let length: Int =
                if first < 192 {
                    first
                } else if first < 255 {
                    ((first - 192) << 8) + Int(try reader.byte()) + 192
                } else {
                    Int(try reader.uint32())
                }
            guard length >= 1 else { throw OpenPGPError.malformed("an empty subpacket") }
            let type = try reader.byte() & 0x7F
            let content = try reader.bytes(length - 1)
            switch type {
            case 16: issuers.append(hex(content))
            case 33 where content.first == 4: issuers.append(hex(content.dropFirst()))
            default: break
            }
        }
        return issuers
    }

    // MARK: - Packets and armor

    struct Packet {
        var tag: Int
        var body: Data
    }

    static func packets(in data: Data) throws -> [Packet] {
        var reader = Reader(data)
        var packets: [Packet] = []
        while !reader.isAtEnd {
            let header = try reader.byte()
            guard header & 0x80 != 0 else { throw OpenPGPError.malformed("a packet header without its high bit") }
            let tag: Int
            let length: Int
            if header & 0x40 != 0 {
                tag = Int(header & 0x3F)
                let first = Int(try reader.byte())
                if first < 192 {
                    length = first
                } else if first < 224 {
                    length = ((first - 192) << 8) + Int(try reader.byte()) + 192
                } else if first == 255 {
                    length = Int(try reader.uint32())
                } else {
                    throw OpenPGPError.unsupported("partial body lengths")
                }
            } else {
                tag = Int(header >> 2 & 0x0F)
                switch header & 0x03 {
                case 0: length = Int(try reader.byte())
                case 1: length = Int(try reader.uint16())
                case 2: length = Int(try reader.uint32())
                default: throw OpenPGPError.unsupported("indeterminate packet lengths")
                }
            }
            packets.append(Packet(tag: tag, body: try reader.bytes(length)))
        }
        return packets
    }

    private static func isArmored(_ data: Data) -> Bool {
        data.prefix(64).range(of: Data("-----BEGIN PGP".utf8)) != nil
    }

    /// The binary data of an ASCII-armored block: the base64 lines after the headers, up to the checksum line.
    static func dearmor(_ data: Data) throws -> Data {
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let begin = lines.firstIndex(where: { $0.hasPrefix("-----BEGIN PGP") }),
            let end = lines[begin...].firstIndex(where: { $0.hasPrefix("-----END PGP") }),
            let blank = lines[(begin + 1)..<end].firstIndex(where: \.isEmpty)
        else { throw OpenPGPError.malformed("an ASCII armor block") }
        let body = lines[(blank + 1)..<end].prefix { !$0.hasPrefix("=") }.joined()
        guard let decoded = Data(base64Encoded: body) else { throw OpenPGPError.malformed("armor base64") }
        return decoded
    }

    /// Splits a cleartext-signed message into the signed text and its armored signature, undoing dash escaping.
    static func splitCleartext(_ message: String) throws -> (text: String, signature: String) {
        let lines = message.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let begin = lines.firstIndex(of: "-----BEGIN PGP SIGNED MESSAGE-----"),
            let blank = lines[(begin + 1)...].firstIndex(of: ""),
            let signature = lines[blank...].firstIndex(of: "-----BEGIN PGP SIGNATURE-----")
        else { throw OpenPGPError.malformed("a cleartext-signed message") }
        // The cleartext framework removes trailing spaces and tabs from each line before signing.
        let text = lines[(blank + 1)..<signature]
            .map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : $0 }
            .map { line in String(line.reversed().drop { $0 == " " || $0 == "\t" }.reversed()) }
            .joined(separator: "\n")
        return (text, lines[signature...].joined(separator: "\n"))
    }

    /// Text in the form signatures over text cover: every line ending is CR LF.
    static func canonicalText(_ data: Data) -> Data {
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        return Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8)
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined()
    }

    private struct Reader {
        let data: Data
        var position: Int

        init(_ data: Data) {
            self.data = data
            position = data.startIndex
        }

        var isAtEnd: Bool { position >= data.endIndex }

        mutating func byte() throws -> UInt8 {
            guard position < data.endIndex else { throw OpenPGPError.malformed("data ends early") }
            defer { position += 1 }
            return data[position]
        }

        mutating func bytes(_ count: Int) throws -> Data {
            guard count >= 0, position + count <= data.endIndex else { throw OpenPGPError.malformed("data ends early") }
            defer { position += count }
            return Data(data[position..<position + count])
        }

        mutating func uint16() throws -> UInt16 {
            try bytes(2).reduce(0) { $0 << 8 | UInt16($1) }
        }

        mutating func uint32() throws -> UInt32 {
            try bytes(4).reduce(0) { $0 << 8 | UInt32($1) }
        }

        /// A multiprecision integer: a bit count, then the big-endian bytes.
        mutating func mpi() throws -> Data {
            let bits = Int(try uint16())
            return try bytes((bits + 7) / 8)
        }
    }
}

/// Just enough DER to give the Security framework an RSA public key (PKCS #1 RSAPublicKey).
private enum DER {
    static func integer(_ magnitude: Data) -> Data {
        var bytes = Data(magnitude.drop { $0 == 0 })
        if bytes.isEmpty || bytes[bytes.startIndex] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return Data([0x02]) + length(bytes.count) + bytes
    }

    static func sequence(_ elements: [Data]) -> Data {
        let content = elements.reduce(Data(), +)
        return Data([0x30]) + length(content.count) + content
    }

    private static func length(_ count: Int) -> Data {
        guard count >= 128 else { return Data([UInt8(count)]) }
        var bytes = Data()
        var remaining = count
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0xFF), at: 0)
            remaining >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)]) + bytes
    }
}

enum OpenPGPError: Error, Equatable {
    case malformed(String)
    case unsupported(String)
    /// None of the signatures names a pinned key.
    case unknownSigner
    case badSignature
}

extension OpenPGPError: CustomStringConvertible {
    var description: String {
        switch self {
        case .malformed(let what): "The OpenPGP data is malformed: \(what)."
        case .unsupported(let what): "OpenPGP \(what) is not supported."
        case .unknownSigner: "The checksums are not signed by the vendor's key."
        case .badSignature: "The vendor's signature on the checksums does not verify."
        }
    }
}
