import Foundation
import OSMatesApplication
import OSMatesDomain
import Security

// Reads programs' signatures with Security: of a running process by its identifier, checked against its start time
// before and after, or of a file (ADR-0077 point 2).
public struct SystemCodeIdentity: CodeIdentityReader {
    private let processes: SystemProcessMonitor
    // The requirement OSMates' command-line tool satisfies: this process's team and the tool's identifier.
    private let commandLine: String?

    // The team is OSMates' own, from this process's signature.
    public init(processes: SystemProcessMonitor, commandLineIdentifier: String) {
        self.init(processes: processes, commandLineIdentifier: commandLineIdentifier, team: Self.ownTeam())
    }

    // Another build's team, which a test that this process is not signed by names.
    init(processes: SystemProcessMonitor, commandLineIdentifier: String, team: String?) {
        self.processes = processes
        commandLine = team.map { team in
            "identifier \"\(commandLineIdentifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        }
    }

    public func signature(of process: MachineOwner) -> CodeSignature? {
        guard processes.owner(process.processIdentifier) == process, let code = Self.code(of: process) else {
            return nil
        }
        let signature = Self.signature(of: code)
        guard processes.owner(process.processIdentifier) == process else { return nil }
        return signature
    }

    public func isCommandLineTool(_ process: MachineOwner) -> Bool {
        guard let requirement = commandLine.flatMap(Self.requirement),
            processes.owner(process.processIdentifier) == process,
            let code = Self.code(of: process)
        else { return false }
        let satisfies = SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        return satisfies && processes.owner(process.processIdentifier) == process
    }

    public func signature(ofExecutable path: String) throws -> CodeSignature {
        var code: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(URL(filePath: path) as CFURL, [], &code)
        guard status == errSecSuccess, let code else {
            throw CodeIdentityError.unreadable(path, Self.message(status))
        }
        let validity = SecStaticCodeCheckValidity(code, [], nil)
        return Self.signature(of: code, validity: validity, path: path)
    }

    private static func code(of process: MachineOwner) -> SecCode? {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: process.processIdentifier)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess else { return nil }
        return code
    }

    private static func signature(of code: SecCode) -> CodeSignature? {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        return signature(of: staticCode, validity: SecCodeCheckValidity(code, [], nil), path: nil)
    }

    // Code that is not valid, or has no signature, is known by its path only.
    private static func signature(of code: SecStaticCode, validity: OSStatus, path: String?) -> CodeSignature {
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation | kSecCSRequirementInformation))
        _ = SecCodeCopySigningInformation(code, flags, &information)
        let info = (information as? [String: Any]) ?? [:]
        let executable =
            (info[kSecCodeInfoMainExecutable as String] as? URL)?.path(percentEncoded: false) ?? path ?? ""
        guard validity == errSecSuccess, let identifier = info[kSecCodeInfoIdentifier as String] as? String else {
            return CodeSignature(executable: executable, isSigned: false)
        }
        let certificates = (info[kSecCodeInfoCertificates as String] as? [SecCertificate]) ?? []
        let leaf = certificates.first
        let platform = (info[kSecCodeInfoPlatformIdentifier as String] as? NSNumber)?.intValue ?? 0
        return CodeSignature(
            executable: executable, identifier: identifier,
            teamIdentifier: info[kSecCodeInfoTeamIdentifier as String] as? String, isPlatform: platform != 0,
            isApple: satisfies(code, "anchor apple"), isAdHoc: certificates.isEmpty,
            designatedRequirement: designatedRequirement(of: code),
            codeDirectoryHash: (info[kSecCodeInfoUnique as String] as? Data).map(hexadecimal),
            organization: leaf.flatMap(organization), signer: leaf.flatMap(summary),
            bundleName: bundleName(of: executable))
    }

    private static func designatedRequirement(of code: SecStaticCode) -> String? {
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement else {
            return nil
        }
        var text: CFString?
        guard SecRequirementCopyString(requirement, [], &text) == errSecSuccess else { return nil }
        return text as String?
    }

    private static func satisfies(_ code: SecStaticCode, _ text: String) -> Bool {
        guard let requirement = requirement(text) else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static func requirement(_ text: String) -> SecRequirement? {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    // The organization in the leaf certificate's subject, such as Anthropic PBC.
    private static func organization(of certificate: SecCertificate) -> String? {
        let keys = [kSecOIDX509V1SubjectName] as CFArray
        guard let values = SecCertificateCopyValues(certificate, keys, nil) as? [String: Any],
            let subject = values[kSecOIDX509V1SubjectName as String] as? [String: Any],
            let fields = subject[kSecPropertyKeyValue as String] as? [[String: Any]]
        else { return nil }
        return fields.first { ($0[kSecPropertyKeyLabel as String] as? String) == (kSecOIDOrganizationName as String) }?[
            kSecPropertyKeyValue as String] as? String
    }

    private static func summary(of certificate: SecCertificate) -> String? {
        SecCertificateCopySubjectSummary(certificate) as String?
    }

    // An app bundle's name, when the code is the bundle's main executable.
    private static func bundleName(of executable: String) -> String? {
        let macOS = URL(filePath: executable).deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents",
            bundle.pathExtension == "app", let info = Bundle(url: bundle)?.infoDictionary
        else { return nil }
        return (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String)
    }

    private static func ownTeam() -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
            SecCodeCopySigningInformation(
                staticCode, SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)), &information)
                == errSecSuccess
        else { return nil }
        return (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private static func hexadecimal(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func message(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
    }
}

public enum CodeIdentityError: Error, CustomStringConvertible {
    case unreadable(String, String)

    public var description: String {
        switch self {
        case .unreadable(let path, let reason): "The signature of \(path) cannot be read: \(reason)"
        }
    }
}
