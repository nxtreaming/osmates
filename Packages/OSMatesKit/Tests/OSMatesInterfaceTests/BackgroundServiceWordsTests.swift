import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

// ADR-0232: the library, Settings > General and the welcome word the background service once, with no "register" and
// no "osmatesd" of their own.
@Suite struct BackgroundServiceWordsTests {
    static let silent = Explanation(
        problem: "The connection to osmatesd was interrupted.", suggestion: "Try again, or restart this Mac.")
    static let states: [BackgroundServiceState] = [
        .running, .off, .waitingForApproval, .didNotStart(.failed("The operation couldn’t be completed.")),
        .didNotStart(.alreadyRegistered), .missingFromApp, .notResponding(silent),
    ]

    @Test func eachProblemHasItsOwnTitleWordsAndNextStep() {
        let off = BackgroundServiceState.off
        #expect(BackgroundServiceWords.title(off) == "Background Service Is Off")
        #expect(
            BackgroundServiceWords.description(off)
                == "OSMates runs machines in its background service. Turn it on to use them.")
        #expect(off.actions.map(BackgroundServiceWords.title(of:)) == ["Turn On"])

        let approval = BackgroundServiceState.waitingForApproval
        #expect(BackgroundServiceWords.title(approval) == "Allow OSMates in System Settings")
        #expect(
            BackgroundServiceWords.description(approval)
                == "macOS keeps OSMates’ background service off until you allow it. In Login Items & Extensions, turn on OSMates under App Background Activity, then come back to this window."
        )
        #expect(approval.actions.map(BackgroundServiceWords.title(of:)) == ["Open Login Items Settings…"])

        let failed = BackgroundServiceState.didNotStart(.failed("The operation couldn’t be completed."))
        #expect(BackgroundServiceWords.title(failed) == "Background Service Didn’t Start")
        #expect(BackgroundServiceWords.description(failed) == "The operation couldn’t be completed.", "macOS's reason")
        #expect(failed.actions.map(BackgroundServiceWords.title(of:)) == ["Try Again"])
        #expect(
            BackgroundServiceWords.description(.didNotStart(.alreadyRegistered))
                == "macOS was still turning it off. Try again in a moment.")

        let missing = BackgroundServiceState.missingFromApp
        #expect(BackgroundServiceWords.title(missing) == "OSMates Is Missing a Part")
        #expect(
            BackgroundServiceWords.description(missing)
                == "This copy lacks its background service. Download OSMates again.")
        #expect(missing.actions.map(BackgroundServiceWords.title(of:)) == ["Open Download Page…"])

        let silent = BackgroundServiceState.notResponding(Self.silent)
        #expect(BackgroundServiceWords.title(silent) == "Background Service Isn’t Responding")
        #expect(BackgroundServiceWords.description(silent) == Self.silent.description, "the connection's own words")
        #expect(silent.actions.map(BackgroundServiceWords.title(of:)) == ["Collect Diagnostics…", "Try Again"])
    }

    @Test func settingsNamesEachStateInItsStatusRow() {
        let statuses = [
            "On", "Off", "Waiting for your approval", "Didn’t start", "Didn’t start", "Missing from this copy",
            "Not responding",
        ]
        #expect(Self.states.map(BackgroundServiceWords.status) == statuses)
        #expect(BackgroundServiceWords.turnOff == "Turn Off…")
        #expect(BackgroundServiceWords.turnOffQuestion == "Turn off the background service?")
    }

    @Test func noWordRegistersOrNamesTheDaemonOrHasADash() {
        // Not responding shows the connection's own words.
        let ours = Self.states.filter { if case .notResponding = $0 { false } else { true } }
        let words =
            Self.states.flatMap { [BackgroundServiceWords.title($0), BackgroundServiceWords.status($0)] }
            + ours.map(BackgroundServiceWords.description)
            + BackgroundServiceAction.allCases.map(BackgroundServiceWords.title(of:))
            + [
                BackgroundServiceWords.purpose, BackgroundServiceWords.turnOff, BackgroundServiceWords.turnOffQuestion,
                BackgroundServiceWords.turnOffMessage, BackgroundServiceWords.turnOffConfirmation,
            ]
        for word in words {
            #expect(!word.localizedCaseInsensitiveContains("register"), "\(word)")
            #expect(!word.contains("osmatesd"), "\(word)")
            #expect(!word.contains("\u{2014}") && !word.contains("\u{00B7}"), "\(word)")
        }
    }

    @Test func eachSymbolIsTheSystems() {
        for state in Self.states {
            let symbol = BackgroundServiceWords.symbolName(state)
            #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "\(symbol)")
        }
    }

    // A button opens another window or app, or asks before it acts, only with an ellipsis.
    @Test func onlyButtonsThatOpenOrAskEndInAnEllipsis() {
        let opening: Set<BackgroundServiceAction> = [.openLoginItems, .openDownloadPage, .collectDiagnostics]
        for action in BackgroundServiceAction.allCases {
            #expect(BackgroundServiceWords.title(of: action).hasSuffix("…") == opening.contains(action), "\(action)")
        }
    }

    // The app runs while the library shows a state, so the file waits for the background service.
    @Test func aWaitingFileWaitsForTheBackgroundService() {
        #expect(
            LibraryWords.waitingFile("debian-13.iso")
                == "“debian-13.iso” opens in the creator once the background service answers.")
    }
}

// ADR-0232: the welcome and Settings > Privacy say the same of each switch.
@Suite struct ReportWordsTests {
    @Test func eachSwitchSaysWhatItSends() {
        #expect(ReportWords.crashReports == "Send crash reports")
        #expect(ReportWords.crashReportsDetail == "When an OSMates program crashes or the app stops responding.")
        #expect(ReportWords.usageStatistics == "Send usage statistics")
        #expect(
            ReportWords.usageStatisticsDetail
                == "Once a day: versions, the Mac’s model and memory, and counts of machines, starts and crashes.")
        #expect(
            ReportWords.privacyFooter
                == "Reports never name your machines, files or accounts, hold nothing from inside your machines, and carry no identifier. Turning a switch off deletes what wasn’t sent."
        )
        #expect(
            ReportWords.betaRequest
                == "Beta testers: please send crash reports, so every crash you run into can be fixed.")
    }

    @Test func noWordSaysWeOrHasADash() {
        let words = [
            ReportWords.crashReports, ReportWords.crashReportsDetail, ReportWords.usageStatistics,
            ReportWords.usageStatisticsDetail, ReportWords.optIn, ReportWords.contents, ReportWords.turningOffDeletes,
            ReportWords.betaRequest, ReportWords.unavailable, ReportWords.managedOff,
        ]
        for word in words {
            let words = word.split { !$0.isLetter }.map { $0.lowercased() }
            #expect(!words.contains("we") && !words.contains("us"), "\(word)")
            #expect(!word.contains("\u{2014}") && !word.contains("\u{00B7}"), "\(word)")
        }
    }
}
