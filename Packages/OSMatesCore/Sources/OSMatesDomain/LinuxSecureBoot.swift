import Foundation

// A Linux machine's Secure Boot on Virtualization.framework, with the framework's default keys; OSMates holds none of
// its own (ADR-0167). Absent, OSMates leaves the machine's variable store as the firmware makes it.
public enum LinuxSecureBoot {
    // A loader signed under the 2023 CA alone, as Fedora 44's shim, has not started its system on Apple's firmware.
    public static let startedUnder: Set<String> = [SecureBootCertificate.microsoftUEFICA2011.name]

    // A new machine's setting from its request and the db certificates its loader's signatures reach: on for a loader
    // signed under a CA of `startedUnder`, absent for another, off when the request says so. On for an unsigned loader
    // is refused, with its location.
    public static func forNewMachine(requested: Bool?, signers: [String]?, loader: String?) throws(SecureBootError)
        -> Bool?
    {
        let signed = !(signers ?? []).isEmpty
        switch requested {
        case false?: return false
        case true?:
            guard signed else { throw .unsignedLoader(loader) }
            return true
        case nil: return startsByDefault(signers) ? true : nil
        }
    }

    public static func startsByDefault(_ signers: [String]?) -> Bool {
        !startedUnder.isDisjoint(with: signers ?? [])
    }
}

public enum SecureBootError: Error, Equatable, Sendable, CustomStringConvertible {
    case notOnThisMachine
    // Apple Virtualization's needs macOS 27 on the Mac (ADR-0221).
    case needsMacOS
    // The location of the loader the firmware would find, when the image has one.
    case unsignedLoader(String?)

    public var description: String {
        switch self {
        case .notOnThisMachine:
            "Secure Boot is set only on Linux machines. A Windows machine always has it on, and a Mac checks its own "
                + "startup."
        case .needsMacOS:
            HostMacOS.unavailable(.linuxSecureBootOnVirtualization)
        case .unsignedLoader(let loader?):
            "Secure Boot would stop this image: its \(loader) is not signed with a key the firmware trusts."
        case .unsignedLoader(nil):
            "Secure Boot would stop this image: it has no boot loader signed with a key the firmware trusts."
        }
    }
}
