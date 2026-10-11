import Foundation

// osmatesd checks it, the running machine's worker applies it, and then osmatesd records it (ADR-0045).
public enum MachineSettingChange: Codable, Hashable, Sendable {
    case clipboard(ClipboardSharing)

    public func validate(for system: GuestOperatingSystem?) throws {
        switch self {
        case .clipboard(let sharing): try sharing.validate(for: system)
        }
    }

    public func apply(to configuration: inout MachineConfiguration) {
        switch self {
        case .clipboard(let sharing): configuration.clipboard = sharing
        }
    }

    public func apply(to spec: inout VirtualMachineSpec) {
        switch self {
        case .clipboard(let sharing): spec.clipboard = sharing
        }
    }
}

extension MachineSettingChange: CustomStringConvertible {
    public var description: String {
        switch self {
        case .clipboard(let sharing): "clipboard \(sharing.rawValue)"
        }
    }
}
