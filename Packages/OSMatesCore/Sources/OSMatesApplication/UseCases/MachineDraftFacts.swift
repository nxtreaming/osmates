import Foundation
import OSMatesDomain

// What the setup assistant's tools answer the model: the images the creator offers, this Mac's limits for one, and
// the Mac's edition. Short lines, since the on-device model's context is a few thousand tokens (ADR-0201).
public struct MachineDraftFacts: Sendable {
    public let templates: [MachineTemplate]
    public let host: HostCapacity
    // Nil until osmatesd said.
    public let entitlement: Entitlement?

    public init(templates: [MachineTemplate], host: HostCapacity, entitlement: Entitlement?) {
        self.templates = templates.filter(MachineDraft.offers)
        self.host = host
        self.entitlement = entitlement
    }

    // One line an image, of every system when `system` is nil.
    public func images(for system: GuestOperatingSystem?) -> String {
        let listed = templates.filter { system == nil || $0.system == system }
        guard !listed.isEmpty else { return "No image of that system." }
        return listed.map(line).joined(separator: "\n")
    }

    private func line(_ template: MachineTemplate) -> String {
        let defaults = template.defaults
        var text = "\(template.id): \(template.title). \(kind(of: template))."
        text += " Engines: \(template.engines.map(\.rawValue).joined(separator: ", "))."
        text += " Default \(defaults.cpuCount) CPUs, \(Self.size(defaults.memorySize)) memory,"
        text += " \(Self.size(defaults.diskSize)) disk."
        if template.acceleratedGraphics {
            text += " 3D on."
        }
        return text
    }

    private func kind(of template: MachineTemplate) -> String {
        switch template.source {
        case .cloudImage where template.isDesktop:
            "\(template.system.spoken) desktop, \(template.desktopTitle ?? ""), signs in by itself"
        case .cloudImage where template.installer != nil:
            "\(template.system.spoken) server installed from its ISO, no display"
        case .cloudImage:
            "\(template.system.spoken) server reached over SSH, no display"
        case .diskImage:
            "Linux from the person's own arm64 disk image file or URL"
        case .restoreImage:
            "macOS, Apple's newest for this Mac"
        case .installationMedia:
            "Windows, installed from Microsoft's ISO the person chooses"
        case .otherApp:
            "Another app's machine"
        case .installerDisc:
            "Linux installed by hand from the person's own arm64 ISO, in the machine's window"
        }
    }

    // What a machine of the image may have on this Mac, on `engine` or the image's own.
    public func limits(image: String, engine: VirtualMachineEngineKind?) -> String {
        guard let template = templates.first(where: { $0.id == image }) else {
            return "No image \(image). Call images for the ids."
        }
        var text = ""
        var onEngine = template
        if let engine {
            if let other = template.on(engine) {
                onEngine = other
            } else {
                let engines = template.engines.map(\.rawValue).joined(separator: ", ")
                text += "\(image) runs on \(engines) only. "
            }
        }
        let limits = ResourceLimits(of: onEngine, host: host)
        let kept = HostCapacity.memoryKeptForTheMac
        text += "\(image) on \(onEngine.engine.rawValue): CPUs \(limits.cpuCounts.lowerBound) to"
        text += " \(limits.cpuCounts.upperBound)."
        text += " Memory \(Self.size(limits.memorySizes.lowerBound)) to \(Self.size(limits.memorySizes.upperBound));"
        text += " this Mac has \(Self.size(host.memorySize)) and keeps \(Self.size(kept)) for itself."
        text += " Disk \(Self.size(onEngine.minimums.diskSize)) to \(Self.size(MachineConfiguration.maximumDiskSize))."
        let graphics =
            onEngine.system == .linux && onEngine.display != nil
            && host.offers(.acceleratedGraphics, engine: onEngine.engine, system: .linux)
        text += graphics ? " 3D: yes." : " 3D: no."
        return text
    }

    public func edition() -> String {
        let every = "Every edition makes every image listed, with 3D, network limits and shared folders."
        guard let entitlement else { return "This Mac's edition isn't known yet. \(every)" }
        let atOnce = entitlement.machineLimit.map { "\($0) machines at once" } ?? "any number of machines at once"
        return "This Mac runs OSMates \(entitlement.edition.title): \(atOnce). \(every)"
    }

    // Whole GiB, else MiB.
    static func size(_ bytes: UInt64) -> String {
        bytes >= 1 << 30 && bytes % (1 << 30) == 0 ? "\(bytes >> 30) GiB" : "\(bytes >> 20) MiB"
    }
}
