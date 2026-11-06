import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation

// How the machine's window words its states and commands.
enum MachineText {
    static let networkAccess = String(localized: "Network Access")

    static func mode(_ mode: EgressMode) -> String {
        switch mode {
        case .open: String(localized: "Open")
        case .allowlist: String(localized: "Allowed Destinations Only")
        case .blocked: String(localized: "Blocked")
        }
    }

    // Force Stop's alert, which warns while Windows works on its shutdown (ADR-0060).
    static func forceStopWarning(_ warning: StopPolicy.ForceStopWarning) -> String {
        ConfirmationWords.forceStopMessage(warning)
    }

    static func quitTitle(_ question: QuitQuestion, machine: String) -> String {
        switch question {
        case .suspendOrShutDown: String(localized: "Suspend or shut down “\(machine)”?")
        case .shutDown: String(localized: "Shut down “\(machine)”?")
        }
    }

    static func quitText(_ question: QuitQuestion, memory: UInt64, traits: MachineTraits, hasWindow: Bool) -> String {
        let keep =
            hasWindow
            ? String(localized: "To keep it running, close its window instead.")
            : String(localized: "To keep it running, click Cancel: it runs in the background without a window.")
        switch question {
        case .suspendOrShutDown:
            let size = memory.formatted(.byteCount(style: .memory))
            return String(
                localized:
                    "Quitting turns the machine off. Suspend saves its memory, up to \(size), on this Mac, and Start resumes it where it was. Shut Down can close its apps without saving. \(keep)"
            )
        case .shutDown(let refusal, cutsPower: false):
            return String(
                localized:
                    "Quitting turns the machine off, and it cannot be suspended now: \(suspendRefusal(refusal, traits: traits)). Shut Down can close its apps without saving. \(keep)"
            )
        case .shutDown(let refusal, cutsPower: true):
            return String(
                localized:
                    "Quitting turns the machine off, and it cannot be suspended now: \(suspendRefusal(refusal, traits: traits)). It stops at once, as a computer that loses power does. Unsaved work in it is lost. \(keep)"
            )
        }
    }

    // Why the machine cannot suspend, in the window's words.
    static func suspendRefusal(_ refusal: SuspendRefusal, traits: MachineTraits) -> String {
        switch (refusal, traits.origin) {
        case (.noPlace, .library(isEphemeral: true)?):
            String(localized: "it is a temporary machine, deleted when it stops")
        case (.noPlace, .installation?): String(localized: "it is being installed, and the installation ends with it")
        case (.noPlace, .specFile?): String(localized: "its spec file names no place for its memory")
        case (.noPlace, _): String(localized: "it has no place for its memory")
        case (.unsupported(let reason), _): reason
        case (.starting, _): String(localized: "it is still starting")
        case (.notRunning, _): String(localized: "it is not running")
        case (.held(.volumeFull), _): String(localized: "it is paused because the Mac’s disk is full")
        case (.held(.volumeLow), _): String(localized: "it is paused because the Mac’s disk is nearly full")
        case (.held(.tpmStateUnsaved), _): String(localized: "it is paused because the TPM cannot save its state")
        case (.held(.hostAsleep), _): String(localized: "it is paused because the Mac is asleep")
        case (.held(.person), _): String(localized: "it is paused")
        case (.shuttingDown, _): String(localized: "it is shutting down")
        // As a snapshot's refusal words it (ADR-0079 point 13).
        case (.memoryRefused(let refusal), _): refusal.description
        }
    }

    static func suspendFailed(machine: String) -> String {
        String(localized: "“\(machine)” could not be suspended")
    }

    // What Undo Agent Session saves first, by osmatesd's rule, as the app's alerts say it (ADR-0079).
    static func savedFirst(_ saved: SavedBeforeRevert) -> String {
        ConfirmationWords.savedFirst(saved)
    }

    // Machine > Insert Disc… or Change Disc…, and Eject “name”, or Eject with no disc in (ADR-0152).
    static func insertDisc(changing: Bool) -> String {
        changing ? String(localized: "Change Disc…") : String(localized: "Insert Disc…")
    }

    static func eject(_ disc: String?) -> String {
        disc.map { String(localized: "Eject “\($0)”") } ?? String(localized: "Eject")
    }

    static func discPanelMessage(machine: String) -> String {
        String(localized: "Choose an ISO or CDR image for the DVD drive of \(machine).")
    }

    static func primary(_ primary: MachineCommands.Primary) -> String {
        switch primary {
        case .start: MachineAction.start.title
        case .pause: MachineAction.pause.title
        case .resume: MachineAction.resume.title
        }
    }

    static func captureItem(_ item: CaptureState.MenuItem) -> String {
        switch item {
        case .captureKeyboard: String(localized: "Capture Keyboard")
        case .releaseKeyboard: String(localized: "Release Keyboard")
        case .capturePointer: String(localized: "Capture Pointer")
        case .releasePointer: String(localized: "Release Pointer")
        }
    }

    static func keys(_ keys: SendKeys) -> String {
        switch keys {
        case .controlAltDelete: String(localized: "Ctrl+Alt+Delete")
        case .taskManager: String(localized: "Ctrl+Shift+Esc (Task Manager)")
        case .windowsKey: String(localized: "Windows Key")
        case .windowsV: String(localized: "Windows+V (Clipboard History)")
        case .windowsL: String(localized: "Windows+L (Lock)")
        case .windowsR: String(localized: "Windows+R (Run)")
        case .windowsE: String(localized: "Windows+E (File Explorer)")
        case .windowsD: String(localized: "Windows+D (Desktop)")
        case .windowsShiftS: String(localized: "Windows+Shift+S (Screenshot)")
        case .altTab: String(localized: "Alt+Tab")
        case .windowsTab: String(localized: "Windows+Tab (Task View)")
        case .printScreen: String(localized: "Print Screen")
        case .altPrintScreen: String(localized: "Alt+Print Screen")
        case .insert: String(localized: "Insert")
        case .pause: String(localized: "Pause")
        case .break: String(localized: "Break (Ctrl+Pause)")
        case .scrollLock: String(localized: "Scroll Lock")
        case .numLock: String(localized: "Num Lock")
        case .menu: String(localized: "Menu")
        case .commandTab: String(localized: "Command-Tab (App Switcher)")
        case .spotlight: String(localized: "Command-Space (Spotlight)")
        case .missionControl: String(localized: "Mission Control")
        case .forceQuit: String(localized: "Force Quit Applications")
        case .screenshot: String(localized: "Screenshot")
        case .lockScreen: String(localized: "Lock Screen")
        case .console(let number): String(localized: "Ctrl+Alt+F\(number) (Console \(number))")
        }
    }

    // A Linux guest decides what Ctrl+Alt+Delete does; a console usually restarts.
    static func keysHelp(_ keys: SendKeys, system: GuestOperatingSystem?) -> String? {
        switch (keys, system) {
        case (.controlAltDelete, .linux), (.controlAltDelete, nil):
            String(localized: "The guest decides what this does; a Linux console usually restarts.")
        case (.windowsKey, .linux), (.windowsKey, nil):
            String(localized: "The Super key, alone.")
        default: nil
        }
    }

    static let lackingKeys = String(localized: "Keys a Mac Keyboard Lacks")
    static let keyboardShortcuts = String(localized: "Keyboard Shortcuts")
    static let allowSystemShortcuts = String(localized: "Allow System Shortcuts…")

    static func shortcuts(_ profile: ShortcutProfile) -> String {
        switch profile {
        case .mac: String(localized: "Mac Style")
        case .pc: String(localized: "PC Style")
        }
    }

    static func shortcutsHelp(_ profile: ShortcutProfile, system: GuestOperatingSystem?) -> String {
        switch (profile, system) {
        case (.mac, _): String(localized: "⌘C is Ctrl+C, ⌘Tab is Alt+Tab")
        case (.pc, .windows): String(localized: "⌘ is the Windows key")
        case (.pc, _): String(localized: "⌘ is the Super key")
        }
    }

    // The shared sound words (ADR-0099, ADR-0144).
    static func soundLines(_ report: SoundReport) -> [String] {
        SoundWords.lines(report)
    }

    static func clipboard(_ sharing: ClipboardSharing) -> String {
        sharing.title
    }

    static func clipboardLines(_ status: ClipboardStatus) -> [String] {
        ClipboardWords.lines(status)
    }
}
