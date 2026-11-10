import Foundation

// The system volume's BitLocker as the Windows agent reads it through WMI's Win32_EncryptableVolume (ADR-0172). The
// guest is untrusted: each value is a code or a count in Microsoft's range, else the answer is refused.
public struct BitLockerStatus: Codable, Hashable, Sendable {
    public var present: Bool
    // GetConversionStatus: 0 FullyDecrypted to 5 DecryptionPaused.
    public var conversion: Int?
    // GetProtectionStatus: 0 unprotected or key in the clear, 1 protected, 2 unknown.
    public var protection: Int?
    // A protector of type 1, 4, 5 or 6, which the TPM unseals.
    public var tpmProtector: Bool?
    // GetSuspendCount while the protectors are disabled: restarts left, 0 until someone resumes them.
    public var suspendCount: Int?

    public static let conversions = 0...5
    public static let protections = 0...2
    public static let suspendCounts = 0...15

    public init(
        present: Bool, conversion: Int? = nil, protection: Int? = nil, tpmProtector: Bool? = nil,
        suspendCount: Int? = nil
    ) {
        self.present = present
        self.conversion = conversion
        self.protection = protection
        self.tpmProtector = tpmProtector
        self.suspendCount = suspendCount
    }

    public static let absent = BitLockerStatus(present: false)

    // Why the values cannot be Windows', or nil.
    public var violation: String? {
        if let conversion, !Self.conversions.contains(conversion) { return "a conversion status of \(conversion)" }
        if let protection, !Self.protections.contains(protection) { return "a protection status of \(protection)" }
        if let suspendCount, !Self.suspendCounts.contains(suspendCount) { return "a suspend count of \(suspendCount)" }
        if present, conversion == nil || protection == nil || tpmProtector == nil {
            return "a BitLocker volume without its conversion, protection or protectors"
        }
        return nil
    }

    // Protected again by the TPM: no suspension left, and a protector the TPM unseals.
    public var isProtectedByTPM: Bool {
        present && tpmProtector == true && suspendCount == nil
    }
}

public enum BitLockerRequest: Codable, Hashable, Sendable {
    case status
    // DisableKeyProtectors for that many restarts, 1 to 15, on a volume that needs it.
    case suspend(reboots: Int)
    // EnableKeyProtectors, which reseals the TPM protectors to this start, then the status.
    case resume
}

public enum BitLockerAnswer: Codable, Hashable, Sendable {
    case status(BitLockerStatus)
    case suspended(reboots: Int)
    case alreadySuspended(reboots: Int)
    case notNeeded(BitLockerNotNeeded)
}
