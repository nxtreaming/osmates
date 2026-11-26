import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

// The app's Settings in words: its panes in order, Show Reports' rows, the beta connection and the edition (ADR-0126,
// ADR-0155, ADR-0164).
@Suite struct SettingsWordsTests {
    @Test func thePanesAreInTheirOrderAndAGoneOneOpensGeneral() {
        #expect(
            SettingsPane.allCases.map(\.title) == [
                "General", "Account", "Agents", "Command Line", "Remote", "Updates", "Privacy",
            ])
        #expect(SettingsPane(rawValue: "license") == nil)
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

    // A cancelled sign-in says nothing; the access a connection lacks says what to do.
    @Test func theBetaConnectionSaysWhatToDo() {
        #expect(SettingsWords.beta(.cancelled) == nil)
        #expect(SettingsWords.beta(.accessDenied)?.hasPrefix("This Discord account isn’t a beta tester") == true)
        #expect(SettingsWords.beta(.keychain("locked")) == "The keychain refused the connection: locked")
        #expect(SettingsWords.access(.connected(BetaMembership(name: "alex", access: .active))) == nil)
        #expect(
            SettingsWords.access(.connected(BetaMembership(name: "alex", access: .rules)))
                == "Accept the Discord server’s rules to get beta updates.")
        #expect(SettingsWords.access(.ended) == "Your beta access ended.")
        #expect(SettingsWords.access(.notConnected) == nil)
    }

    @Test func noWordHasADashOrAMiddleDot() {
        let failures: [BetaLinkFailure] = [
            .accessDenied, .temporarilyUnavailable, .expired, .slowDown, .stateMismatch, .unexpectedAnswer, .refused,
            .unreachable("offline"), .browser("closed"), .keychain("locked"),
        ]
        let words =
            SettingsPane.allCases.map(\.title) + failures.compactMap(SettingsWords.beta)
            + [LaunchAgentStatus.enabled, .requiresApproval, .notRegistered].map(SettingsWords.service)
            + QuitChoice.allCases.map(SettingsWords.quit)
            + ReportProcess.allCases.map { SettingsWords.report(.crash($0)) }
            + Edition.allCases.map(EditionWords.edition) + EditionFeature.allCases.map(EditionWords.feature)
            + EditionFeature.allCases.map(EditionWords.requires)
            + Self.standings.map(EditionWords.standing)
        for word in words {
            #expect(!word.contains("\u{2014}") && !word.contains("\u{00B7}"), "\(word)")
        }
    }

    static let day = Date(timeIntervalSince1970: 1_800_000_000)
    static let standings: [Entitlement] = [
        .free(.builtFromSource), .beta, .free(.account),
        Entitlement(edition: .pro, basis: .account, features: Set(EditionFeature.allCases)),
        .free(.account, lapse: .ended(on: day)), .free(.account, lapse: .unconfirmed(since: day)),
        .free(.account, lapse: .releaseAfterUpdates(updatesThrough: day)), .free(.account, lapse: .unreadable),
        .free(.account, lapse: .macLimit(holders: ["Studio"])), .free(.account, lapse: .removedFromAccount(on: day)),
        .free(.account, lapse: .accountLocked),
    ]

    // Why the Mac runs what it runs, with no price, trial or countdown; Free's limit as a number.
    @Test func theEditionSaysWhyAndNamesNoPrice() {
        let words = Self.standings.map(EditionWords.standing)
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
}
