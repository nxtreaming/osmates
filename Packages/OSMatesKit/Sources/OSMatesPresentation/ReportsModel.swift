import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Settings > Privacy, the welcome's two switches and Show Reports (ADR-0126 points 1, 12 and 14). Without a Reporter,
// a build without OSMatesReportsURL, both switches are off and disabled.
@MainActor
@Observable
public final class ReportsModel {
    public struct Row: Hashable, Sendable, Identifiable {
        public enum Subject: Hashable, Sendable {
            case crash(ReportProcess)
            case hang(ReportProcess, milliseconds: Int)
            // The UTC day's start.
            case usage(Date)
            case unreadable
        }

        public var id: UUID
        public var subject: Subject
        public var date: Date
        // The report exactly as it goes.
        public var json: String

        public init(id: UUID, subject: Subject, date: Date, json: String) {
            self.id = id
            self.subject = subject
            self.date = date
            self.json = json
        }
    }

    public let isAvailable: Bool
    public private(set) var isManagedOff = false
    public private(set) var sendsCrashReports = false
    public private(set) var sendsUsageStatistics = false
    public private(set) var lastSent: Date?
    public private(set) var waiting: ReportWaiting?
    public private(set) var waitingRows: [Row] = []
    public private(set) var sentRows: [Row] = []
    // Why the outbox couldn't be read, in the system's words: its rows are then unknown, not none.
    public private(set) var listingFailure: String?
    @ObservationIgnored private let switches: any ReportSwitches
    @ObservationIgnored private let reporter: Reporter?
    @ObservationIgnored private let now: @Sendable () -> Date

    public init(switches: any ReportSwitches, reporter: Reporter?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.switches = switches
        self.reporter = reporter
        self.now = now
        isAvailable = reporter != nil
        readSwitches()
    }

    public var canChange: Bool { isAvailable && !isManagedOff }

    public func setCrashReports(_ on: Bool) async {
        await set(.crashReports, on: on)
    }

    public func setUsageStatistics(_ on: Bool) async {
        await set(.usageStatistics, on: on)
    }

    // Turning a switch on records when and runs a round; turning it off deletes what of it waits.
    private func set(_ which: ReportSwitch, on: Bool) async {
        guard canChange, let reporter else { return }
        switches.set(which, on: on, at: now())
        readSwitches()
        await reporter.switchChanged(which)
        if on {
            await reporter.round()
        }
        await reload()
    }

    public func reload() async {
        readSwitches()
        guard let reporter else { return }
        if isManagedOff {
            for which in ReportSwitch.allCases {
                await reporter.switchChanged(which)
            }
        }
        let status = await reporter.status()
        lastSent = status.lastSent
        waiting = status.waiting
        do {
            let listing = try await reporter.listing()
            waitingRows = listing.waiting.map(Self.row)
            sentRows = listing.sent.map(Self.row)
            listingFailure = nil
        } catch {
            waitingRows = []
            sentRows = []
            listingFailure = error.localizedDescription
        }
    }

    // A profile that turns reports off turns the switches off for good, as the Reporter does, which catches a profile
    // that came while the app runs.
    private func readSwitches() {
        isManagedOff = !switches.isAllowed
        if isManagedOff {
            for which in ReportSwitch.allCases {
                switches.set(which, on: false, at: now())
            }
        }
        sendsCrashReports = isAvailable && switches.since(.crashReports) != nil
        sendsUsageStatistics = isAvailable && switches.since(.usageStatistics) != nil
    }

    static func row(_ report: OutboxReport) -> Row {
        let envelope = try? JSONDecoder().decode(ReportEnvelope.self, from: report.data)
        return Row(
            id: report.id, subject: envelope.map(subject) ?? .unreadable, date: report.date,
            json: String(decoding: report.data, as: UTF8.self))
    }

    static func subject(_ envelope: ReportEnvelope) -> Row.Subject {
        if let crash = envelope.crash {
            return .crash(crash.process)
        }
        if let hang = envelope.hang {
            return .hang(hang.process, milliseconds: hang.milliseconds)
        }
        if let usage = envelope.usage, let day = ReportDay.interval(usage.day)?.start {
            return .usage(day)
        }
        return .unreadable
    }
}
