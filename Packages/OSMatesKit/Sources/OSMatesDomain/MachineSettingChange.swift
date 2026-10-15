import Foundation

// osmatesd checks it, the running machine's worker applies it, and then osmatesd records it (ADR-0045).
public enum MachineSettingChange: Codable, Hashable, Sendable {
    case clipboard(ClipboardSharing)
    // Adds a share, or replaces the one of its name (ADR-0043).
    case share(SharedFolder)
    case unshare(name: String)
    // How Command reaches a Windows or Linux guest from its window (ADR-0054).
    case shortcuts(ShortcutProfile)

    // Against the machine as it is before the change.
    public func validate(for spec: VirtualMachineSpec) throws {
        switch self {
        case .clipboard(let sharing):
            try sharing.validate(for: spec.guestSystem)
        case .share:
            guard spec.boot.engine == .hypervisor else { throw SharedFolderError.notOnThisEngine }
            try SharedFolder.validate(applied(to: spec.shares ?? []))
        case .unshare(let name):
            guard (spec.shares ?? []).contains(where: { $0.name.lowercased() == name.lowercased() }) else {
                throw SharedFolderError.noSuchShare(name)
            }
        case .shortcuts:
            try ShortcutProfile.validate(for: spec.system)
        }
    }

    public func apply(to configuration: inout MachineConfiguration) {
        switch self {
        case .clipboard(let sharing): configuration.clipboard = sharing
        case .share, .unshare: configuration.shares = applied(to: configuration.shares)
        case .shortcuts(let profile): configuration.shortcuts = profile
        }
    }

    public func apply(to spec: inout VirtualMachineSpec) {
        switch self {
        case .clipboard(let sharing): spec.clipboard = sharing
        case .share, .unshare: spec.shares = applied(to: spec.shares ?? [])
        case .shortcuts(let profile): spec.shortcuts = profile
        }
    }

    // A replaced share keeps its place.
    public func applied(to shares: [SharedFolder]) -> [SharedFolder] {
        switch self {
        case .clipboard, .shortcuts:
            return shares
        case .share(let share):
            var shares = shares
            if let index = shares.firstIndex(where: { $0.name.lowercased() == share.name.lowercased() }) {
                shares[index] = share
            } else {
                shares.append(share)
            }
            return shares
        case .unshare(let name):
            return shares.filter { $0.name.lowercased() != name.lowercased() }
        }
    }
}

extension MachineSettingChange: CustomStringConvertible {
    public var description: String {
        switch self {
        case .clipboard(let sharing): "clipboard \(sharing.rawValue)"
        case .share(let share):
            "share \(share.name) at \(share.folder.path(percentEncoded: false))" + (share.readOnly ? ", read-only" : "")
        case .unshare(let name): "unshare \(name)"
        case .shortcuts(let profile): "shortcuts \(profile.rawValue)"
        }
    }
}
