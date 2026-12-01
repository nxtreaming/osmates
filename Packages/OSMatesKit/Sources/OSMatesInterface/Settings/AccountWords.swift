import Foundation
import OSMatesDomain
import OSMatesPresentation

// Settings > Account's sign-in, the account's Macs and the activation file, in the app's words (ADR-0164 point 18).
enum AccountWords {
    static func failure(_ action: AccountModel.Failure.Action) -> String {
        switch action {
        case .signIn: String(localized: "The sign-in didn’t finish.", bundle: .module)
        case .signOut: String(localized: "This Mac couldn’t sign out.", bundle: .module)
        case .removeMac: String(localized: "The Mac couldn’t be removed from the account.", bundle: .module)
        case .refresh: String(localized: "The account couldn’t be checked.", bundle: .module)
        case .importFile: String(localized: "The activation file couldn’t be imported.", bundle: .module)
        }
    }

    // Under the address: the teams whose seat gives this Mac Team.
    static func signedIn(teams: [String]) -> String {
        switch teams.count {
        case 0: String(localized: "Signed in", bundle: .module)
        case 1: String(localized: "A seat in \(EditionWords.names(teams))", bundle: .module)
        default: String(localized: "Seats in \(EditionWords.names(teams))", bundle: .module)
        }
    }

    // Under This Mac, whose name is beside it.
    static func thisMac(_ status: AccountStatus, heldUntil: Date?) -> String {
        var sentences: [String] = []
        if status.thisMac == nil {
            sentences.append(String(localized: "Holds none of the account’s places.", bundle: .module))
        }
        if let inUse = status.macsInUse, let limit = status.macLimit {
            sentences.append(String(localized: "\(inUse) of \(limit) Macs in use.", bundle: .module))
        }
        if let heldUntil {
            sentences.append(held(until: heldUntil))
        }
        return sentences.joined(separator: " ")
    }

    // A row of the Macs… sheet, under the Mac's name.
    static func mac(_ mac: AccountMac, heldUntil: Date?) -> String {
        var sentences: [String] = []
        if mac.isThisMac {
            sentences.append(String(localized: "This Mac.", bundle: .module))
        } else if let seen = mac.lastSeen {
            sentences.append(String(localized: "Last seen \(EditionWords.day(seen)).", bundle: .module))
        }
        if mac.licensedSince == nil {
            sentences.append(String(localized: "Holds none of the account’s places.", bundle: .module))
        }
        if let heldUntil {
            sentences.append(held(until: heldUntil))
        }
        return sentences.joined(separator: " ")
    }

    // Wrapped by width, the ID would break with a hyphen, which is no digit; a one-line field drops the breaks.
    static func lines(of machineID: String) -> String {
        var lines: [Substring] = []
        var rest = Substring(machineID)
        while !rest.isEmpty {
            lines.append(rest.prefix(16))
            rest = rest.dropFirst(16)
        }
        return lines.joined(separator: "\n")
    }

    static func held(until date: Date) -> String {
        String(localized: "Activated without internet until \(EditionWords.day(date)).", bundle: .module)
    }

    // The host comes from the private package's endpoints, through the status.
    static func activationSteps(_ status: AccountStatus?) -> String {
        if let host = status?.manageHost {
            String(
                localized:
                    "On a computer or phone with internet, sign in to your TablePro Account at \(host), then choose Devices > Create offline file. Enter this Mac’s machine ID there, then import the file it makes.",
                bundle: .module)
        } else {
            String(
                localized:
                    "On a computer or phone with internet, sign in to your TablePro Account, then choose Devices > Create offline file. Enter this Mac’s machine ID there, then import the file it makes.",
                bundle: .module)
        }
    }

    static func activateHelp(_ status: AccountStatus) -> String {
        if let host = status.manageHost {
            String(
                localized: "Activate this Mac with a file made for it on your TablePro Account at \(host)",
                bundle: .module)
        } else {
            String(localized: "Activate this Mac with a file made for it on your TablePro Account", bundle: .module)
        }
    }

    static func copyMachineIDHelp(_ status: AccountStatus?) -> String {
        if let host = status?.manageHost {
            String(localized: "Copy the machine ID to paste it on your TablePro Account at \(host)", bundle: .module)
        } else {
            String(localized: "Copy the machine ID to paste it on your TablePro Account", bundle: .module)
        }
    }

    // Under Not signed in.
    static func signedOut(activatedUntil: Date?) -> String {
        activatedUntil.map(held(until:))
            ?? String(
                localized: "Sign in with the account that has your Pro or Team plan to use it on this Mac.",
                bundle: .module)
    }

    // Under Confirmed through: signed out, nothing confirms an activation file again.
    static func confirmedThrough(activated: Bool) -> String {
        activated
            ? String(
                localized:
                    "This Mac’s activation file holds its plan until then. Sign in, or import a newer file, to keep it after that.",
                bundle: .module)
            : String(
                localized: "OSMates confirms the account again before then while the Mac is online.", bundle: .module)
    }

    static func macsFooter(limit: Int?) -> String {
        limit.map {
            String(
                localized:
                    "The account’s plan runs on up to \($0) Macs. Removing a Mac frees its place and signs it out. A Mac activated without internet keeps its place until its file runs out.",
                bundle: .module)
        }
            ?? String(
                localized:
                    "The account’s plan runs on a few Macs at a time. Removing a Mac frees its place and signs it out. A Mac activated without internet keeps its place until its file runs out.",
                bundle: .module)
    }

    static func removeQuestion(_ mac: AccountMac) -> String {
        mac.isThisMac
            ? String(localized: "Remove this Mac from the account?", bundle: .module)
            : String(localized: "Remove “\(mac.name)” from the account?", bundle: .module)
    }

    static func removeMessage(_ mac: AccountMac) -> String {
        mac.isThisMac
            ? String(
                localized:
                    "This Mac signs out, and its place is free for another Mac. It runs OSMates Free until it signs in again, and machines that run keep running.",
                bundle: .module)
            : String(
                localized:
                    "Its place is free for another Mac, and “\(mac.name)” signs out the next time it checks the account.",
                bundle: .module)
    }

    static func removeHelp(_ mac: AccountMac, heldUntil: Date?) -> String {
        if let heldUntil {
            String(
                localized: "Its activation file keeps its place until \(EditionWords.day(heldUntil)).", bundle: .module)
        } else if mac.isThisMac {
            String(localized: "Sign this Mac out and free its place for another Mac", bundle: .module)
        } else {
            String(localized: "Free its place for another Mac", bundle: .module)
        }
    }

    static func remove(_ mac: AccountMac) -> String {
        String(localized: "Remove “\(mac.name)”…", bundle: .module)
    }

    // What signing out leaves this Mac: an activation file keeps its plan, as it keeps its place.
    static func signOut(email: String?, heldUntil: Date?) -> String {
        let signsOut =
            email.map { String(localized: "This Mac signs out of \($0).", bundle: .module) }
            ?? String(localized: "This Mac signs out of its account.", bundle: .module)
        let after =
            heldUntil.map {
                String(
                    localized: "Its activation file keeps its plan until \(EditionWords.day($0)).", bundle: .module)
            }
            ?? String(
                localized: "It runs OSMates Free until it signs in again, and machines that run keep running.",
                bundle: .module)
        return "\(signsOut) \(after)"
    }

    static func alsoRemove(_ status: AccountStatus?, heldUntil: Date?) -> String {
        if let heldUntil {
            String(
                localized: "Its activation file keeps its place until \(EditionWords.day(heldUntil)).", bundle: .module)
        } else if status?.thisMac == nil {
            String(localized: "This Mac holds none of the account’s places.", bundle: .module)
        } else {
            String(localized: "Its place on the account is free for another Mac.", bundle: .module)
        }
    }

    // The status's problem as the pane's one footer line, with how long the account's last word holds.
    static func problem(_ problem: AccountProblem, holdsUntil: Date?) -> String {
        switch problem {
        case .unreachable(let since):
            holdsUntil.map {
                String(
                    localized:
                        "OSMates hasn’t reached the account service since \(EditionWords.day(since)). This Mac keeps its plan until \(EditionWords.day($0)).",
                    bundle: .module)
            }
                ?? String(
                    localized: "OSMates hasn’t reached the account service since \(EditionWords.day(since)).",
                    bundle: .module)
        case .keychainUnavailable:
            String(
                localized:
                    "The login keychain is locked, or won’t give OSMates this Mac’s sign-in without asking, so the account can’t be checked. Log in at this Mac once, or activate it without internet.",
                bundle: .module)
        case .revokeFailed:
            String(
                localized:
                    "OSMates couldn’t tell the account service about the sign-out. This Mac forgot the sign-in anyway, and the service’s copy runs out by itself.",
                bundle: .module)
        }
    }
}
