import Foundation
import OSMatesDomain
import OSMatesPresentation

// A creation's progress in a sentence, the same in the library's creation detail and on the welcome's status line
// (ADR-0232): "Downloading 210 MB of 634 MB, about 3 minutes left", "Installing the desktop, 40%", "Installing
// Windows, started 4 minutes ago". The library's row keeps the shorter status word, "Downloading 34%".
public enum CreationWords {
    // `timeLeft` only where it was measured, `isStalled` when no byte came for a while, `started` for a step that
    // can't tell how far it is.
    public static func phase(
        _ progress: CreationProgress, system: GuestOperatingSystem?, timeLeft: Duration? = nil,
        isStalled: Bool = false, started: Date? = nil, locale: Locale = .autoupdatingCurrent
    ) -> String {
        if isStalled, progress.phase == .downloading {
            return String(localized: "Waiting for the network", bundle: .module)
        }
        let step = step(progress.phase, system: system)
        var parts: [String]
        if let completed = progress.completed, let amount = amount(progress.phase, completed, progress.total, locale) {
            parts = [progress.phase == .downloading ? "\(step) \(amount)" : "\(step), \(amount)"]
        } else if let fraction = progress.fraction {
            parts = ["\(step), \(Formats.percent(fraction, locale: locale))"]
        } else {
            parts = [step]
        }
        if let timeLeft, progress.fraction != nil {
            parts.append(Self.timeLeft(timeLeft, locale: locale))
        } else if let started, progress.fraction == nil {
            parts.append(
                String(
                    localized: "started \(Formats.relative(started, locale: locale))", bundle: .module,
                    comment: "After a creation's step that can't tell how far it is, as started 4 minutes ago"))
        }
        return parts.joined(separator: ", ")
    }

    // The welcome's status line: “ubuntu”: Downloading 210 MB of 634 MB.
    public static func line(_ name: String, _ phase: String) -> String {
        String(localized: "“\(name)”: \(phase)", bundle: .module, comment: "A creation's name, then its phase")
    }

    public static func ready(_ name: String) -> String {
        String(localized: "“\(name)” is ready.", bundle: .module)
    }

    public static func failed(_ name: String) -> String {
        String(localized: "“\(name)” couldn’t be created.", bundle: .module)
    }

    // What VoiceOver names a creation's progress by, before its phase.
    public static func creating(_ name: String) -> String {
        String(localized: "Creating “\(name)”", bundle: .module)
    }

    // The library's creation detail, beside its bar.
    public static func started(_ date: Date, locale: Locale = .autoupdatingCurrent) -> String {
        String(localized: "Started \(Formats.relative(date, locale: locale))", bundle: .module)
    }

    // "about 3 minutes left", rounded to the minute, or to the hour past one.
    static func timeLeft(_ duration: Duration, locale: Locale) -> String {
        let seconds = duration.components.seconds
        guard seconds >= 60 else { return String(localized: "less than a minute left", bundle: .module) }
        let unit: Int64 = seconds >= 3600 ? 3600 : 60
        let rounded = Duration.seconds((seconds + unit / 2) / unit * unit)
        let words = rounded.formatted(
            .units(allowed: [.hours, .minutes], width: .wide, maximumUnitCount: 1).locale(locale))
        return String(localized: "about \(words) left", bundle: .module, comment: "A creation's time left")
    }

    // Bytes where the step counts them: a download names its total once it knows it.
    private static func amount(
        _ phase: CreationProgress.Phase, _ completed: UInt64, _ total: UInt64?, _ locale: Locale
    ) -> String? {
        let done = Formats.fileSize(completed, locale: locale)
        guard let total else { return phase == .downloading ? done : nil }
        return String(
            localized: "\(done) of \(Formats.fileSize(total, locale: locale))", bundle: .module,
            comment: "Bytes a creation's step has done, of its total")
    }

    private static func step(_ phase: CreationProgress.Phase, system: GuestOperatingSystem?) -> String {
        switch phase {
        case .preparing: String(localized: "Preparing", bundle: .module)
        case .downloading: String(localized: "Downloading", bundle: .module)
        case .verifying: String(localized: "Verifying the image", bundle: .module)
        case .unpacking: String(localized: "Expanding the image", bundle: .module)
        case .copying: String(localized: "Copying the installation file", bundle: .module)
        case .waitingForMacOS: String(localized: "Waiting for a macOS machine to stop", bundle: .module)
        case .waitingForMachine: String(localized: "Waiting for a machine to stop", bundle: .module)
        case .installing:
            switch system {
            case .windows: String(localized: "Installing Windows", bundle: .module)
            case .macOS: String(localized: "Installing macOS", bundle: .module)
            case .linux, .freeBSD, nil: String(localized: "Installing the system", bundle: .module)
            }
        case .installingDesktop: String(localized: "Installing the desktop", bundle: .module)
        case .installingLinux(let installer): String(localized: "Installing \(installer.title)", bundle: .module)
        case .settingUpTemplate: String(localized: "Setting up the template", bundle: .module)
        case .startingMacOS: String(localized: "Starting macOS for the first time", bundle: .module)
        case .installingGuestAgent: String(localized: "Installing OSMates Agent", bundle: .module)
        case .copyingXcode: String(localized: "Copying Xcode", bundle: .module)
        case .settingUpXcode: String(localized: "Setting up Xcode", bundle: .module)
        case .downloadingSimulator: String(localized: "Downloading the iOS Simulator", bundle: .module)
        case .readingMachine: String(localized: "Reading the machine", bundle: .module)
        case .converting: String(localized: "Converting the disk", bundle: .module)
        case .finishing: String(localized: "Finishing", bundle: .module)
        case .stopping: String(localized: "Stopping", bundle: .module)
        }
    }
}
