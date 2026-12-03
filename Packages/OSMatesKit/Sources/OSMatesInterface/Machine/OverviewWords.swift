import Foundation
import OSMatesDomain
import OSMatesPresentation

// The words of a machine's Overview, its Info inspector and a creation's detail that depend on the machine.
public enum OverviewWords {
    // Why one of the Overview's actions is off, in its help tag; nil leaves the action's own help.
    public static func reason(_ refusal: MachineActionRefusal, of entry: LibraryEntry) -> String? {
        switch refusal {
        case .phase(.paused), .phase(.suspended): String(localized: "Resume it first.", bundle: .module)
        case .phase(.stopped), .phase(.failed): String(localized: "Start it first.", bundle: .module)
        case .phase(.starting), .phase(.waitingToStart): String(localized: "It is starting.", bundle: .module)
        case .phase(.stopping): String(localized: "It is shutting down.", bundle: .module)
        case .phase(.creating), .phase(.creationInterrupted):
            String(localized: "It is being created.", bundle: .module)
        case .compacting: String(localized: "Its disk is being compacted.", bundle: .module)
        case .moving: String(localized: "It is moving to another volume.", bundle: .module)
        case .phase(.offline): offline(entry.volume)
        case .disc(let reason): disc(reason)
        case .noDisc: String(localized: "Its drive is empty.", bundle: .module)
        case .origin(.template):
            String(localized: "A template never changes. Turn it back into a machine first.", bundle: .module)
        case .edition(let feature): EditionWords.requires(feature)
        default: nil
        }
    }

    // A machine whose volume is not attached (ADR-0159).
    public static func offline(_ volume: String?) -> String {
        guard let volume else { return String(localized: "Its volume isn’t attached.", bundle: .module) }
        return String(localized: "“\(volume)” isn’t attached. Attach it to use the machine.", bundle: .module)
    }

    // Why drive 1's disc cannot change now (ADR-0152).
    public static func disc(_ reason: DiscNotNow) -> String {
        switch reason {
        case .suspended:
            String(localized: "Its saved memory holds the drive: start it, or start it from its disk.", bundle: .module)
        case .paused: String(localized: "Resume it to change its disc.", bundle: .module)
        case .starting: String(localized: "It is starting.", bundle: .module)
        case .stopping: String(localized: "It is shutting down.", bundle: .module)
        case .creating: String(localized: "It is being created.", bundle: .module)
        case .changing: String(localized: "Its disc is changing.", bundle: .module)
        case .fromSpecFile:
            String(localized: "Its spec file keeps no disc: change it while the machine runs.", bundle: .module)
        case .atStart: String(localized: "It takes a disc at its start: shut it down first.", bundle: .module)
        }
    }

    public static func disc(_ block: LibraryEntry.DiscBlock) -> String {
        switch block {
        case .suspended: disc(DiscNotNow.suspended)
        case .paused: disc(DiscNotNow.paused)
        case .starting: disc(DiscNotNow.starting)
        case .stopping: disc(DiscNotNow.stopping)
        case .creating: disc(DiscNotNow.creating)
        case .changing: disc(DiscNotNow.changing)
        }
    }

    // A throwaway clone osmatesd kept when it stopped, with osmatesd's reason as it gives it (ADR-0082 point 11).
    public static func kept(because reason: String) -> String {
        String(localized: "Kept because \(reason).", bundle: .module)
    }

    public static var keptDetail: String {
        String(
            localized:
                "Its workspace’s changes come out when it shuts down after a start, which then deletes it. Delete Machine… deletes them with it.",
            bundle: .module)
    }

    // Who has used the machine and since when, or since when the person has it back (ADR-0085).
    public static func agent(_ lease: MachineLease) -> (title: String, detail: String) {
        if let since = lease.pausedSince {
            return (
                String(localized: "\(lease.holder.displayName) is paused", bundle: .module),
                String(localized: "You took control at \(Formats.time(since)).", bundle: .module)
            )
        }
        return (
            String(localized: "\(lease.holder.displayName) is using it", bundle: .module),
            String(localized: "Since \(Formats.time(lease.acquiredAt))", bundle: .module)
        )
    }

    // An agent's session the person can undo, after its lease ended.
    public static func session(of snapshot: SnapshotRecord) -> String {
        let agent = snapshot.session?.clientName ?? String(localized: "An agent", bundle: .module)
        return String(localized: "\(agent)’s session began at \(Formats.time(snapshot.createdAt)).", bundle: .module)
    }

    // What ssh needs before it reaches the machine; nil when nothing.
    public static func sshNote(_ entry: LibraryEntry) -> String? {
        guard entry.canOpenSSH else {
            return entry.isPaused || entry.isSuspended
                ? String(localized: "Resume it to reach it with ssh.", bundle: .module)
                : String(localized: "Start it to reach it with ssh.", bundle: .module)
        }
        return switch entry.system {
        case .macOS:
            String(
                localized:
                    "macOS needs Remote Login, in System Settings > General > Sharing in the machine, and, where its IPSW or this Mac was older than macOS 27, the guest agent from My Shared Files.",
                bundle: .module)
        case .windows:
            String(localized: "Windows needs OpenSSH Server, which OSMates does not install.", bundle: .module)
        case .freeBSD:
            String(
                localized: "FreeBSD has no OSMates guest agent: use ssh with the address in the machine’s console log.",
                bundle: .module)
        case .linux, nil: nil
        }
    }

    // What installs a guest agent that never answered: Windows from its OSMATES disc (ADR-0117), macOS from My Shared
    // Files, an imported Linux machine or one installed by hand from its OSMATES disc (ADR-0147 point 3, ADR-0204),
    // another Linux machine from its seed (ADR-0090). The command, where there is one, is for root in the guest.
    public static func agentInstall(_ system: GuestOperatingSystem, imported: Bool) -> (
        explanation: String, command: String?
    ) {
        switch (system, imported) {
        case (.windows, _):
            (
                String(
                    localized: "Sign in to Windows, open the OSMATES drive and run Install OSMates.", bundle: .module),
                nil
            )
        case (.macOS, _):
            (
                String(
                    localized: "Sign in to macOS, open My Shared Files and run OSMates Agent.pkg.", bundle: .module),
                nil
            )
        case (.linux, true):
            (
                String(localized: "It is not installed. Run this as root in the machine:", bundle: .module),
                AgentDisc.linuxInstallCommand
            )
        case (.linux, false):
            (
                String(
                    localized:
                        "It has never answered: the image may lack cloud-init, or systemd and OpenRC. Run this as root in the machine:",
                    bundle: .module),
                CloudInitSeed.manualInstallCommand
            )
        case (.freeBSD, _):
            (
                String(
                    localized:
                        "FreeBSD machines run without OSMates' guest agent: reach them with ssh, their screen and their keyboard.",
                    bundle: .module),
                nil
            )
        }
    }

    // A guest agent that answered says which it is; one that is updating, has a problem or never connected says so.
    public static func agent(_ agent: GuestAgentStatus) -> String {
        if agent.guest != nil, let identity = agent.identity {
            return identity.description
        }
        if case .updating(let version) = agent.update {
            return String(localized: "Updating to \(version)", bundle: .module)
        }
        if agent.identity != nil, let problem = agent.problem {
            return problem.description
        }
        return String(localized: "Not Connected", bundle: .module)
    }

    // Where the machine came from, for the Info inspector.
    public static func origin(_ entry: LibraryEntry) -> String? {
        if !entry.isInLibrary {
            return String(
                localized: "Runs from a spec file. Start it again from its file or its window.", bundle: .module)
        }
        if entry.isAgentSandbox {
            return String(
                localized:
                    "Deleted when it stops. It shares no folders or clipboard with this Mac, and its network access is never open.",
                bundle: .module)
        }
        if entry.isTemporary {
            return String(localized: "Deleted when it stops.", bundle: .module)
        }
        if entry.isTemplate {
            return String(
                localized:
                    "Never starts or changes. A machine made from it shares its disk until either writes, and keeps its own when the template goes.",
                bundle: .module)
        }
        return nil
    }

    // The lifetime row's title: a sandbox's preset, a temporary machine, a template, or one from a spec file.
    public static func lifetime(_ entry: LibraryEntry) -> String {
        guard entry.isInLibrary else { return LibraryWords.notInLibrary }
        if entry.isTemplate { return String(localized: "Template", bundle: .module) }
        return entry.isAgentSandbox ? LibraryWords.agentSandbox : LibraryWords.temporary
    }

    public static func clonedFrom(_ origin: MachineOrigin) -> String {
        guard let snapshot = origin.snapshot else { return "“\(origin.name)”" }
        return String(localized: "“\(origin.name)”, snapshot “\(snapshot)”", bundle: .module)
    }

    // The snapshots' count in words for a row's second line.
    public static func snapshots(_ count: Int) -> String {
        count == 1
            ? String(localized: "One snapshot", bundle: .module)
            : String(localized: "\(count) snapshots", bundle: .module)
    }

    // A disk's size beside what it takes on this Mac, as Finder's Get Info says both.
    public static func disk(size: UInt64, allocated: UInt64?) -> String {
        guard let allocated else { return Formats.size(size) }
        return String(
            localized: "\(Formats.size(size)), \(Formats.fileSize(allocated)) on this Mac", bundle: .module)
    }

    // What a macOS guest lacked, which its set-up left as provisioning set it (ADR-0125).
    public static func notSet(_ notSet: MacOSLocale.NotSet, names: [String: String]) -> String {
        var parts: [String] = []
        if let zone = notSet.timeZone {
            parts.append(String(localized: "time zone \(zone)", bundle: .module))
        }
        if let code = notSet.systemLanguage {
            parts.append(String(localized: "login window language \(CreatorWords.language(code))", bundle: .module))
        }
        parts += notSet.keyboardLayouts.map { String(localized: "keyboard \(names[$0] ?? $0)", bundle: .module) }
        return String(
            localized: "The machine lacked \(parts.formatted(.list(type: .and))), so its set-up left them.",
            bundle: .module)
    }

    // A creation's step as its progress names it, with what it measured where that is a size.
    public static func step(_ progress: CreationProgress, system: GuestOperatingSystem?) -> String {
        MachineStatus.Phase.creating(progress).title(system: system)
    }

    public static func interruption(_ interruption: CreationInterruption) -> String {
        switch interruption {
        case .installationFileNeeded(let name):
            String(
                localized: "OSMates stopped while it read “\(name)”. Resume, and choose the file again.",
                bundle: .module)
        case .installerStopped:
            String(
                localized: "The installation stopped, as when the Mac restarts. Resume starts it over.",
                bundle: .module)
        case .setUpStopped:
            String(
                localized: "The set-up stopped, as when the Mac restarts. Resume starts it again.", bundle: .module)
        case .failed(let explanation):
            explanation.description
        }
    }
}
