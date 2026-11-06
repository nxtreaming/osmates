import Foundation
import OSMatesDomain

// What the Mac does with a machine's sound and its microphone (ADR-0099); on Virtualization.framework what this run
// plays and records, and the settings for the next start where they differ (ADR-0144). The window's Sound menu and the
// Sound pane say it alike.
public enum SoundWords {
    public static func lines(_ report: SoundReport) -> [String] {
        lines(
            settings: report.settings, thisRun: report.thisRun, microphone: report.microphone, output: report.output,
            input: report.input)
    }

    public static func lines(_ status: SoundStatus) -> [String] {
        lines(
            settings: status.settings, thisRun: status.thisRun, microphone: status.microphone,
            output: status.output?.device, input: status.input?.device)
    }

    public static func lines(
        settings: SoundSettings, thisRun: FrameworkSound?, microphone: MicrophoneState, output: String?,
        input: String?
    ) -> [String] {
        let microphone = line(microphone, input: input)
        guard let thisRun else {
            let output =
                if settings.muted {
                    String(localized: "The Mac plays nothing from this machine", bundle: .module)
                } else if let output {
                    String(localized: "Plays on \(output)", bundle: .module)
                } else {
                    String(localized: "Plays on the Mac’s output when the machine plays", bundle: .module)
                }
            return [output, microphone]
        }
        let lines = [
            thisRun.plays
                ? String(localized: "This run plays on the Mac’s output", bundle: .module)
                : String(localized: "This run plays nothing", bundle: .module),
            microphone,
        ]
        guard !thisRun.follows(settings) else { return lines }
        let next =
            switch (settings.muted, settings.microphone) {
            case (true, false): String(localized: "From the next start: muted, microphone off", bundle: .module)
            case (true, true): String(localized: "From the next start: muted, microphone on", bundle: .module)
            case (false, false): String(localized: "From the next start: sound on, microphone off", bundle: .module)
            case (false, true): String(localized: "From the next start: sound on, microphone on", bundle: .module)
            }
        return lines + [next]
    }

    private static func line(_ microphone: MicrophoneState, input: String?) -> String {
        switch microphone {
        case .off: String(localized: "The machine hears no microphone", bundle: .module)
        case .idle: String(localized: "The machine hears the Mac’s microphone when it records", bundle: .module)
        case .asking: String(localized: "Waiting for your answer to macOS", bundle: .module)
        case .denied:
            String(
                localized:
                    "macOS denied the microphone: allow OSMates in System Settings > Privacy & Security > Microphone",
                bundle: .module)
        case .live:
            input.map { String(localized: "The machine hears \($0)", bundle: .module) }
                ?? String(localized: "The machine hears the Mac’s microphone", bundle: .module)
        case .heldForAgent: String(localized: "Held while an agent drives the machine", bundle: .module)
        case .unavailable: String(localized: "The Mac’s microphone did not start", bundle: .module)
        case .connected:
            String(localized: "This run hears the Mac’s microphone when the machine records", bundle: .module)
        case .untilStop:
            String(localized: "This run hears the Mac’s microphone until the machine stops", bundle: .module)
        case .nextStart: String(localized: "This run records silence", bundle: .module)
        }
    }
}
