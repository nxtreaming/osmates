import Foundation
import OSMatesDomain

// The app's words for a license's dates and for why a file isn't installed (ADR-0095 point 7).
enum LicenseText {
    static let pricing = URL(string: "https://osmates.com/pricing") ?? URL(filePath: "/")

    static func date(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.wide).year())
    }

    static func problem(_ error: LicenseError) -> String {
        switch error {
        case .tooLarge: String(localized: "The file is over 16 KiB, so it isn’t a license file.")
        case .malformed: String(localized: "The file isn’t a license file.")
        case .unsupportedHeader: String(localized: "The license file’s header isn’t one OSMates reads.")
        case .unknownKey: String(localized: "The license file is signed by an unknown key.")
        case .badSignature: String(localized: "The license file’s signature doesn’t match its contents.")
        case .invalidClaims(let reason): String(localized: "The license file isn’t valid: \(reason).")
        case .olderThanInstalled: String(localized: "This Mac already has a newer file for this license.")
        case .managed: String(localized: "Set by your organization.")
        case .unreadable(let reason): String(localized: "The file can’t be read: \(reason)")
        }
    }
}
