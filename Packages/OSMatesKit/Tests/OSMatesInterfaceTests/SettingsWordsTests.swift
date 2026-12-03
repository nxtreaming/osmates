import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

@testable import OSMatesInterface

// The app's Settings in words (ADR-0126, ADR-0155, ADR-0164).
@Suite struct SettingsWordsTests {
    @Test func thePanesAreInTheirOrderAndAGoneOneOpensGeneral() {
        #expect(
            SettingsPane.allCases.map(\.title) == [
                "General", "Account", "Agents", "Command Line", "Remote", "Storage", "Updates", "Privacy",
            ])
        #expect(SettingsPane(rawValue: "license") == nil)
        #expect(SettingsPane(stored: "license") == .general)
        #expect(SettingsPane(stored: nil) == .general)
        #expect(SettingsPane(stored: "storage") == .storage)
        #expect(SettingsPane(rawValue: "commandLine") == .commandLine)
        #expect(Set(SettingsPane.allCases.map(\.symbolName)).count == SettingsPane.allCases.count)
    }

    @Test func theServiceSaysItsStateAndItsNetworks() {
        #expect(SettingsWords.service(.enabled) == "Running")
        #expect(SettingsWords.service(.requiresApproval) == "Waiting for approval in Login Items")
        #expect(SettingsWords.service(.notRegistered) == "Not registered")
        #expect(SettingsWords.networks([]) == "None")
        #expect(
            SettingsWords.networks([NetworkSpec(name: "lab", mode: .hostOnly), NetworkSpec(name: "default")])
                == "lab (host-only) and default (shared)")
    }

    // Numbers and days in the Mac's own format.
    @Test func aReportSaysWhatItIsAbout() throws {
        let tenths = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1))
        #expect(SettingsWords.report(.crash(.daemon)) == "Crash in osmatesd")
        #expect(SettingsWords.report(.crash(.virtualization)) == "Crash in a machine’s Virtualization service")
        #expect(
            SettingsWords.report(.hang(.app, milliseconds: 4200))
                == "OSMates stopped responding for \(4.2.formatted(tenths)) seconds")
        #expect(
            SettingsWords.report(.hang(.worker, milliseconds: 2000))
                == "A machine’s window stopped responding for \(2.0.formatted(tenths)) seconds")
        let day = try #require(ReportDay.interval("2026-11-02")).start
        var utc = Date.FormatStyle.dateTime.day().month(.wide).year()
        utc.timeZone = .gmt
        #expect(SettingsWords.report(.usage(day)) == "Usage for \(day.formatted(utc))")
        #expect(SettingsWords.report(.usage(day)).contains("2026"))
        #expect(SettingsWords.report(.unreadable) == "Report")
    }

    @Test func noWordHasADashOrAMiddleDot() {
        let words =
            SettingsPane.allCases.map(\.title)
            + SettingsItem.allCases.flatMap { [$0.title] + $0.keywords }.map { String(localized: $0) }
            + [LaunchAgentStatus.enabled, .requiresApproval, .notRegistered].map(SettingsWords.service)
            + QuitChoice.allCases.map(SettingsWords.quit)
            + ReportProcess.allCases.map { SettingsWords.report(.crash($0)) }
            + Edition.allCases.map(EditionWords.edition) + EditionFeature.allCases.map(EditionWords.feature)
            + EditionFeature.allCases.map(EditionWords.requires)
            + Self.standings.map { EditionWords.standing($0) }
            + Self.standings.map { EditionWords.standing($0, signedIn: true) }
            + Self.accountWords
        for word in words {
            #expect(!word.contains("\u{2014}") && !word.contains("\u{00B7}"), "\(word)")
        }
    }

    static let day = Date(timeIntervalSince1970: 1_800_000_000)
    static let standings: [Entitlement] = [
        .free(.builtFromSource), .beta, .free(.account),
        Entitlement(edition: .pro, basis: .account, features: Set(EditionFeature.allCases)),
        .free(.account, lapse: .ended(on: day)), .free(.account, lapse: .unconfirmed(since: day)),
        .free(.account, lapse: .releaseAfterUpdates(updatesThrough: day)),
        .free(.account, lapse: .releaseBetweenUpdates(ended: day, renewed: day.addingTimeInterval(20 * 86_400))),
        .free(.account, lapse: .releaseBeforeListedUpdates(from: day)), .free(.account, lapse: .unreadable),
        .free(.account, lapse: .macLimit(holders: ["Studio"])), .free(.account, lapse: .macLimit(holders: [])),
        .free(.account, lapse: .removedFromAccount(on: day)), .free(.account, lapse: .accountLocked),
        Entitlement(edition: .team, basis: .account, features: Set(EditionFeature.allCases)),
    ]

    static let held = AccountMac(
        id: FakeAccountService.otherMac.id, name: "Studio", lastSeen: day, licensedSince: day, offlineUntil: day)
    static let unplaced = AccountMac(id: FakeAccountService.otherMac.id, name: "Attic")

    static var accountWords: [String] {
        let actions: [AccountModel.Failure.Action] = [.signIn, .signOut, .removeMac, .refresh, .importFile]
        let problems: [AccountProblem] = [.unreachable(since: day), .keychainUnavailable, .revokeFailed]
        let macs = [FakeAccountService.thisMac, FakeAccountService.otherMac, held, unplaced]
        return actions.map(AccountWords.failure) + [[], ["Acme"], ["Acme", "Lab"]].map(AccountWords.signedIn)
            + problems.flatMap {
                [AccountWords.problem($0, holdsUntil: day), AccountWords.problem($0, holdsUntil: nil)]
            }
            + macs.flatMap {
                [
                    AccountWords.mac($0, heldUntil: $0.offlineUntil), AccountWords.removeQuestion($0),
                    AccountWords.removeMessage($0), AccountWords.removeHelp($0, heldUntil: $0.offlineUntil),
                    AccountWords.remove($0),
                ]
            }
            + [AccountWords.thisMac(FakeAccountService.signedIn, heldUntil: day), AccountWords.macsFooter(limit: 3)]
            + [
                AccountWords.signOut(email: "ada@example.com", heldUntil: day),
                AccountWords.signOut(email: nil, heldUntil: nil),
            ]
            + [AccountWords.alsoRemove(FakeAccountService.signedIn, heldUntil: day), AccountWords.held(until: day)]
            + [AccountWords.signedOut(activatedUntil: day), AccountWords.signedOut(activatedUntil: nil)]
            + [true, false].map(AccountWords.confirmedThrough)
            + [EditionWords.updatesFrom("1.0"), EditionWords.updatesFromDetail("1.0")]
            + [FakeAccountService.signedOut, AccountStatus(availability: .signedOut)].flatMap {
                [
                    AccountWords.activationSteps($0), AccountWords.activateHelp($0),
                    AccountWords.copyMachineIDHelp($0),
                ]
            }
    }

    // Why the Mac runs what it runs, with no price, trial or countdown; Free's limit as a number.
    @Test func theEditionSaysWhyAndNamesNoPrice() {
        let words = Self.standings.map { EditionWords.standing($0) }
        #expect(Set(words).count == Self.standings.count)
        for word in words {
            #expect(!word.contains("$") && !word.localizedCaseInsensitiveContains("trial"), "\(word)")
        }
        #expect(EditionWords.standing(.free(.builtFromSource)).contains("built from source"))
        #expect(EditionWords.machinesAtOnce(.free(.account)) == 2.formatted())
        #expect(EditionWords.machinesAtOnce(.beta) == "Any number")
        #expect(Set(EditionFeature.allCases.map(EditionWords.feature)).count == EditionFeature.allCases.count)
    }

    // A control left out names the edition that adds it: Team's own features never say Pro.
    @Test func aFooterNamesTheEditionThatAddsTheFeature() {
        for feature in EditionFeature.allCases {
            let expected = feature.edition == .team ? "Requires OSMates Team." : "Requires OSMates Pro."
            #expect(EditionWords.requires(feature) == expected, "\(feature)")
        }
        #expect(EditionWords.requires(.keepMacAwake) == "Requires OSMates Pro.")
        #expect(EditionWords.requires(.auditExport) == "Requires OSMates Team.")
    }

    // Free signed out needs no account, signed in the account has no plan, and a Mac limit names its Macs.
    @Test func theStandingFollowsTheAccount() {
        #expect(
            EditionWords.standing(.free(.account))
                == "OSMates Free needs no account. Signed out, OSMates sends nothing to an account.")
        #expect(
            EditionWords.standing(.free(.account), signedIn: true)
                == "The account has no Pro or Team plan, so this Mac runs Free.")
        let team = Entitlement(edition: .team, basis: .account, features: Set(EditionFeature.allCases))
        #expect(EditionWords.standing(team) == "This Mac’s account gives it everything Pro and Team add.")
        #expect(EditionWords.standing(.pro()) == "This Mac’s account gives it everything Pro adds.")
        let full = EditionWords.standing(.free(.account, lapse: .macLimit(holders: ["Studio", "Attic"])))
        #expect(full.hasPrefix("The account’s Macs are all in use: “Studio” and “Attic”."), "\(full)")
        #expect(full.contains("until one of them is removed from the account"))
        #expect(
            EditionWords.standing(.free(.account, lapse: .macLimit(holders: [])))
                .hasPrefix("All of the account’s Macs are in use"))
        // A lapse is the account's word whether or not this Mac is signed in.
        for entitlement in Self.standings where entitlement.lapse != nil {
            #expect(EditionWords.standing(entitlement) == EditionWords.standing(entitlement, signedIn: true))
        }
    }

    // A renewal paid now covers releases dated from that day, so it never gives Pro to the release that runs.
    @Test func aReleasePastTheYearPromisesNoRenewalForIt() {
        let words = EditionWords.standing(.free(.account, lapse: .releaseAfterUpdates(updatesThrough: Self.day)))
        #expect(
            words
                == "This release came out after this Mac’s year of Pro updates ended on \(EditionWords.day(Self.day)), "
                + "so it runs Free. A renewal gives Pro to releases dated from the day you pay. To run Pro now, install "
                + "a release from before that day.")
        #expect(!words.contains("Renew Pro") && !words.contains("until you renew"))
    }

    // Pro bought before 1.0: its year starts with 1.0, and the betas before it run as Pro; no countdown (ADR-0222).
    @Test func proBeforeOnePointZeroSaysWhenItsYearStarts() throws {
        let waiting = Entitlement.pro(validThrough: Self.day, updatesFrom: "1.0.0")
        let release = try #require(waiting.updatesFromName)
        #expect(EditionWords.updatesFrom(release) == "A year from OSMates 1.0")
        #expect(
            EditionWords.updatesFromDetail(release)
                == "Your year of updates starts on the day OSMates 1.0 comes out. Until then, every beta runs as Pro.")
        #expect(EditionWords.edition(waiting.edition) == "OSMates Pro")
        #expect(EditionWords.standing(waiting) == "This Mac’s account gives it everything Pro adds.")
    }

    // A release dated in a year the token left out never reads as one past the last year.
    @Test func aReleaseBeforeTheOldestListedYearSaysRenewingDoesntHelp() {
        let words = EditionWords.standing(.free(.account, lapse: .releaseBeforeListedUpdates(from: Self.day)))
        #expect(
            words
                == "This release came out before the oldest year of Pro updates this Mac’s account lists, from "
                + "\(EditionWords.day(Self.day)), so it runs Free. Renewing doesn’t change that. A later release dated "
                + "within the current year of updates runs as Pro.")
    }

    // Who signed in and the teams whose seat gives Team, this Mac among the account's places, and each Mac's row.
    @Test func theAccountSaysWhoAndWhichMacs() {
        let day = EditionWords.day(Self.day)
        #expect(AccountWords.signedIn(teams: []) == "Signed in")
        #expect(AccountWords.signedIn(teams: ["Acme"]) == "A seat in “Acme”")
        #expect(AccountWords.signedIn(teams: ["Acme", "Lab"]) == "Seats in “Acme” and “Lab”")

        let status = FakeAccountService.signedIn
        #expect(AccountWords.thisMac(status, heldUntil: nil) == "2 of 3 Macs in use.")
        #expect(
            AccountWords.thisMac(status, heldUntil: Self.day)
                == "2 of 3 Macs in use. Activated without internet until \(day).")
        var placeless = status
        placeless.thisMac = nil
        placeless.macsInUse = 3
        #expect(
            AccountWords.thisMac(placeless, heldUntil: nil) == "Holds none of the account’s places. 3 of 3 Macs in use."
        )
        placeless.macsInUse = nil
        #expect(AccountWords.thisMac(placeless, heldUntil: nil) == "Holds none of the account’s places.")

        #expect(AccountWords.mac(FakeAccountService.thisMac, heldUntil: nil) == "This Mac.")
        let seen = EditionWords.day(Date(timeIntervalSince1970: 1_799_000_000))
        #expect(AccountWords.mac(FakeAccountService.otherMac, heldUntil: nil) == "Last seen \(seen).")
        #expect(
            AccountWords.mac(Self.held, heldUntil: Self.day)
                == "Last seen \(day). Activated without internet until \(day).")
        #expect(AccountWords.mac(Self.unplaced, heldUntil: nil) == "Holds none of the account’s places.")
        #expect(AccountWords.macsFooter(limit: 3).hasPrefix("The account’s plan runs on up to 3 Macs."))
    }

    // Signed out on an activation file, the pane says until when, and that nothing confirms the file again.
    @Test func aSignedOutMacOnAnActivationFileSaysUntilWhen() {
        let day = EditionWords.day(Self.day)
        #expect(AccountWords.signedOut(activatedUntil: Self.day) == "Activated without internet until \(day).")
        #expect(
            AccountWords.signedOut(activatedUntil: nil)
                == "Sign in with the account that has your Pro or Team plan to use it on this Mac.")
        #expect(AccountWords.confirmedThrough(activated: true).hasPrefix("This Mac’s activation file holds its plan"))
        #expect(
            AccountWords.confirmedThrough(activated: false)
                == "OSMates confirms the account again before then while the Mac is online.")
    }

    // The account's host comes from the status the private package reports, never from these words.
    @Test func activatingWithoutInternetNamesTheAccountsHostWhenTheStatusHasIt() {
        let signedOut = FakeAccountService.signedOut
        #expect(
            AccountWords.activationSteps(signedOut)
                == "On a computer or phone with internet, sign in to your TablePro Account at account.example.com, "
                + "then choose Devices > Create offline file. Enter this Mac’s machine ID there, then import the file "
                + "it makes.")
        #expect(
            AccountWords.activateHelp(signedOut)
                == "Activate this Mac with a file made for it on your TablePro Account at account.example.com")
        #expect(
            AccountWords.copyMachineIDHelp(signedOut)
                == "Copy the machine ID to paste it on your TablePro Account at account.example.com")
        var hostless = signedOut
        hostless.manageURL = nil
        #expect(
            AccountWords.activationSteps(hostless)
                == "On a computer or phone with internet, sign in to your TablePro Account, then choose Devices > "
                + "Create offline file. Enter this Mac’s machine ID there, then import the file it makes.")
        #expect(AccountWords.activationSteps(nil) == AccountWords.activationSteps(hostless))
        #expect(
            AccountWords.activateHelp(hostless) == "Activate this Mac with a file made for it on your TablePro Account")
        #expect(
            AccountWords.copyMachineIDHelp(hostless) == "Copy the machine ID to paste it on your TablePro Account")
    }

    // Whole lines of 16 digits, nothing added but the breaks, so the ID wraps nowhere else.
    @Test func theMachineIDShowsInLinesOfSixteen() {
        let lines = AccountWords.lines(of: FakeHostIdentity.sampleID).split(separator: "\n")
        #expect(lines.count == 4 && lines.allSatisfy { $0.count == 16 })
        #expect(lines.joined() == FakeHostIdentity.sampleID)
        #expect(AccountWords.lines(of: "abc") == "abc" && AccountWords.lines(of: "").isEmpty)
    }

    // Removing this Mac is a sign-out; another Mac signs out at its next check; a held Mac says until when.
    @Test func removingAMacSaysWhatHappensToIt() {
        let day = EditionWords.day(Self.day)
        #expect(AccountWords.removeQuestion(FakeAccountService.thisMac) == "Remove this Mac from the account?")
        #expect(AccountWords.removeQuestion(FakeAccountService.otherMac) == "Remove “Studio” from the account?")
        #expect(AccountWords.removeMessage(FakeAccountService.thisMac).hasPrefix("This Mac signs out"))
        #expect(AccountWords.removeMessage(FakeAccountService.otherMac).contains("“Studio” signs out the next time"))
        #expect(AccountWords.remove(FakeAccountService.otherMac) == "Remove “Studio”…")
        #expect(
            AccountWords.removeHelp(Self.held, heldUntil: Self.day)
                == "Its activation file keeps its place until \(day).")
        #expect(AccountWords.removeHelp(FakeAccountService.thisMac, heldUntil: nil).hasPrefix("Sign this Mac out"))
    }

    // Signing out keeps the plan an activation file holds; removing this Mac is off while it holds the place.
    @Test func signingOutSaysWhatThisMacKeeps() {
        let day = EditionWords.day(Self.day)
        #expect(
            AccountWords.signOut(email: "ada@example.com", heldUntil: nil)
                == "This Mac signs out of ada@example.com. It runs OSMates Free until it signs in again, and machines that run keep running."
        )
        #expect(
            AccountWords.signOut(email: nil, heldUntil: Self.day)
                == "This Mac signs out of its account. Its activation file keeps its plan until \(day).")
        #expect(
            AccountWords.alsoRemove(FakeAccountService.signedIn, heldUntil: Self.day)
                == "Its activation file keeps its place until \(day).")
        #expect(
            AccountWords.alsoRemove(FakeAccountService.signedIn, heldUntil: nil)
                == "Its place on the account is free for another Mac.")
        var placeless = FakeAccountService.signedIn
        placeless.thisMac = nil
        #expect(AccountWords.alsoRemove(placeless, heldUntil: nil) == "This Mac holds none of the account’s places.")
    }

    // One footer line per problem, with how long the last word holds when it does; a step's failure names the step.
    @Test func aProblemIsOneLineAndAFailureNamesItsStep() {
        let day = EditionWords.day(Self.day)
        #expect(
            AccountWords.problem(.unreachable(since: Self.day), holdsUntil: Self.day)
                == "OSMates hasn’t reached the account service since \(day). This Mac keeps its plan until \(day).")
        #expect(
            AccountWords.problem(.unreachable(since: Self.day), holdsUntil: nil)
                == "OSMates hasn’t reached the account service since \(day).")
        #expect(AccountWords.problem(.keychainUnavailable, holdsUntil: nil).contains("activate it without internet"))
        #expect(AccountWords.problem(.revokeFailed, holdsUntil: nil).contains("forgot the sign-in anyway"))
        let actions: [AccountModel.Failure.Action] = [.signIn, .signOut, .removeMac, .refresh, .importFile]
        #expect(Set(actions.map(AccountWords.failure)).count == actions.count)
        for word in Self.accountWords {
            #expect(!word.contains("$") && !word.isEmpty, "\(word)")
        }
    }
}
