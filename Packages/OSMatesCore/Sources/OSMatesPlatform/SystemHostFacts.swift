import Darwin
import Darwin.membership
import Foundation
import OSMatesApplication
import OSMatesDomain
import SystemConfiguration

// The Mac as sysctl, Locale and the frameworks describe it; never its serial number, hardware UUID or network names
// (ADR-0100 point 8).
public struct SystemHostFacts: HostFacts {
    public static let virtualization = "/System/Library/Frameworks/Virtualization.framework"

    public init() {}

    public func facts() -> HostDescription {
        HostDescription(
            model: Self.string("hw.model") ?? "", chip: Self.string("machdep.cpu.brand_string") ?? "",
            memory: Self.integer("hw.memsize").map(UInt64.init) ?? 0,
            performanceCores: Self.integer("hw.perflevel0.physicalcpu") ?? 0,
            efficiencyCores: Self.integer("hw.perflevel1.physicalcpu") ?? 0,
            macOS: Self.string("kern.osproductversion") ?? "", macOSBuild: Self.string("kern.osversion") ?? "",
            locale: Locale.current.identifier, hypervisorSupport: Self.integer("kern.hv_support") == 1,
            virtualizationVersion: Bundle(path: Self.virtualization)?.object(forInfoDictionaryKey: "CFBundleVersion")
                as? String,
            isAdministrator: Self.isAdministrator)
    }

    public func personalTerms() -> HostTerms {
        HostTerms(
            home: NSHomeDirectory(), userName: NSUserName(), fullName: NSFullUserName(),
            computerName: SCDynamicStoreCopyComputerName(nil, nil) as String?,
            localHostName: SCDynamicStoreCopyLocalHostName(nil) as String?)
    }

    // "27.0.1 (26A434)", as suspensions and snapshots with memory record it (ADR-0104).
    public static var system: HostSystem {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let patch = version.patchVersion > 0 ? ".\(version.patchVersion)" : ""
        return HostSystem(
            version: "\(version.majorVersion).\(version.minorVersion)\(patch)", build: string("kern.osversion") ?? "")
    }

    // The macOS this process runs on, which osmatesd hands every client and worker (ADR-0221).
    public static var macOS: HostMacOS {
        HostMacOS(ProcessInfo.processInfo.operatingSystemVersion)
    }

    // The admin group, which reads the unified log and the system's reports. getgroups(2) returns 16 groups at most,
    // and an account can be in more.
    public static var isAdministrator: Bool {
        var user = [UInt8](repeating: 0, count: 16)
        var admin = [UInt8](repeating: 0, count: 16)
        var member: Int32 = 0
        guard mbr_uid_to_uuid(getuid(), &user) == 0, mbr_gid_to_uuid(80, &admin) == 0,
            mbr_check_membership(user, admin, &member) == 0
        else { return false }
        return member != 0
    }

    static func string(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    static func integer(_ name: String) -> Int? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0 else { return nil }
        switch size {
        case 4:
            var value: Int32 = 0
            return sysctlbyname(name, &value, &size, nil, 0) == 0 ? Int(value) : nil
        case 8:
            var value: Int64 = 0
            return sysctlbyname(name, &value, &size, nil, 0) == 0 ? Int(value) : nil
        default:
            return nil
        }
    }
}
