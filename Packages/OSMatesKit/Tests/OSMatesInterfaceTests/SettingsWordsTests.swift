import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

// The app's Settings in words: its panes in order, Show Reports' rows and the beta connection (ADR-0126, ADR-0155).
@Suite struct SettingsWordsTests {
    @Test func thePanesAreInTheirOrderAndAGoneOneOpensGeneral() {
        #expect(
            SettingsPane.allCases.map(\.title) == ["General", "Agents", "Command Line", "Remote", "Updates", "Privacy"])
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
                == "Accept the rules in the OSMates Discord server to get beta updates.")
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
        for word in words {
            #expect(!word.contains("\u{2014}") && !word.contains("\u{00B7}"), "\(word)")
        }
    }
}
