import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation

// The app's words for what the presentation models give as values; the creator's own are `CreatorWords` (ADR-0047).
enum CreationText {
    // Files and free space, as Finder counts them.
    static func bytes(_ count: UInt64) -> String {
        Formats.fileSize(count)
    }

    // Memory and disks, which the person sets in whole gibibytes.
    static func size(_ count: UInt64) -> String {
        Formats.size(count)
    }

    static func system(_ system: GuestOperatingSystem?) -> String {
        switch system {
        case .linux: String(localized: "Linux")
        case .macOS: String(localized: "macOS")
        case .windows: String(localized: "Windows")
        case .freeBSD: String(localized: "FreeBSD")
        case nil: String(localized: "Unknown system")
        }
    }

    // No vendor's logo: a symbol for the kind of system.
    static func symbol(_ system: GuestOperatingSystem?) -> String {
        switch system {
        case .linux, .freeBSD: "terminal"
        case .macOS: "desktopcomputer"
        case .windows: "display"
        case nil: "rectangle.on.rectangle"
        }
    }

    // The shared status word (ADR-0047 point 2).
    static func state(_ state: LibraryEntry.State, system: GuestOperatingSystem? = nil) -> String {
        MachineStatus.Phase(MachineCondition.Phase(state)).title(system: system)
    }

    // A row's word for a machine's state, or a creation's step, which a search matches.
    static func status(_ item: LibraryEntry) -> String {
        if item.waitsForWindows, let wait = item.shutdownWait, wait.work == .installingUpdates {
            return MachineStatus.Overlay.installingUpdates(percent: wait.percent).title
        }
        guard let progress = item.progress else {
            let state = state(item.state, system: item.system)
            guard let control = item.control else { return state }
            // The agent that uses the machine, which the search finds too (ADR-0085).
            return control.isPaused
                ? String(localized: "\(state), “\(control.name)” paused")
                : String(localized: "\(state), used by “\(control.name)”")
        }
        let text = self.progress(progress, system: item.system)
        return item.installationPause == nil ? text : String(localized: "\(text), paused")
    }

    static func progress(_ progress: CreationProgress, system: GuestOperatingSystem?) -> String {
        let amount =
            if let completed = progress.completed, let total = progress.total {
                String(localized: "\(bytes(completed)) of \(bytes(total))")
            } else if let completed = progress.completed {
                bytes(completed)
            } else {
                ""
            }
        switch progress.phase {
        case .preparing: return String(localized: "Preparing")
        case .downloading:
            return amount.isEmpty ? String(localized: "Downloading") : String(localized: "Downloading, \(amount)")
        case .verifying: return String(localized: "Verifying the image")
        case .unpacking: return String(localized: "Unpacking the image")
        case .copying: return String(localized: "Copying the installation file, \(amount)")
        case .waitingForMacOS: return String(localized: "Waiting for a macOS machine to stop")
        case .waitingForMachine: return String(localized: "Waiting for a machine to stop")
        case .installing:
            return system == .windows ? String(localized: "Installing Windows") : String(localized: "Installing macOS")
        case .installingDesktop:
            return progress.fraction.map { String(localized: "Installing the desktop, \(Int(($0 * 100).rounded()))%") }
                ?? String(localized: "Installing the desktop")
        case .installingLinux(let installer): return String(localized: "Installing \(installer.title)")
        case .settingUpTemplate: return String(localized: "Setting up the template")
        case .startingMacOS: return String(localized: "Starting macOS for the first time")
        case .installingGuestAgent: return String(localized: "Installing the guest agent")
        case .copyingXcode: return String(localized: "Copying Xcode")
        case .settingUpXcode: return String(localized: "Setting up Xcode")
        case .downloadingSimulator: return String(localized: "Downloading the iOS Simulator")
        case .readingMachine: return String(localized: "Reading the machine")
        case .converting: return String(localized: "Converting the disk, \(amount)")
        case .finishing: return String(localized: "Finishing")
        case .stopping: return String(localized: "Stopping the installation")
        }
    }

    static func interruption(_ interruption: CreationInterruption) -> String {
        switch interruption {
        case .installationFileNeeded(let name):
            String(localized: "OSMates stopped while it read \(name). Resume, and choose the file again.")
        case .installerStopped:
            String(localized: "The installation stopped, as when the Mac restarts. Resume starts it over.")
        case .setUpStopped:
            String(localized: "The set-up stopped, as when the Mac restarts. Resume starts it again.")
        case .failed(let explanation):
            explanation.description
        }
    }

    static func language(_ tag: String) -> String {
        CreatorWords.language(tag)
    }

    static func region(_ tag: String) -> String {
        CreatorWords.region(tag)
    }

    // What a macOS guest lacked, which its set-up left as provisioning set it (ADR-0125).
    static func notSet(_ notSet: MacOSLocale.NotSet, names: [String: String]) -> String {
        var parts: [String] = []
        if let zone = notSet.timeZone {
            parts.append(String(localized: "time zone \(zone)"))
        }
        if let code = notSet.systemLanguage {
            parts.append(String(localized: "login window language \(language(code))"))
        }
        parts += notSet.keyboardLayouts.map { String(localized: "keyboard \(names[$0] ?? $0)") }
        return String(localized: "The guest lacked \(parts.formatted(.list(type: .and))), so its set-up left them.")
    }

    static func keyboards(_ keyboards: [WindowsKeyboard]) -> String {
        CreatorWords.keyboards(keyboards)
    }

    static func display(_ display: DisplaySpec?) -> String {
        CreatorWords.display(display)
    }
}
