import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// How the machine's window words its states and commands.
enum MachineText {
    // The agent's lease, by the client's name from its signature (ADR-0077 point 12, ADR-0085).
    static func control(_ state: ControlState) -> String {
        let name = state.lease.holder.name
        if state.discardsOnReturn {
            return String(
                localized:
                    "You have control. “\(name)” is done; this clone is deleted when you resume the agent or close the window."
            )
        }
        return state.isPaused
            ? String(localized: "You have control. “\(name)” is paused.")
            : String(localized: "\(state.holder) is using this machine.")
    }

    // For a moment over the display, and read out by VoiceOver, as the lease starts or resumes; `control(_:)` as the
    // person takes control.
    static func watching(_ state: ControlState, machine: String) -> String {
        String(
            localized: "“\(state.lease.holder.name)” is using \(machine). Click, scroll or type in it to take control.")
    }

    static let controlSleep = String(localized: "Closing the lid or a low battery still puts the Mac to sleep.")

    static let networkAccess = String(localized: "Network Access")

    static func mode(_ mode: EgressMode) -> String {
        switch mode {
        case .open: String(localized: "Open")
        case .allowlist: String(localized: "Allowed Destinations Only")
        case .blocked: String(localized: "Blocked")
        }
    }

    // Under the window's title: nothing while the machine simply runs with its network. A machine whose osmatesd is of
    // another build says how to finish the update (ADR-0093 point 14).
    static func subtitle(_ report: MachineReport, network: MachineWindowModel.NetworkNotice? = nil) -> String? {
        if let version = report.otherBuild, report.state == .running || report.state == .paused {
            return String(localized: "Runs OSMates \(version); suspend or quit it to finish the update")
        }
        return switch report.state {
        case .starting: String(localized: "Starting")
        case .running:
            if report.isShutDownRequested {
                stopping(report)
            } else if report.isShutDownUnanswered {
                String(localized: "Did Not Shut Down")
            } else if report.isTakingSnapshot {
                String(localized: "Taking Snapshot")
            } else if report.isInstallingDrivers {
                String(localized: "Installing Windows Drivers")
            } else if report.showsBasicDisplay {
                String(localized: "Basic Display")
            } else {
                switch network {
                case .noInternet?: String(localized: "No Internet Connection")
                case .off?: String(localized: "No Network")
                case .offUntilRestart?: String(localized: "Network off until you choose Machine > Restart")
                case .blocked?: String(localized: "Network Blocked")
                case nil: nil
                }
            }
        case .paused: pause(report.pauseReason)
        case .stopping: stopping(report)
        case .stopped: String(localized: "Shut Down")
        case .failed: String(localized: "Stopped")
        case .suspended: String(localized: "Suspended")
        }
    }

    // Windows' update screen names its work, which a forced stop can break (ADR-0060).
    private static func stopping(_ report: MachineReport) -> String {
        if report.isSuspending {
            return String(localized: "Saving Memory")
        }
        guard let wait = report.shutdownWait, wait.work == .installingUpdates else {
            return String(localized: "Shutting Down")
        }
        return wait.percent.map { String(localized: "Installing Updates, \($0)%") }
            ?? String(localized: "Installing Updates")
    }

    // Force Stop's alert, which warns while Windows works on its shutdown (ADR-0060).
    static func forceStopWarning(_ warning: StopPolicy.ForceStopWarning) -> String {
        switch warning {
        case .powerCut:
            String(
                localized: "The machine stops at once, as a computer that loses power does. Unsaved work in it is lost."
            )
        case .shutdown:
            String(
                localized:
                    "Windows has not finished shutting down. If the machine stops now, Windows may not start normally, and unsaved work in it is lost."
            )
        case .updates:
            String(
                localized:
                    "Windows is installing updates. If the machine stops now, Windows may not start again. Force Stop only if Windows has stopped making progress."
            )
        }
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
        switch saved {
        case .disk(runningWorkIsLost: true):
            String(localized: "OSMates saves the disk first. Unsaved work in open apps is lost.")
        case .disk(runningWorkIsLost: false):
            String(localized: "OSMates saves the disk first.")
        case .wholeMachine:
            String(localized: "OSMates saves the machine as it is first.")
        case .nothing(.volumeFull):
            String(localized: "OSMates can’t save the current state first, because the disk is full.")
        case .nothing(.volumeLow):
            String(localized: "OSMates can’t save the current state first, because the disk is nearly full.")
        case .nothing(let reason):
            String(localized: "OSMates can’t save the current state first, because \(reason.cause).")
        case .notAsked:
            String(localized: "Nothing is saved first.")
        }
    }

    static func pause(_ reason: PauseReason?) -> String {
        switch reason {
        case .volumeFull: String(localized: "Paused: the Mac’s disk is full")
        case .volumeLow: String(localized: "Paused: the Mac’s disk is nearly full")
        case .tpmStateUnsaved: String(localized: "Paused: the TPM cannot save its state")
        case .hostAsleep: String(localized: "Paused: the Mac is asleep")
        case .person, nil: String(localized: "Paused")
        }
    }

    // What the paused overlay adds under its title.
    static func pauseDetail(_ reason: PauseReason?) -> String? {
        switch reason {
        case .volumeFull:
            String(localized: "It continues by itself once the Mac’s disk has room. Force Stop is in the Machine menu.")
        // Shut Down works: the guest shuts down on the room the machine kept (ADR-0073).
        case .volumeLow(_, let resumesAt):
            String(
                localized:
                    "It continues by itself once the Mac’s disk has \(resumesAt.formatted(.byteCount(style: .file))) free. Finder’s figure also counts purgeable space."
            )
        case .tpmStateUnsaved(let path, let reason):
            String(
                localized:
                    "\(path) cannot be written: \(reason). It continues by itself once it can. Force Stop is in the Machine menu."
            )
        case .hostAsleep: String(localized: "It continues by itself once the Mac is awake.")
        case .person, nil: nil
        }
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
        case .start: String(localized: "Start")
        case .pause: String(localized: "Pause")
        case .resume: String(localized: "Resume")
        }
    }

    static func primarySymbol(_ primary: MachineCommands.Primary) -> String {
        switch primary {
        case .start, .resume: "play.fill"
        case .pause: "pause.fill"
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

    // The capture notice's second line while the Mac keeps some of its system shortcuts (ADR-0054).
    static func staysWithMac(_ stays: SystemShortcutPolicy.StaysWithMac) -> String? {
        switch stays {
        case .nothing: nil
        case .systemShortcuts:
            String(
                localized:
                    "⌘Tab, ⌘Space and Mission Control stay with the Mac. Machine > Keyboard Shortcuts > Allow System Shortcuts…"
            )
        case .allButCommandTab:
            String(
                localized:
                    "⌘Space and Mission Control stay with the Mac. Machine > Keyboard Shortcuts > Allow System Shortcuts…"
            )
        }
    }

    // What the Mac does with the machine's sound and its microphone (ADR-0099); on Virtualization.framework what this
    // run plays and records, and the settings for the next start where they differ (ADR-0144).
    static func soundLines(_ report: SoundReport) -> [String] {
        if let thisRun = report.thisRun {
            return runLines(report, thisRun)
        }
        let output =
            if report.settings.muted {
                String(localized: "The Mac plays nothing from this machine")
            } else if let device = report.output {
                String(localized: "Plays on \(device)")
            } else {
                String(localized: "Plays on the Mac’s output when the guest plays")
            }
        return [output, microphoneLine(report)]
    }

    private static func runLines(_ report: SoundReport, _ thisRun: FrameworkSound) -> [String] {
        let lines = [
            thisRun.plays
                ? String(localized: "This run plays on the Mac’s output") : String(localized: "This run plays nothing"),
            microphoneLine(report),
        ]
        guard !thisRun.follows(report.settings) else { return lines }
        let next =
            switch (report.settings.muted, report.settings.microphone) {
            case (true, false): String(localized: "From the next start: muted, microphone off")
            case (true, true): String(localized: "From the next start: muted, microphone on")
            case (false, false): String(localized: "From the next start: sound on, microphone off")
            case (false, true): String(localized: "From the next start: sound on, microphone on")
            }
        return lines + [next]
    }

    private static func microphoneLine(_ report: SoundReport) -> String {
        switch report.microphone {
        case .off: String(localized: "The guest hears no microphone")
        case .idle: String(localized: "The guest hears the Mac’s microphone when it records")
        case .asking: String(localized: "Waiting for your answer to macOS")
        case .denied:
            String(
                localized:
                    "macOS denied the microphone: allow OSMates in System Settings > Privacy & Security > Microphone"
            )
        case .live:
            report.input.map { String(localized: "The guest hears \($0)") }
                ?? String(localized: "The guest hears the Mac’s microphone")
        case .heldForAgent: String(localized: "Held while an agent drives the machine")
        case .unavailable: String(localized: "The Mac’s microphone did not start")
        case .connected: String(localized: "This run hears the Mac’s microphone when the guest records")
        case .untilStop: String(localized: "This run hears the Mac’s microphone until the machine stops")
        case .nextStart: String(localized: "This run records silence")
        }
    }

    static func clipboard(_ sharing: ClipboardSharing) -> String {
        switch sharing {
        case .off: String(localized: "Off")
        case .toGuest: String(localized: "Mac to Guest")
        case .toMac: String(localized: "Guest to Mac")
        case .both: String(localized: "Both Ways")
        }
    }

    static func clipboardLines(_ status: ClipboardStatus) -> [String] {
        let channel =
            switch status.channel {
            case .off: String(localized: "Not shared with the Mac")
            case .connecting: String(localized: "Waiting for the guest agent")
            case .ready(let user): String(localized: "Ready for \(user)")
            case .waitingForSignIn: String(localized: "Waiting for someone to sign in")
            case .locked(let user): String(localized: "Waiting for \(user) to unlock the screen")
            case .unavailable(let reason): String(localized: "Not available: \(reason)")
            case .copying(let direction, let fraction):
                copying(to: direction, fraction: fraction)
            case .failed(let reason): String(localized: "Failed: \(reason)")
            }
        guard let carry = status.lastCarry else { return [channel] }
        let parts = carry.parts.map(\.rawValue).joined(separator: " and ")
        let time = carry.date.formatted(date: .omitted, time: .shortened)
        var lines = [
            channel,
            carry.direction == .toGuest
                ? String(localized: "Last: \(parts.isEmpty ? "nothing" : parts) to the guest at \(time)")
                : String(localized: "Last: \(parts.isEmpty ? "nothing" : parts) to the Mac at \(time)"),
        ]
        lines += carry.leftOut.map { String(localized: "Left out \($0.part.rawValue): \($0.reason)") }
        return lines
    }

    private static func copying(to direction: ClipboardDirection, fraction: Double?) -> String {
        let percent = fraction.map { Int($0 * 100) }
        switch (direction, percent) {
        case (.toGuest, let percent?): return String(localized: "Copying to the guest: \(percent)%")
        case (.toGuest, nil): return String(localized: "Copying to the guest")
        case (.toMac, let percent?): return String(localized: "Copying to the Mac: \(percent)%")
        case (.toMac, nil): return String(localized: "Copying to the Mac")
        }
    }
}
