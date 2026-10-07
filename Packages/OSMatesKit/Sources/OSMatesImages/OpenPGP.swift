import CryptoKit
import Foundation
import Security

// Vendors' OpenPGP signatures (RFC 9580): version 4 RSA with SHA-256 to SHA-512; anything else is refused.
enum OpenPGP {
    struct PublicKey {
        var fingerprint: String
        var key: SecKey

        var keyID: String { String(fingerprint.suffix(16)) }
    }

    struct Signature: Equatable {
        var type: UInt8
        var hashAlgorithm: UInt8
        var hashedPart: Data
        var issuers: [String]
        // The key flags subpacket of a binding signature: 0x02 lets a subkey sign data.
        var keyFlags: UInt8?
        var leftBits: Data
        var value: Data
    }

    // MARK: - Verifying

    static func verify(detached signature: Data, of data: Data, keys: [PublicKey]) throws {
        let packets = try packets(in: isArmored(signature) ? try dearmor(signature) : signature)
        try verifyAny(try supportedSignatures(in: packets), data: data, keys: keys)
    }

    static func verify(cleartext message: String, keys: [PublicKey]) throws -> String {
        let (text, signature) = try splitCleartext(message)
        let signatures = try supportedSignatures(in: packets(in: dearmor(Data(signature.utf8))))
        try verifyAny(signatures, data: Data(text.utf8), keys: keys)
        return text
    }

    // Signatures this verifier cannot read, such as EdDSA beside RSA in Debian's InRelease, are skipped.
    private static func supportedSignatures(in packets: [Packet]) throws -> [Signature] {
        let packets = packets.filter { $0.tag == 2 }
        guard !packets.isEmpty else { throw OpenPGPError.malformed("no signature packet") }
        var firstError: (any Error)?
        let signatures = packets.compactMap { packet -> Signature? in
            do {
                return try parseSignature(packet.body)
            } catch {
                firstError = firstError ?? error
                return nil
            }
        }
        if signatures.isEmpty, let firstError { throw firstError }
        return signatures
    }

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
        case 0x00, 0x18: content = data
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

    static func publicKeys(_ block: Data) throws -> [PublicKey] {
        try packets(in: isArmored(block) ? dearmor(block) : block)
            .filter { $0.tag == 6 || $0.tag == 14 }
            .map { try parsePublicKey($0.body) }
    }

    // Debian signs with subkeys, so subkeys the pinned primary key binds for signing count too (RFC 9580 5.2.4).
    static func signingKeys(_ block: Data, primary fingerprint: String) throws -> [PublicKey] {
        var keys: [PublicKey] = []
        var primary: (packet: Data, key: PublicKey)?
        var subkey: (packet: Data, key: PublicKey)?
        for packet in try packets(in: isArmored(block) ? dearmor(block) : block) {
            switch packet.tag {
            case 6:
                let key = try parsePublicKey(packet.body)
                primary = key.fingerprint == fingerprint ? (packet.body, key) : nil
                subkey = nil
                if let primary { keys.append(primary.key) }
            case 14:
                // Keys of algorithms this verifier lacks are not candidates.
                subkey = (try? parsePublicKey(packet.body)).map { (packet.body, $0) }
            case 2:
                guard let primary, let candidate = subkey,
                    let binding = try? parseSignature(packet.body), binding.type == 0x18,
                    binding.keyFlags.map({ $0 & 0x02 != 0 }) ?? true
                else { continue }
                let signed = keyMaterial(primary.packet) + keyMaterial(candidate.packet)
                if (try? verify(binding, data: signed, key: primary.key)) != nil {
                    keys.append(candidate.key)
                    subkey = nil
                }
            default:
                continue
            }
        }
        return keys
    }

    // A key packet as signatures over keys hash it.
    private static func keyMaterial(_ body: Data) -> Data {
        var material = Data([0x99])
        material.append(contentsOf: withUnsafeBytes(of: UInt16(body.count).bigEndian, Array.init))
        return material + body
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

        let fingerprint = Insecure.SHA1.hash(data: keyMaterial(body)).map { String(format: "%02X", $0) }.joined()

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
        let (hashedIssuers, keyFlags) = try subpackets(hashed)
        let issuers = hashedIssuers + (try subpackets(unhashed).issuers)
        return Signature(
            type: type, hashAlgorithm: hashAlgorithm, hashedPart: Data(hashedPart), issuers: issuers,
            keyFlags: keyFlags, leftBits: leftBits, value: value)
    }

    // Issuer key IDs (16), issuer fingerprints (33) and key flags (27).
    private static func subpackets(_ area: Data) throws -> (issuers: [String], keyFlags: UInt8?) {
        var reader = Reader(area)
        var issuers: [String] = []
        var keyFlags: UInt8?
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
            case 27: keyFlags = content.first
            default: break
            }
        }
        return (issuers, keyFlags)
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

        mutating func mpi() throws -> Data {
            let bits = Int(try uint16())
            return try bytes((bits + 7) / 8)
        }
    }
}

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
