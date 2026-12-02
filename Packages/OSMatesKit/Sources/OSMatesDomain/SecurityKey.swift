import Foundation

// A machine's security key: a FIDO2 authenticator on the engine's USB controller whose every use the person confirms
// on the Mac (ADR-0199).
public enum SecurityKey {
    // How long the key waits for the person, as hardware keys do; CTAPHID keepalives hold the guest that long.
    public static let answerTime = Duration.seconds(30)
    // Guest text the sheet shows, cut to this many characters.
    public static let shownLength = 64

    // The relying party's ID or an account's name as the guest sent it, cut short and without control or format
    // characters, such as a right-to-left override that would show another site's name: guest text, which the sheet
    // shows as it is and never as markup.
    public static func shown(_ text: String) -> String {
        let printable = String(
            String.UnicodeScalarView(
                text.unicodeScalars.filter { scalar in
                    switch scalar.properties.generalCategory {
                    case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: false
                    default: true
                    }
                }))
        guard printable.count > shownLength else { return printable }
        return String(printable.prefix(shownLength - 1)) + "…"
    }
}

// What the key asks the person on the Mac, in the machine's window. Its texts are the guest's, already shortened.
public struct SecurityKeyQuestion: Hashable, Sendable {
    public enum Purpose: Hashable, Sendable {
        // authenticatorMakeCredential, or a token for it: a new passkey for the site and the account, when known.
        case register(site: String, account: String?)
        // authenticatorGetAssertion, or a token for it: a sign-in; with several accounts the person picks one.
        case signIn(site: String, accounts: [String])
        // The site already has a passkey on the key, which the answer tells the guest whatever it is.
        case alreadyRegistered(site: String)
        // authenticatorCredentialManagement: the platform lists, changes or deletes the key's passkeys.
        case manage
        // authenticatorSelection: the platform asks which of its keys the person means.
        case select
        // authenticatorReset: every passkey on the key goes.
        case erase
    }

    public var machine: String
    public var purpose: Purpose

    public init(machine: String, purpose: Purpose) {
        self.machine = machine
        self.purpose = purpose
    }
}

public enum SecurityKeyAnswer: Hashable, Sendable {
    // Touch ID or the Mac's password confirmed it; `account` is the one picked among several.
    case confirmed(account: Int?)
    // The person said no.
    case declined
    // Nobody answered in time, or the guest cancelled.
    case timedOut
    // Touch ID and the password did not confirm the person.
    case notVerified
}

public enum SecurityKeyError: Error, Equatable, Sendable, CustomStringConvertible {
    case notOnThisMachine
    // Its passkeys cannot be opened, as in a bundle copied from another Mac, whose Secure Enclave alone opens them.
    case notOpened(machine: String, reason: String)

    public var description: String {
        switch self {
        case .notOnThisMachine:
            "Only a machine on the OSMates engine, Windows or Linux, has a security key."
        case .notOpened(let machine, let reason):
            "The security key of \(machine) didn't start: \(reason) Turning the key off, which erases its passkeys, "
                + "lets the machine start."
        }
    }
}
