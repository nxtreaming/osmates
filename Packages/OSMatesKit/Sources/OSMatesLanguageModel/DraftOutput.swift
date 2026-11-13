import Foundation
import FoundationModels
import OSMatesDomain

// The draft as the model generates it, in this order: the system before the image, the image before what it is given
// (ADR-0201). Guided generation fills it by constrained sampling, so it always reads; the catalog and this Mac's limits
// are checked after, by `MachineDraft.fitted`.
@Generable(description: "A new virtual machine for the person's request")
struct DraftOutput {
    var system: DraftSystem
    @Guide(description: "An image id from the images tool")
    var image: String
    @Guide(description: "hypervisor only for a Linux server that needs the Mac's battery or sound")
    var engine: DraftEngine?
    @Guide(description: "Virtual CPUs", .range(1...64))
    var cpus: Int
    @Guide(description: "Memory in GiB", .range(1...512))
    var memoryGiB: Int
    @Guide(description: "Disk in GiB", .range(4...2048))
    var diskGiB: Int
    @Guide(description: "True only when the person needs 3D graphics")
    var graphics3D: Bool
    var network: DraftNetwork
    @Guide(description: "What an allowlist lets the machine reach", .maximumCount(3))
    var allow: [DraftPreset]
    @Guide(description: "Folders of the Mac to share, only when the person mentions their files", .maximumCount(4))
    var shares: [DraftShare]
    @Guide(description: "One or two sentences to the person about this machine")
    var note: String
}

@Generable
enum DraftSystem {
    case linux, windows, macOS

    var system: GuestOperatingSystem {
        switch self {
        case .linux: .linux
        case .windows: .windows
        case .macOS: .macOS
        }
    }
}

@Generable
enum DraftEngine {
    case virtualization, hypervisor

    var engine: VirtualMachineEngineKind {
        switch self {
        case .virtualization: .virtualization
        case .hypervisor: .hypervisor
        }
    }
}

@Generable
enum DraftNetwork {
    case open, allowlist, blocked

    var mode: EgressMode {
        switch self {
        case .open: .open
        case .allowlist: .allowlist
        case .blocked: .blocked
        }
    }
}

@Generable
enum DraftPreset {
    case packages, github, models

    var preset: EgressPreset {
        switch self {
        case .packages: .packages
        case .github: .github
        case .models: .models
        }
    }
}

@Generable
struct DraftShare {
    @Guide(description: "A short folder name, such as Builds")
    var name: String
    var readOnly: Bool
    @Guide(description: "What the folder is for")
    var purpose: String
}

extension DraftOutput {
    // Sizes past any Mac's stay large enough for the fitting to refuse or clamp, without overflowing.
    var draft: MachineDraft {
        MachineDraft(
            system: system.system, image: image.trimmingCharacters(in: .whitespacesAndNewlines),
            engine: engine?.engine, cpuCount: cpus, memorySize: Self.gibibytes(memoryGiB),
            diskSize: Self.gibibytes(diskGiB), acceleratedGraphics: graphics3D ? true : nil,
            egress: EgressPolicy(
                mode: network.mode, rules: allow.compactMap { try? EgressRule(destination: .preset($0.preset)) }),
            shares: shares.map { ShareSuggestion(name: $0.name, readOnly: $0.readOnly, purpose: $0.purpose) },
            note: note)
    }

    private static func gibibytes(_ count: Int) -> UInt64 {
        UInt64(min(max(count, 0), 1 << 20)) << 30
    }
}
