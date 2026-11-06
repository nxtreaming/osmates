import Foundation
import OSMatesDomain
import OSMatesPresentation

// The clipboard's choices and what its channel last did, as the window's toolbar item, its menu and the Sharing pane
// say them: whole phrases with the parts as a localized list, never English fragments (ADR-0045).
extension ClipboardSharing {
    public var title: String {
        switch self {
        case .off: String(localized: "Off", bundle: .module)
        case .toGuest: String(localized: "Mac to Machine", bundle: .module)
        case .toMac: String(localized: "Machine to Mac", bundle: .module)
        case .both: String(localized: "Both Ways", bundle: .module)
        }
    }
}

public enum ClipboardWords {
    public static let statusHeader = String(localized: "Status", bundle: .module)
    public static let lastCopyHeader = String(localized: "Last Copy", bundle: .module)

    // The channel's state, then what it carried last and each part it left out.
    public static func lines(
        _ status: ClipboardStatus, locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent
    ) -> [String] {
        let channel = self.channel(status.channel, locale: locale)
        guard let carry = status.lastCarry else { return [channel] }
        return [channel, lastCopy(carry, locale: locale, timeZone: timeZone)] + carry.leftOut.map(leftOut)
    }

    public static func channel(_ channel: ClipboardChannel, locale: Locale = .autoupdatingCurrent) -> String {
        switch channel {
        case .off: String(localized: "Not shared with the Mac", bundle: .module)
        case .connecting: String(localized: "Waiting for the agent in the machine", bundle: .module)
        case .ready(let user): String(localized: "Ready for \(user)", bundle: .module)
        case .waitingForSignIn: String(localized: "Waiting for someone to sign in", bundle: .module)
        case .locked(let user): String(localized: "Waiting for \(user) to unlock the screen", bundle: .module)
        case .unavailable(let reason): String(localized: "Not available: \(reason)", bundle: .module)
        case .copying(.toGuest, let fraction?):
            String(localized: "Copying to the machine \(Formats.percent(fraction, locale: locale))", bundle: .module)
        case .copying(.toGuest, nil): String(localized: "Copying to the machine", bundle: .module)
        case .copying(.toMac, let fraction?):
            String(localized: "Copying to the Mac \(Formats.percent(fraction, locale: locale))", bundle: .module)
        case .copying(.toMac, nil): String(localized: "Copying to the Mac", bundle: .module)
        case .failed(let reason): String(localized: "Failed: \(reason)", bundle: .module)
        }
    }

    // "Text and image, to the Mac, 14:02".
    public static func lastCopy(
        _ carry: ClipboardTransfer, locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        let time = Formats.time(carry.date, locale: locale, timeZone: timeZone)
        let parts = sentenceStart(carry.parts.map(part).formatted(.list(type: .and).locale(locale)), locale: locale)
        switch (carry.direction, parts.isEmpty) {
        case (.toGuest, false): return String(localized: "\(parts), to the machine, \(time)", bundle: .module)
        case (.toMac, false): return String(localized: "\(parts), to the Mac, \(time)", bundle: .module)
        case (.toGuest, true): return String(localized: "Nothing, to the machine, \(time)", bundle: .module)
        case (.toMac, true): return String(localized: "Nothing, to the Mac, \(time)", bundle: .module)
        }
    }

    // The reason is the worker's own words, shown as it gives them.
    public static func leftOut(_ leftOut: ClipboardLeftOut) -> String {
        String(localized: "Left out: \(part(leftOut.part)). \(leftOut.reason)", bundle: .module)
    }

    public static func part(_ part: ClipboardPart) -> String {
        switch part {
        case .text: String(localized: "text", bundle: .module, comment: "A clipboard part inside a list")
        case .image: String(localized: "image", bundle: .module, comment: "A clipboard part inside a list")
        case .files: String(localized: "files", bundle: .module, comment: "A clipboard part inside a list")
        }
    }

    private static func sentenceStart(_ text: String, locale: Locale) -> String {
        guard let first = text.first else { return text }
        return String(first).uppercased(with: locale) + text.dropFirst()
    }
}
