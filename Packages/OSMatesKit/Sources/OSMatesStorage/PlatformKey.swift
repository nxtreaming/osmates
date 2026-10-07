import Foundation
import Security

// A machine's Secure Boot platform key: a self-signed X.509 certificate (RFC 5280) of a new RSA-2048 key whose
// private half is dropped. Nothing would sign with it: the host writes the machine's variables itself, while the
// machine is off (ADR-0025).
enum PlatformKey {
    struct Failure: Error {
        var reason: String
    }

    static let validity: TimeInterval = 20 * 365 * 24 * 60 * 60

    static func certificate(commonName: String, from start: Date = .now) throws -> Data {
        var error: Unmanaged<CFError>?
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as [CFString: Any]
        // Without kSecAttrIsPermanent the key never reaches a keychain.
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
            let publicKey = SecKeyCopyPublicKey(privateKey),
            let publicKeyData = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?
        else { throw Failure(reason: Self.reason(error)) }

        let algorithm = DER.sequence(DER.identifier([1, 2, 840, 113549, 1, 1, 11]), DER.null)
        let name = DER.sequence(
            DER.set(DER.sequence(DER.identifier([2, 5, 4, 3]), DER.element(0x0C, Array(commonName.utf8)))))
        // A positive serial number of 16 random bytes.
        let serial = [UInt8.random(in: 1...0x7F)] + (0..<15).map { _ in UInt8.random(in: 0...0xFF) }
        // basicConstraints, critical: a certificate authority, as a key that signs others' keys is.
        let constraints = DER.sequence(
            DER.identifier([2, 5, 29, 19]), DER.element(0x01, [0xFF]),
            DER.element(0x04, DER.sequence(DER.element(0x01, [0xFF]))))
        let certificate = DER.sequence(
            DER.element(0xA0, DER.element(0x02, [2])),
            DER.element(0x02, serial),
            algorithm,
            name,
            DER.sequence(DER.time(start), DER.time(start + validity)),
            name,
            // SecKey gives an RSA public key as PKCS #1 has it, which is what the bit string holds.
            DER.sequence(
                DER.sequence(DER.identifier([1, 2, 840, 113549, 1, 1, 1]), DER.null),
                DER.bitString(Array(publicKeyData))),
            DER.element(0xA3, DER.sequence(constraints)))
        guard
            let signature = SecKeyCreateSignature(
                privateKey, .rsaSignatureMessagePKCS1v15SHA256, Data(certificate) as CFData, &error) as Data?
        else { throw Failure(reason: Self.reason(error)) }
        return Data(DER.sequence(certificate, algorithm, DER.bitString(Array(signature))))
    }

    private static func reason(_ error: Unmanaged<CFError>?) -> String {
        error.map { String(describing: $0.takeRetainedValue()) } ?? "Security gave no key"
    }
}

// The Distinguished Encoding Rules of ASN.1 (X.690), for as much as a certificate needs.
private enum DER {
    static let null: [UInt8] = [0x05, 0x00]

    static func element(_ tag: UInt8, _ contents: [UInt8]) -> [UInt8] {
        var length: [UInt8] = []
        var count = contents.count
        while count > 0 {
            length.insert(UInt8(count & 0xFF), at: 0)
            count >>= 8
        }
        // Lengths below 128 take one byte; longer ones the number of length bytes first.
        let prefix = contents.count < 0x80 ? [UInt8(contents.count)] : [0x80 | UInt8(length.count)] + length
        return [tag] + prefix + contents
    }

    static func sequence(_ parts: [UInt8]...) -> [UInt8] {
        element(0x30, parts.flatMap(\.self))
    }

    static func set(_ parts: [UInt8]...) -> [UInt8] {
        element(0x31, parts.flatMap(\.self))
    }

    static func bitString(_ bytes: [UInt8]) -> [UInt8] {
        element(0x03, [0] + bytes)
    }

    // An object identifier: its first two arcs in one byte, the others in base 128.
    static func identifier(_ arcs: [UInt]) -> [UInt8] {
        var contents = [UInt8(arcs[0] * 40 + arcs[1])]
        for arc in arcs.dropFirst(2) {
            var digits = [UInt8(arc & 0x7F)]
            var rest = arc >> 7
            while rest > 0 {
                digits.insert(UInt8(rest & 0x7F) | 0x80, at: 0)
                rest >>= 7
            }
            contents += digits
        }
        return element(0x06, contents)
    }

    // UTCTime through 2049 and GeneralizedTime from 2050, as RFC 5280 has validity dates.
    static func time(_ date: Date) -> [UInt8] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = parts.year ?? 0
        let rest = [parts.month, parts.day, parts.hour, parts.minute, parts.second]
            .map { String(format: "%02d", $0 ?? 0) }.joined()
        return year < 2050
            ? element(0x17, Array("\(String(format: "%02d", year % 100))\(rest)Z".utf8))
            : element(0x18, Array("\(year)\(rest)Z".utf8))
    }
}
