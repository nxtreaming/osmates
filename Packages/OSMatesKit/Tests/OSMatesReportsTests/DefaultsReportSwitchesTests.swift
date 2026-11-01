import Foundation
import OSMatesApplication
import OSMatesReports
import Testing

// The switches in a suite of their own; a profile's AllowsReports through the injected reader (ADR-0126 point 1).
@Suite(.timeLimit(.minutes(1))) struct DefaultsReportSwitchesTests {
    let suite = "com.osmates.tests.reports.\(UUID().uuidString)"
    let date = Date(timeIntervalSince1970: 1_793_500_000)

    func switches(forced: Bool? = nil) -> DefaultsReportSwitches {
        DefaultsReportSwitches(suite: suite) { key in key == DefaultsReportSwitches.allowsKey ? forced : nil }
    }

    func clean() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    @Test func offByDefault() {
        defer { clean() }
        let switches = switches()
        #expect(switches.isAllowed)
        #expect(ReportSwitch.allCases.allSatisfy { switches.since($0) == nil })
        #expect(UserDefaults(suiteName: suite)?.dictionaryRepresentation().keys.contains("SendsCrashReports") == false)
    }

    @Test func recordsSince() {
        defer { clean() }
        let switches = switches()
        switches.set(.crashReports, on: true, at: date)
        #expect(switches.since(.crashReports) == date && switches.since(.usageStatistics) == nil)
        #expect(UserDefaults(suiteName: suite)?.bool(forKey: "SendsCrashReports") == true)
        switches.set(.crashReports, on: false, at: date.addingTimeInterval(60))
        #expect(switches.since(.crashReports) == nil)
        #expect(UserDefaults(suiteName: suite)?.object(forKey: "CrashReportsSince") == nil)
    }

    @Test func forcedFalseDisablesBoth() {
        defer { clean() }
        switches().set(.usageStatistics, on: true, at: date)
        let managed = switches(forced: false)
        #expect(!managed.isAllowed && managed.since(.usageStatistics) == nil)
        managed.set(.crashReports, on: true, at: date)
        #expect(managed.since(.crashReports) == nil && switches().since(.crashReports) == nil)
    }

    @Test func forcedTrueIsIgnored() {
        defer { clean() }
        let forced = switches(forced: true)
        #expect(forced.isAllowed && forced.since(.crashReports) == nil)
    }

    // What the person turned on under a profile that then turned reports off was turned off: the profile's going
    // brings nothing back.
    @Test func offUnderAProfileStaysOffOnceItGoes() {
        defer { clean() }
        switches().set(.usageStatistics, on: true, at: date)
        let managed = switches(forced: false)
        for which in ReportSwitch.allCases {
            managed.set(which, on: false, at: date)
        }
        #expect(ReportSwitch.allCases.allSatisfy { switches().since($0) == nil })
        #expect(UserDefaults(suiteName: suite)?.object(forKey: "UsageStatisticsSince") == nil)
    }

    // Standard defaults answer with a profile's forced values, as the suite does here.
    @Test func forcedSwitchKeysTurnNothingOn() {
        defer { clean() }
        let date = date
        let forced = DefaultsReportSwitches(suite: suite) { key -> Any? in
            if key == "SendsCrashReports" { return true }
            if key == "CrashReportsSince" { return date }
            return nil
        }
        UserDefaults(suiteName: suite)?.set(true, forKey: "SendsCrashReports")
        UserDefaults(suiteName: suite)?.set(date, forKey: "CrashReportsSince")
        #expect(forced.isAllowed && forced.since(.crashReports) == nil)
        #expect(switches().since(.crashReports) == date)
    }
}
