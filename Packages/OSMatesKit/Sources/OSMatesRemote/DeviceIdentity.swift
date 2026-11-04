import Foundation
import Network
import OSMatesDomain
import Security
import SwiftASN1
import Synchronization
import X509

// Subject `OSMates device`, random serial, in the login keychain (ADR-0151 point 3).
public struct DeviceIdentity: @unchecked Sendable {
    public let identity: SecIdentity
    public let spki: Data
    public let fingerprint: DeviceFingerprint

    public init(identity: SecIdentity, spki: Data) {
        self.identity = identity
        self.spki = spki
        fingerprint = DeviceFingerprint(spki: spki)
    }
}

// Why the device key doesn't serve now.
public struct DeviceKeyFailure: Error, Hashable, Sendable, CustomStringConvertible {
    public var problem: DeviceKeyProblem

    public init(_ problem: DeviceKeyProblem) {
        self.problem = problem
    }

    public var description: String { problem.reason }
}

// Dialogs stay off for the background helper; only a read the person asks for turns them on (FX-128).
public final class DeviceKeychain: Sendable {
    private let asking = Mutex(false)

    public init() {
        Self.dialogs(false)
    }

    // A read without a dialog; while the person's dialog shows, none starts.
    public func quietly<Value: Sendable>(_ body: () throws -> Value) throws -> Value {
        try asking.withLock { asking in
            guard !asking else { throw DeviceKeyFailure(.needsPermission) }
            return try body()
        }
    }

    // The keychain may ask the person in their session, as the dialog of an item's access list.
    public func withDialog<Value: Sendable>(_ body: () throws -> Value) throws -> Value {
        let started = asking.withLock { asking in
            defer { asking = true }
            return !asking
        }
        guard started else { throw DeviceKeyFailure(.needsPermission) }
        Self.dialogs(true)
        defer {
            Self.dialogs(false)
            asking.withLock { $0 = false }
        }
        return try body()
    }

    // The only switch: kSecUseAuthenticationUI covers a search, not a key's use in a signature.
    private static func dialogs(_ allowed: Bool) {
        _ = SecKeychainSetUserInteractionAllowed(allowed)
    }
}

public enum KeychainIdentities {
    public static let label = DeviceProtocol.subject
    static let tag = Data("com.osmates.OSMates.device".utf8)

    public enum Failure: Error, CustomStringConvertible {
        case keychain(String, OSStatus)
        case certificate(String)

        public var description: String {
            switch self {
            case .keychain(let step, let status):
                "The login keychain refused to \(step): \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")"
            case .certificate(let reason): "The device certificate could not be made: \(reason)"
            }
        }
    }

    // Never makes a key in place of one that fails, since every paired Mac pins it.
    public static func device(
        label: String = label, expected: DeviceFingerprint?, keychain: DeviceKeychain
    ) throws -> DeviceIdentity {
        try keychain.quietly {
            if let found = try find(label, expected: expected) {
                try signs(found, withDialog: false)
                return found
            }
            guard expected == nil else { throw DeviceKeyFailure(.missing) }
            try remove(label)
            return try make(label)
        }
    }

    // Always Allow in the keychain's dialog lets this build use the key from then on.
    public static func allow(
        label: String = label, expected: DeviceFingerprint?, keychain: DeviceKeychain
    ) throws -> DeviceIdentity {
        try keychain.withDialog {
            guard let found = try find(label, expected: expected) else { throw DeviceKeyFailure(.missing) }
            try signs(found, withDialog: true)
            return found
        }
    }

    // One whose delete the keychain refuses stays; `expected` tells the new one from it afterwards.
    public static func renew(label: String = label, keychain: DeviceKeychain) throws -> DeviceIdentity {
        try keychain.withDialog {
            try? remove(label)
            return try make(label)
        }
    }

    // The key signs once before it serves, so that a keychain that would ask says so here rather than in a handshake.
    static func signs(_ identity: DeviceIdentity, withDialog: Bool) throws {
        var key: SecKey?
        let copied = SecIdentityCopyPrivateKey(identity.identity, &key)
        guard copied == errSecSuccess, let key else {
            throw DeviceKeyFailure(problem(of: copied, withDialog: withDialog))
        }
        var error: Unmanaged<CFError>?
        guard
            SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, Data(label.utf8) as CFData, &error) != nil
        else {
            let code = error.map { CFErrorGetCode($0.takeRetainedValue()) } ?? Int(errSecParam)
            throw DeviceKeyFailure(problem(of: OSStatus(truncatingIfNeeded: code), withDialog: withDialog))
        }
    }

    // Dialogs off: a refusal the keychain would have asked about (nw-tls-identity); shown: the person's no.
    static func problem(of status: OSStatus, withDialog: Bool) -> DeviceKeyProblem {
        switch status {
        case errSecAuthFailed, errSecInteractionNotAllowed, -2_147_416_032:
            withDialog ? .denied : .needsPermission
        case errSecUserCanceled: .needsPermission
        case errSecItemNotFound, errSecNoSuchKeychain: .missing
        default: .unreadable
        }
    }

    // The identity search ignores the label (nw-tls-identity), so each is read with its attributes.
    static func find(_ label: String, expected: DeviceFingerprint?) throws -> DeviceIdentity? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassIdentity, kSecReturnRef: true, kSecReturnAttributes: true,
            kSecMatchLimit: kSecMatchLimitAll,
        ]
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        guard status != errSecItemNotFound else { return nil }
        guard status == errSecSuccess, let items = found as? [[CFString: Any]] else {
            throw DeviceKeyFailure(problem(of: status, withDialog: false))
        }
        for item in items where item[kSecAttrLabel] as? String == label {
            guard let reference = item[kSecValueRef], CFGetTypeID(reference as CFTypeRef) == SecIdentityGetTypeID()
            else { continue }
            let identity = unsafeDowncast(reference as CFTypeRef, to: SecIdentity.self)
            var certificate: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate,
                DeviceKey.isSelfSigned(certificate), let spki = DeviceKey.spki(of: certificate)
            else { continue }
            let device = DeviceIdentity(identity: identity, spki: spki)
            if expected.map({ $0 == device.fingerprint }) ?? true {
                return device
            }
        }
        return nil
    }

    // The login keychain may ignore a query's attributes (2026-11-04): each item is checked, then deleted by ref.
    static func remove(_ label: String) throws {
        let certificates = owned(certificates: try items(of: kSecClassCertificate), label: label) as [AnyObject]
        let keys = owned(keys: try items(of: kSecClassKey), label: label) as [AnyObject]
        for item in certificates + keys {
            let status = SecItemDelete([kSecValueRef: item] as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw Failure.keychain("remove an unfinished device identity", status)
            }
        }
    }

    private static func items(of itemClass: CFString) throws -> [[CFString: Any]] {
        let query: [CFString: Any] = [
            kSecClass: itemClass, kSecReturnRef: true, kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll,
        ]
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        guard status != errSecItemNotFound else { return [] }
        guard status == errSecSuccess, let items = found as? [[CFString: Any]] else {
            throw Failure.keychain("read its items", status)
        }
        return items
    }

    // Whatever its dates.
    static func owned(certificates items: [[CFString: Any]], label: String) -> [SecCertificate] {
        items.compactMap { item in
            guard item[kSecAttrLabel] as? String == label, let reference = item[kSecValueRef],
                CFGetTypeID(reference as CFTypeRef) == SecCertificateGetTypeID()
            else { return nil }
            let certificate = unsafeDowncast(reference as CFTypeRef, to: SecCertificate.self)
            return DeviceKey.isMade(certificate, as: label) ? certificate : nil
        }
    }

    // Its label and its application tag, both.
    static func owned(keys items: [[CFString: Any]], label: String) -> [SecKey] {
        items.compactMap { item in
            guard item[kSecAttrLabel] as? String == label, item[kSecAttrApplicationTag] as? Data == tag,
                let reference = item[kSecValueRef], CFGetTypeID(reference as CFTypeRef) == SecKeyGetTypeID()
            else { return nil }
            return unsafeDowncast(reference as CFTypeRef, to: SecKey.self)
        }
    }

    static func make(_ label: String) throws -> DeviceIdentity {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: true, kSecAttrLabel: label, kSecAttrApplicationTag: tag],
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            let reason = error.map { String(describing: $0.takeRetainedValue()) } ?? "no reason given"
            throw Failure.certificate(reason)
        }
        let der: Data
        do {
            let signer = try Certificate.PrivateKey(key)
            let name = try DistinguishedName { CommonName(label) }
            let now = Date()
            let certificate = try Certificate(
                version: .v3, serialNumber: Certificate.SerialNumber(), publicKey: signer.publicKey,
                notValidBefore: now.addingTimeInterval(-60 * 60),
                notValidAfter: now.addingTimeInterval(20 * 365 * 86400),
                issuer: name, subject: name,
                extensions: try Certificate.Extensions {
                    Critical(BasicConstraints.notCertificateAuthority)
                    Critical(KeyUsage(digitalSignature: true))
                    try ExtendedKeyUsage([.serverAuth, .clientAuth])
                },
                issuerPrivateKey: signer)
            var serializer = DER.Serializer()
            try serializer.serialize(certificate)
            der = Data(serializer.serializedBytes)
        } catch {
            throw Failure.certificate(String(describing: error))
        }
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
            throw Failure.certificate("Security did not read the certificate it was given")
        }
        let add: [CFString: Any] = [kSecClass: kSecClassCertificate, kSecValueRef: certificate, kSecAttrLabel: label]
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw Failure.keychain("keep the device certificate", status)
        }
        var identity: SecIdentity?
        let made = SecIdentityCreateWithCertificate(nil, certificate, &identity)
        guard made == errSecSuccess, let identity, let spki = DeviceKey.spki(of: certificate) else {
            throw Failure.keychain("pair the device certificate with its key", made)
        }
        return DeviceIdentity(identity: identity, spki: spki)
    }
}

// A peer's certificate as TLS hands it over: its key's SPKI, and whether it signs itself.
public enum DeviceKey {
    // P-256 only: anything else is not a device certificate of OSMates'.
    public static func spki(of certificate: SecCertificate) -> Data? {
        guard let key = SecCertificateCopyKey(certificate),
            let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
            attributes[kSecAttrKeyType] as? String == kSecAttrKeyTypeECSECPrimeRandom as String,
            attributes[kSecAttrKeySizeInBits] as? Int == 256,
            let point = SecKeyCopyExternalRepresentation(key, nil) as Data?
        else { return nil }
        return DeviceFingerprint.p256SPKI(point)
    }

    // Signed by its own key, issued by its subject, and within its dates.
    public static func isSelfSigned(_ certificate: SecCertificate, at now: Date = .now) -> Bool {
        guard let parsed = try? Certificate(certificate) else { return false }
        return parsed.issuer == parsed.subject && parsed.notValidBefore <= now && now <= parsed.notValidAfter
            && parsed.publicKey.isValidSignature(parsed.signature, for: parsed)
    }

    // P-256, `label` alone as subject and issuer, signed by its own key, as `KeychainIdentities.make` makes it.
    static func isMade(_ certificate: SecCertificate, as label: String) -> Bool {
        guard spki(of: certificate) != nil, let parsed = try? Certificate(certificate),
            let name = try? DistinguishedName(builder: { CommonName(label) })
        else { return false }
        return parsed.subject == name && parsed.issuer == name
            && parsed.publicKey.isValidSignature(parsed.signature, for: parsed)
    }

    // The leaf of the chain the peer sent.
    static func leaf(of trust: sec_trust_t) -> SecCertificate? {
        let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
        return (SecTrustCopyCertificateChain(secTrust) as? [SecCertificate])?.first
    }

    // The peer's leaf from a finished handshake's metadata.
    static func leaf(of metadata: sec_protocol_metadata_t) -> SecCertificate? {
        let found = Mutex<SecCertificate?>(nil)
        _ = sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
            found.withLock { found in
                if found == nil {
                    found = sec_certificate_copy_ref(certificate).takeRetainedValue()
                }
            }
        }
        return found.withLock { $0 }
    }
}

// Pinned paired Macs, and any self-signed certificate while the pairing window is open (ADR-0151 point 2).
public final class DeviceTrust: Sendable {
    private let state = Mutex<(paired: [DeviceFingerprint: RemoteDeviceID], pairingUntil: Date?)>(([:], nil))

    public init() {}

    public func update(paired: [PairedMac], pairingUntil: Date?) {
        state.withLock { state in
            state.paired = Dictionary(paired.map { ($0.fingerprint, $0.id) }) { first, _ in first }
            state.pairingUntil = pairingUntil
        }
    }

    public func device(of fingerprint: DeviceFingerprint) -> RemoteDeviceID? {
        state.withLock { $0.paired[fingerprint] }
    }

    public func isPairing(at now: Date = .now) -> Bool {
        state.withLock { $0.pairingUntil.map { now < $0 } ?? false }
    }

    func admits(_ certificate: SecCertificate) -> Bool {
        guard let spki = DeviceKey.spki(of: certificate), DeviceKey.isSelfSigned(certificate) else { return false }
        return device(of: DeviceFingerprint(spki: spki)) != nil || isPairing()
    }
}

// A client certificate is required, as Network.framework has no optional one (SecProtocolOptions.h).
enum DeviceTLS {
    static let queue = DispatchQueue(label: "com.osmates.remote.verify")

    static func server(_ identity: DeviceIdentity, trust: DeviceTrust) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        if let local = sec_identity_create(identity.identity) {
            sec_protocol_options_set_local_identity(security, local)
        }
        sec_protocol_options_set_peer_authentication_required(security, true)
        sec_protocol_options_set_verify_block(
            security,
            { _, peerTrust, complete in
                complete(DeviceKey.leaf(of: peerTrust).map(trust.admits) ?? false)
            }, queue)
        return options
    }

    // Without a pin, as for a pairing, any self-signed device certificate, which `seen` records for the code.
    static func client(
        _ identity: DeviceIdentity, pin: DeviceFingerprint?, seen: @escaping @Sendable (Data) -> Void
    ) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
        if let local = sec_identity_create(identity.identity) {
            sec_protocol_options_set_local_identity(security, local)
        }
        sec_protocol_options_set_verify_block(
            security,
            { _, peerTrust, complete in
                guard let leaf = DeviceKey.leaf(of: peerTrust), let spki = DeviceKey.spki(of: leaf),
                    DeviceKey.isSelfSigned(leaf)
                else { return complete(false) }
                if let pin, DeviceFingerprint(spki: spki) != pin { return complete(false) }
                seen(spki)
                complete(true)
            }, queue)
        return options
    }
}
