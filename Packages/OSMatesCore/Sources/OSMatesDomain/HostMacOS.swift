import Foundation

// What macOS 27 adds over OSMates' floor, macOS 26.4, each with the version it needs. A gate reads
// `HostMacOS.has(_:)` together with `#available`, so that a test on a newer Mac can take the older branch; once the
// floor reaches a feature's version, deleting its case lists every gate to remove (ADR-0221).
public enum MacOSFeature: String, Codable, CaseIterable, Hashable, Sendable {
    // AccessoryAccess and VZUSBPassthroughDevice, on both engines (ADR-0191, ADR-0192).
    case usbPassthrough
    // VZCustomVirtioDevice: 3D and video decode for Linux on Apple Virtualization (ADR-0157, ADR-0210).
    case linuxGraphicsOnVirtualization
    // VZEFIVariableStore's Secure Boot calls (ADR-0167).
    case linuxSecureBootOnVirtualization
    // VZMacGuestProvisioningOptions: the account and the agent on a macOS guest's first boot (ADR-0080).
    case macGuestProvisioning
    // A macOS 27 guest installs and runs from macOS 26.6 on (Apple, forum thread 830118).
    case macOS27Guests
    // hv_vcpu_get_wait_for_interrupt_time (ADR-0076).
    case guestWaitTime
    // hv_vcpu_get_serror and hv_vcpu_set_serror (ADR-0064).
    case pendingSError
    // HV_SYS_REG_ID_AA64PFR2_EL1, ID_AA64ISAR2_EL1, ID_AA64MMFR3_EL1 and ID_AA64MMFR4_EL1 (ADR-0096).
    case processorRegisters27
    // MetricKit's MetricManager, in place of MXMetricManager (ADR-0126).
    case metricManager
    // LanguageModelSession's respond with ContextOptions (ADR-0201).
    case languageModelContextOptions
    // AVAudioEngine's withAudioUnit, withAUAudioUnit and connectNode.
    case audioUnitAccess
    // kCGImageSourceAllowableTypes for one call (ADR-0045).
    case imageTypeAllowList
    // AVSampleBufferVideoRenderer's Receiver, in place of enqueue (ADR-0174).
    case sampleBufferReceiver

    public var minimum: MacOSVersion {
        switch self {
        case .macOS27Guests: MacOSVersion(26, 6)
        case .usbPassthrough, .linuxGraphicsOnVirtualization, .linuxSecureBootOnVirtualization, .macGuestProvisioning,
            .guestWaitTime, .pendingSError, .processorRegisters27, .metricManager, .languageModelContextOptions,
            .audioUnitAccess, .imageTypeAllowList, .sampleBufferReceiver:
            MacOSVersion(27)
        }
    }

    // What a person reads after "This Mac doesn't offer"; nil for a swap the person never sees.
    public var spoken: String? {
        switch self {
        case .usbPassthrough: "USB devices in machines"
        case .linuxGraphicsOnVirtualization: "3D acceleration on Apple Virtualization"
        case .linuxSecureBootOnVirtualization: "Secure Boot on Apple Virtualization"
        case .macGuestProvisioning: "unattended macOS setup"
        case .macOS27Guests, .guestWaitTime, .pendingSError, .processorRegisters27, .metricManager,
            .languageModelContextOptions, .audioUnitAccess, .imageTypeAllowList, .sampleBufferReceiver:
            nil
        }
    }
}

// The macOS this Mac runs, as osmatesd reads it once and hands the app, the command line, MCP and each worker, so that
// none of them decides on its own (ADR-0221).
public struct HostMacOS: Codable, Hashable, Sendable, CustomStringConvertible {
    public var version: MacOSVersion

    public init(_ version: MacOSVersion) {
        self.version = version
    }

    public init(_ version: OperatingSystemVersion) {
        self.init(MacOSVersion(version.majorVersion, version.minorVersion, version.patchVersion))
    }

    // OSMates' floor, which LaunchServices enforces through LSMinimumSystemVersion.
    public static let floor = HostMacOS(MacOSVersion(26, 4))
    // A Mac with every feature: what a caller that does not ask about the host, such as a test or a preview, takes.
    public static let everyFeature = HostMacOS(MacOSFeature.allCases.map(\.minimum).max() ?? MacOSVersion(27))

    public func has(_ feature: MacOSFeature) -> Bool {
        version >= feature.minimum
    }

    // "This Mac doesn't offer USB devices in machines, which needs macOS 27 or later."
    public static func unavailable(_ feature: MacOSFeature) -> String {
        switch feature {
        case .macOS27Guests:
            "This Mac doesn't install or run macOS 27, which needs \(needs(feature))."
        default:
            "This Mac doesn't offer \(feature.spoken ?? feature.rawValue), which needs \(needs(feature))."
        }
    }

    // "macOS 27 or later".
    public static func needs(_ feature: MacOSFeature) -> String {
        "macOS \(feature.minimum.shortDescription) or later"
    }

    public var description: String { "macOS \(version)" }

    // The lower of the two: a test may lower the Mac's own version, never raise it.
    public func lowered(to test: MacOSVersion?) -> HostMacOS {
        guard let test, test < version else { return self }
        return HostMacOS(test)
    }
}

extension MacOSVersion {
    public init(_ major: Int, _ minor: Int = 0, _ patch: Int = 0) {
        self.init(components: patch == 0 ? [major, minor] : [major, minor, patch])
    }

    // "27" for 27.0, "26.6" for 26.6.0.
    public var shortDescription: String {
        let last = components.lastIndex { $0 != 0 } ?? 0
        return components[...last].map(String.init).joined(separator: ".")
    }
}
