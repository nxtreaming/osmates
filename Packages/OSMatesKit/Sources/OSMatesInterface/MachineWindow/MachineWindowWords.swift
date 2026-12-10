import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// What the machine's window says in its title bar and to VoiceOver: the subtitle, how to release the keyboard, the
// agent's lease and the display's help (ADR-0048, ADR-0085).
public enum MachineWindowWords {
    // Under the title: how to release while the machine holds the keyboard, which full screen keeps on screen too; else
    // what the machine is busy with or why it does not simply run, else the agent, else how to type in a window the
    // person has not come to. A copy to or from the guest joins it. The network shows only while the window's model has
    // a notice of it (ADR-0078).
    public static func subtitle(
        _ report: MachineReport, showsNetwork: Bool, capture: CaptureState.Cue?, releasesWithChord: Bool,
        transfer: String?
    ) -> String {
        var status = MachineStatus(MachineCondition(report))
        if !showsNetwork {
            status.overlays.removeAll { if case .network = $0 { true } else { false } }
        }
        let holds = capture.flatMap { $0 == .clickToType ? nil : $0 }
        let agent = status.overlays.first { if case .agent = $0 { true } else { false } }
        let first =
            holds.map { release($0, withChord: releasesWithChord) } ?? status.windowSubtitle ?? agent?.title
            ?? capture.map { release($0, withChord: releasesWithChord) }
        return [first, transfer].compactMap(\.self).formatted(.list(type: .and, width: .narrow))
    }

    public static func release(_ cue: CaptureState.Cue, withChord: Bool) -> String {
        switch (cue, withChord) {
        case (.keyboard, true): String(localized: "Press ⌃⌥ to release the keyboard", bundle: .module)
        case (.keyboard, false):
            String(localized: "Choose I/O > Release Keyboard to release the keyboard", bundle: .module)
        case (.pointer, true):
            String(
                localized: "Keep the mouse still and press ⌃⌥ to release the pointer and keyboard", bundle: .module)
        case (.pointer, false):
            String(localized: "Choose I/O > Release Pointer to release the pointer", bundle: .module)
        case (.clickToType, _): String(localized: "Click to type", bundle: .module)
        }
    }

    // What VoiceOver says at the first capture and after the person's release, with what stays with the Mac.
    public static func announcement(
        _ cue: CaptureState.Cue, releasesWithChord: Bool, staysWithMac: SystemShortcutPolicy.StaysWithMac
    ) -> String {
        sentences(release(cue, withChord: releasesWithChord), self.staysWithMac(staysWithMac))
    }

    // The Capture Keyboard item's help tag, which says what the subtitle and the announcement say.
    public static func captureHelp(releasesWithChord: Bool, staysWithMac: SystemShortcutPolicy.StaysWithMac) -> String {
        let release =
            releasesWithChord
            ? String(localized: "Capture or release the keyboard. Press ⌃⌥ to release it.", bundle: .module)
            : String(
                localized: "Capture or release the keyboard. Choose I/O > Release Keyboard to release it.",
                bundle: .module)
        return [release, self.staysWithMac(staysWithMac)].compactMap(\.self).joined(separator: " ")
    }

    // While the Mac keeps some of its system shortcuts (ADR-0054).
    public static func staysWithMac(_ stays: SystemShortcutPolicy.StaysWithMac) -> String? {
        switch stays {
        case .nothing: nil
        case .systemShortcuts:
            String(
                localized:
                    "⌘Tab, ⌘Space and Mission Control stay with the Mac. I/O > Keyboard Shortcuts > Allow System Shortcuts…",
                bundle: .module)
        case .allButCommandTab:
            String(
                localized:
                    "⌘Space and Mission Control stay with the Mac. I/O > Keyboard Shortcuts > Allow System Shortcuts…",
                bundle: .module)
        }
    }

    // For VoiceOver as a window the person has not come to becomes active.
    public static func clickToType(machine: String) -> String {
        String(localized: "Click in the window to type in “\(machine)”.", bundle: .module)
    }

    // The title of a display's own window, numbered from 1 as Windows' Settings numbers them (ADR-0188).
    public static func displayTitle(machine: String, display index: Int) -> String {
        String(localized: "\(machine) (Display \(index + 1))", bundle: .module)
    }

    // A display after the first, before the guest agent reports the desktop's layout (ADR-0226).
    public static var pointerWaitsForAgent: String {
        String(localized: "The pointer works on Display 1 until the guest agent runs.", bundle: .module)
    }

    // A display after the first on Apple Virtualization, where no display takes the pointer before the guest agent
    // opens its tablet (ADR-0175, ADR-0226).
    public static var pointerWaitsForAgentOnEveryDisplay: String {
        String(localized: "The pointer works once the guest agent runs.", bundle: .module)
    }

    // A display after the first, on a desktop whose layout the agent can't read (ADR-0226).
    public static var pointerOnFirstDisplayOnly: String {
        String(
            localized:
                "The pointer works on Display 1 only. OSMates reads the display layout of X11, GNOME, Plasma and Hyprland desktops.",
            bundle: .module)
    }

    // View > Show Apps Only and Show Desktop, and the toolbar's Apps Only item (ADR-0249 point 2).
    public static var showAppsOnly: String {
        String(localized: "Show Apps Only", bundle: .module)
    }

    public static var showDesktop: String {
        String(localized: "Show Desktop", bundle: .module)
    }

    public static var appsOnlyLabel: String {
        String(
            localized: "Apps Only", bundle: .module,
            comment: "A toolbar item's label: the guest's apps in Mac windows of their own, without its desktop")
    }

    public static var showAppsOnlyHelp: String {
        String(
            localized: "Show each app of the machine in a Mac window of its own, without the Windows desktop.",
            bundle: .module)
    }

    public static var showDesktopHelp: String {
        String(localized: "Show the machine’s whole desktop in its window again.", bundle: .module)
    }

    // The worker's Dock menu, over the guest's apps by name.
    public static var openApp: String {
        String(
            localized: "Open App", bundle: .module,
            comment: "A Dock menu's submenu of the apps in the machine, which opens the one chosen")
    }

    // View > Enter Full Screen on All Displays and its toolbar item (ADR-0226).
    public static var enterFullScreenOnAllDisplays: String {
        String(localized: "Enter Full Screen on All Displays", bundle: .module)
    }

    public static var exitFullScreenOnAllDisplays: String {
        String(localized: "Exit Full Screen on All Displays", bundle: .module)
    }

    public static var allDisplaysLabel: String {
        String(
            localized: "All Displays", bundle: .module, comment: "A toolbar item's label: full screen on every screen")
    }

    public static var enterFullScreenOnAllDisplaysHelp: String {
        String(
            localized:
                "Show a display of the machine in full screen on each screen, arranged as your Mac’s screens are.",
            bundle: .module)
    }

    public static var exitFullScreenOnAllDisplaysHelp: String {
        String(
            localized: "Leave full screen on every screen and go back to the machine’s number of displays.",
            bundle: .module)
    }

    public static var allDisplaysNeedsScreens: String {
        String(
            localized: "Your Mac shows one screen. Connect another to use full screen on all displays.",
            bundle: .module)
    }

    // Asked when "Displays have separate Spaces" is off, as one full-screen window then covers every screen.
    public static var separateSpacesTitle: String {
        String(
            localized: "Turn on “Displays have separate Spaces” to use full screen on every display.", bundle: .module)
    }

    public static var separateSpacesMessage: String {
        String(
            localized:
                "With it off, one full-screen window covers your other displays. The change takes effect after you log out.",
            bundle: .module)
    }

    public static var openDesktopAndDockSettings: String {
        String(localized: "Open Desktop & Dock Settings", bundle: .module)
    }

    // The display's help, which names the menu while VoiceOver keeps Control-Option for itself.
    public static func displayHelp(releasesWithChord: Bool, offersCapturePointer: Bool) -> String {
        let help =
            releasesWithChord
            ? String(
                localized:
                    "Click the display to send keys to the machine. Press Control-Option to release the keyboard. While an agent uses the machine, click, scroll or type in it to take control.",
                bundle: .module)
            : String(
                localized:
                    "Click the display to send keys to the machine. Choose I/O > Release Keyboard to release the keyboard. While an agent uses the machine, click, scroll or type in it to take control.",
                bundle: .module)
        guard offersCapturePointer else { return help }
        return help + " "
            + String(
                localized: "Choose I/O > Capture Pointer (⌃⌘P) for games that read the mouse.", bundle: .module)
    }

    // The agent's lease, by the client's name from its signature (ADR-0077 point 12, ADR-0085).
    public static func control(_ state: ControlState) -> String {
        let name = state.lease.holder.name
        if state.discardsOnReturn {
            return String(
                localized:
                    "You have control. “\(name)” is done; this clone is deleted when you resume the agent or close the window.",
                bundle: .module)
        }
        return state.isPaused
            ? String(localized: "You have control. “\(name)” is paused.", bundle: .module)
            : String(localized: "\(state.holder) is using this machine.", bundle: .module)
    }

    // For VoiceOver as the lease starts or resumes; `control(_:)` as the person takes control.
    public static func watching(_ state: ControlState, machine: String) -> String {
        String(
            localized:
                "“\(state.lease.holder.name)” is using “\(machine)”. Click, scroll or type in it to take control.",
            bundle: .module)
    }

    public static let controlSleep = String(
        localized: "Closing the lid or a low battery still puts the Mac to sleep.", bundle: .module)

    public static let recorded = String(localized: "Recorded", bundle: .module)
    public static let recordedHelp = String(localized: "This session is recorded", bundle: .module)

    // A macOS guest that an update inside it left less than half of the machine's memory (ADR-0177).
    public static func memoryShort(_ shortfall: MacOSMemoryShortfall) -> String {
        let usable = Formats.size(shortfall.usable)
        let configured = Formats.size(shortfall.configured)
        return String(
            localized:
                "macOS can use only \(usable) of this machine’s \(configured) of memory. This is Apple’s bug after a macOS update inside the machine. Revert to a snapshot from before the update, or make a new machine from a restore image.",
            bundle: .module)
    }

    // A clause without its period, then a sentence.
    private static func sentences(_ first: String, _ second: String?) -> String {
        guard let second else { return first }
        return String(
            localized: "\(first). \(second)", bundle: .module, comment: "A clause without its period, then a sentence")
    }
}

extension MachineAction {
    // A toolbar item's label, without the ellipsis of a command that asks first.
    public var toolbarLabel: String {
        switch self {
        case .takeSnapshot: String(localized: "Take Snapshot", bundle: .module)
        case .forceStop: String(localized: "Force Stop", bundle: .module)
        default: title
        }
    }
}
