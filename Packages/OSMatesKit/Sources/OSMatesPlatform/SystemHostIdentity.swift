import CryptoKit
import Foundation
import IOKit
import OSMatesApplication
import SystemConfiguration

public struct SystemHostIdentity: HostIdentity {
    public init() {}

    public var machineID: String {
        get throws { Self.machineID(of: try Self.hardwareUUID()) }
    }

    public var computerName: String? {
        guard let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty else { return nil }
        return name
    }

    // RFC 5869 with no salt. Device rows and offline files hold the result, so it must never change.
    static func machineID(of uuid: UUID) -> String {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: withUnsafeBytes(of: uuid.uuid) { Data($0) }),
            info: Data("com.osmates.machine-id".utf8), outputByteCount: 32)
        return key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
    }

    private static func hardwareUUID() throws -> UUID {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != IO_OBJECT_NULL else { throw HostIdentityError.noPlatformExpert }
        defer { IOObjectRelease(service) }
        guard
            let text = IORegistryEntryCreateCFProperty(
                service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
            let uuid = UUID(uuidString: text)
        else { throw HostIdentityError.noHardwareUUID }
        return uuid
    }
}

public enum HostIdentityError: Error, CustomStringConvertible {
    case noPlatformExpert
    case noHardwareUUID

    public var description: String {
        switch self {
        case .noPlatformExpert: "IOKit has no IOPlatformExpertDevice on this Mac"
        case .noHardwareUUID: "IOPlatformExpertDevice gives no readable IOPlatformUUID"
        }
    }
}
