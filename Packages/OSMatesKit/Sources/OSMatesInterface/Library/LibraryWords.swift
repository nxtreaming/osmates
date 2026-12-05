import Foundation
import OSMatesDomain
import OSMatesPresentation

public enum LibraryWords {
    public static var machines: String { String(localized: "Machines", bundle: .module) }
    public static var templates: String { String(localized: "Templates", bundle: .module) }
    public static var temporary: String { String(localized: "Temporary", bundle: .module) }
    public static var notInLibrary: String { String(localized: "Not in Library", bundle: .module) }
    public static var agentSandbox: String { String(localized: "Agent Sandbox", bundle: .module) }
    public static var agents: String { String(localized: "Agents", bundle: .module) }
    public static var remoteMacs: String { String(localized: "Remote Macs", bundle: .module) }

    // A destination of the Agents section, or a paired Mac by its name.
    public static func title(of item: SidebarItem, remoteMacs: [RemoteMacsModel.Mac] = []) -> String? {
        switch item {
        case .machine: nil
        case .permissions: String(localized: "Permissions", bundle: .module)
        case .credentials: String(localized: "Credentials", bundle: .module)
        case .activity: String(localized: "Activity", bundle: .module)
        case .recordings: String(localized: "Recordings", bundle: .module)
        case .remoteMac(let id): remoteMacs.first { $0.id == id }?.name
        }
    }

    public static func symbolName(of item: SidebarItem) -> String {
        switch item {
        case .machine: "desktopcomputer"
        case .permissions: "person.badge.key"
        case .credentials: "key"
        case .activity: "list.bullet.rectangle"
        case .recordings: "record.circle"
        case .remoteMac: "macmini"
        }
    }

    // Disk 1 is the machine's own, 2 and on the disks an import brought (ADR-0147).
    public static func disk(_ number: Int) -> String {
        String(localized: "Disk \(number)", bundle: .module)
    }

    // The system of a machine osmatesd does not describe, as one from a spec file, is unknown.
    public static func system(_ system: GuestOperatingSystem?) -> String {
        switch system {
        case .linux: String(localized: "Linux", bundle: .module)
        case .macOS: String(localized: "macOS", bundle: .module)
        case .windows: String(localized: "Windows", bundle: .module)
        case .freeBSD: String(localized: "FreeBSD", bundle: .module)
        case nil: String(localized: "Unknown system", bundle: .module)
        }
    }

    public static func engine(_ engine: VirtualMachineEngineKind) -> String {
        switch engine {
        case .virtualization: String(localized: "Apple Virtualization", bundle: .module)
        case .hypervisor: String(localized: "OSMates", bundle: .module)
        }
    }

    // What an engine gives a machine of its system, as the creator, the info inspector and Settings name it (ADR-0187).
    public static func capability(_ capability: MachineCapability) -> String {
        switch capability {
        case .battery: String(localized: "the Mac’s battery", bundle: .module)
        case .fiveMouseButtons: String(localized: "back and forward mouse buttons", bundle: .module)
        case .sound: String(localized: "sound", bundle: .module)
        case .memorySnapshots: String(localized: "snapshots with memory and suspend", bundle: .module)
        case .rosetta: String(localized: "Rosetta", bundle: .module)
        case .secureBoot: String(localized: "Secure Boot", bundle: .module)
        case .acceleratedGraphics: String(localized: "3D acceleration", bundle: .module)
        case .camera: String(localized: "a camera", bundle: .module)
        case .securityKey: String(localized: "a security key", bundle: .module)
        case .nestedVirtualization: String(localized: "nested virtualization", bundle: .module)
        }
    }

    public static func capabilities(_ capabilities: [MachineCapability]) -> String {
        capabilities.map(capability).formatted(.list(type: .and))
    }

    public static func engineNote(_ facts: EngineFacts) -> String? {
        switch (facts.has.isEmpty, facts.lacks.isEmpty) {
        case (true, true): nil
        case (false, true): String(localized: "With \(capabilities(facts.has)).", bundle: .module)
        case (true, false): String(localized: "Without \(capabilities(facts.lacks)).", bundle: .module)
        case (false, false):
            String(
                localized: "With \(capabilities(facts.has)). Without \(capabilities(facts.lacks)).", bundle: .module)
        }
    }

    // No vendor's logo: a symbol for the kind of system, and a window for a machine with a display.
    public static func symbolName(of entry: LibraryEntry) -> String {
        switch entry.system {
        case .macOS: "desktopcomputer"
        case .windows: "pc"
        case .linux, .freeBSD: entry.hasDisplay ? "macwindow" : "terminal"
        case nil: "questionmark.square.dashed"
        }
    }

    // The row's second line: the machine's phase, or a creation's step and how far it is.
    public static func status(of entry: LibraryEntry) -> String {
        entry.status.phase.title(system: entry.system)
    }

    // What VoiceOver reads after the name: the phase, then the overlays, as "Running, Claude Code is using it".
    public static func accessibilityStatus(of entry: LibraryEntry) -> String {
        let overlays = entry.status.overlays.map(\.title)
        return ([status(of: entry)] + overlays).joined(separator: ", ")
    }

    // The words a search matches, as the row and its detail show them.
    public static var rowWords: LibraryModel.RowWords {
        LibraryModel.RowWords(status: { status(of: $0) }, system: { system($0) })
    }

    public static func searchPrompt(_ scope: SidebarItem.Scope) -> String {
        switch scope {
        case .machines: String(localized: "Search Machines", bundle: .module)
        case .permissions: String(localized: "Search Permissions", bundle: .module)
        case .credentials: String(localized: "Search Credentials", bundle: .module)
        case .activity: String(localized: "Search Activity", bundle: .module)
        case .recordings: String(localized: "Search Recordings", bundle: .module)
        }
    }

    // The Permissions row's badge as VoiceOver reads it: the badge alone reads only the number.
    public static func waiting(_ count: Int) -> String {
        String(localized: "\(count) waiting", bundle: .module, comment: "Questions of agents that wait for an answer")
    }

    public static var noMachines: String { String(localized: "No Machines", bundle: .module) }
    public static var noMachinesDescription: String {
        String(
            localized:
                "Create a desktop for yourself or machines for your AI agents, or drop an ISO or IPSW file here.",
            bundle: .module)
    }
    public static var getStarted: String { String(localized: "Get Started…", bundle: .module) }
    public static var newMachine: String { String(localized: "New Machine…", bundle: .module) }
    public static var open: String { String(localized: "Open…", bundle: .module) }
    public static var noMachineSelected: String { String(localized: "No Machine Selected", bundle: .module) }
    public static var loading: String { String(localized: "Loading Machines", bundle: .module) }

    public static func waitingFile(_ name: String) -> String {
        String(localized: "“\(name)” opens in the creator once the background service answers.", bundle: .module)
    }

    public static var overview: String { String(localized: "Overview", bundle: .module) }
    public static var snapshots: String { String(localized: "Snapshots", bundle: .module) }

    public static func title(of view: LibraryNavigation.MachineView) -> String {
        switch view {
        case .overview: overview
        case .snapshots: snapshots
        }
    }

    // A disc in drive 1 is changed rather than inserted.
    public static func title(of action: MachineAction, hasDisc: Bool) -> String {
        action == .insertDisc && hasDisc ? String(localized: "Change Disc…", bundle: .module) : action.title
    }
}
