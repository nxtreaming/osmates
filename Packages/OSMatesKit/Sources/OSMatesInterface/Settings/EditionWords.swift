import Foundation
import OSMatesDomain

// Settings > Account and the footers of the controls an edition leaves out, in the app's words (ADR-0164 point 18).
enum EditionWords {
    static func edition(_ edition: Edition) -> String {
        switch edition {
        case .free: String(localized: "OSMates Free", bundle: .module)
        case .pro: String(localized: "OSMates Pro", bundle: .module)
        case .team: String(localized: "OSMates Team", bundle: .module)
        }
    }

    static func feature(_ feature: EditionFeature) -> String {
        switch feature {
        case .moreMachines: String(localized: "More than two machines at once", bundle: .module)
        case .startAtLogin: String(localized: "Start at Login", bundle: .module)
        case .keepMacAwake: String(localized: "Keep the Mac awake", bundle: .module)
        case .unattendedUpdate: String(localized: "Updates finished without the app", bundle: .module)
        case .watchdog: String(localized: "Restart when not responding", bundle: .module)
        case .recordingExport: String(localized: "Recording export", bundle: .module)
        case .proxyCredentials: String(localized: "Credentials", bundle: .module)
        case .agentSandbox: String(localized: "Agent sandboxes", bundle: .module)
        case .templates: String(localized: "Making templates", bundle: .module)
        case .templatePush: String(localized: "Pushing templates", bundle: .module)
        case .testMatrix: String(localized: "Test matrix", bundle: .module)
        case .ciRunners: String(localized: "CI runners", bundle: .module)
        case .trajectories: String(localized: "Trajectories", bundle: .module)
        case .managedPolicy: String(localized: "Organization policy", bundle: .module)
        case .auditExport: String(localized: "Audit export", bundle: .module)
        case .sharedImages: String(localized: "Organization images", bundle: .module)
        }
    }

    // Why this Mac runs what it runs, and what changes it. Free signed in is the account's own word.
    static func standing(_ entitlement: Entitlement, signedIn: Bool = false) -> String {
        switch (entitlement.lapse, entitlement.basis) {
        case (.ended(let date)?, _):
            String(
                localized:
                    "This Mac’s license ended on \(day(date)). Machines that run keep running, and the settings stay, so renewing turns Pro on again.",
                bundle: .module)
        case (.unconfirmed(let date)?, _):
            String(
                localized:
                    "OSMates couldn’t confirm this Mac’s account since \(day(date)), so it runs Free until it can. Machines that run keep running.",
                bundle: .module)
        case (.releaseAfterUpdates(let date)?, _):
            String(
                localized:
                    "This release came out after this Mac’s year of Pro updates ended on \(day(date)), so it runs Free. A renewal gives Pro to releases dated from the day you pay. To run Pro now, install a release from before that day.",
                bundle: .module)
        case (.releaseBetweenUpdates(let ended, let renewed)?, _):
            String(
                localized:
                    "This release came out between the end of this Mac’s Pro updates on \(day(ended)) and their renewal on \(day(renewed)), so it runs Free. Renewing doesn’t change that. A later release dated within the current year of updates runs as Pro.",
                bundle: .module)
        case (.releaseBeforeListedUpdates(let from)?, _):
            String(
                localized:
                    "This release came out before the oldest year of Pro updates this Mac’s account lists, from \(day(from)), so it runs Free. Renewing doesn’t change that. A later release dated within the current year of updates runs as Pro.",
                bundle: .module)
        case (.unreadable?, _):
            String(
                localized: "OSMates couldn’t read this Mac’s account, so it runs Free until it can.", bundle: .module)
        case (.macLimit(let holders)?, _) where !holders.isEmpty:
            String(
                localized:
                    "The account’s Macs are all in use: \(names(holders)). This Mac runs Free until one of them is removed from the account, and machines that run keep running.",
                bundle: .module)
        case (.macLimit?, _):
            String(
                localized:
                    "All of the account’s Macs are in use, so this Mac runs Free. Machines that run keep running, and removing one of the account’s Macs turns its plan on here.",
                bundle: .module)
        case (.removedFromAccount(let date)?, _):
            String(
                localized:
                    "This Mac was signed out by its account on \(day(date)), so it runs Free. Machines that run keep running, and signing in again turns its plan on.",
                bundle: .module)
        case (.accountLocked?, _):
            String(
                localized: "This Mac’s account is locked, so it runs Free. Machines that run keep running.",
                bundle: .module)
        case (nil, .builtFromSource):
            String(
                localized:
                    "This copy is built from source, so it runs Free with no account. OSMates Pro comes with the app from osmates.com.",
                bundle: .module)
        case (nil, .beta):
            String(localized: "Before OSMates 1.0, a copy without account sign-in runs everything.", bundle: .module)
        case (nil, .account):
            switch (entitlement.edition, signedIn) {
            case (.free, false):
                String(
                    localized: "OSMates Free needs no account. Signed out, OSMates sends nothing to an account.",
                    bundle: .module)
            case (.free, true):
                String(localized: "The account has no Pro or Team plan, so this Mac runs Free.", bundle: .module)
            case (.pro, _): String(localized: "This Mac’s account gives it everything Pro adds.", bundle: .module)
            case (.team, _):
                String(localized: "This Mac’s account gives it everything Pro and Team add.", bundle: .module)
            }
        }
    }

    // Mac and team names as a sentence lists them: “Studio” and “Attic”.
    static func names(_ names: [String]) -> String {
        names.map { "“\($0)”" }.formatted(.list(type: .and))
    }

    static func machinesAtOnce(_ entitlement: Entitlement) -> String {
        entitlement.machineLimit.map { $0.formatted() } ?? String(localized: "Any number", bundle: .module)
    }

    // Pro bought before the release that starts its year, which `Entitlement.updatesFromName` names (ADR-0222).
    static func updatesFrom(_ release: String) -> String {
        String(localized: "A year from OSMates \(release)", bundle: .module)
    }

    static func updatesFromDetail(_ release: String) -> String {
        String(
            localized:
                "Your year of updates starts on the day OSMates \(release) comes out. Until then, every beta runs as Pro.",
            bundle: .module)
    }

    static func requires(_ feature: EditionFeature) -> String {
        feature.edition == .team
            ? String(localized: "Requires OSMates Team.", bundle: .module)
            : String(localized: "Requires OSMates Pro.", bundle: .module)
    }

    static func day(_ date: Date) -> String {
        date.formatted(.dateTime.day().month().year())
    }
}
