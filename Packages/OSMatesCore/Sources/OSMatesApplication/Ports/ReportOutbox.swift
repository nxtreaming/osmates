import Foundation
import OSMatesDomain

// The reports waiting to go to osmates.com, the newest ones sent, and the round's state; the app's alone
// (ADR-0126 point 10). Nothing is written before the first report or state.
public protocol ReportOutbox: Sendable {
    func pending() throws -> [OutboxReport]
    // Whether the report still waits.
    func contains(id: UUID) throws -> Bool
    func add(_ report: OutboxReport) throws
    func remove(id: UUID) throws
    // Keeps the newest 50 sent for 30 days.
    func markSent(_ id: UUID, at date: Date) throws
    func sent() throws -> [OutboxReport]
    func state() throws -> ReporterState
    func setState(_ state: ReporterState) throws
    // Deletes what of the kind waits.
    func clear(kind: ReportKind) throws
}

// A report's envelope as it goes, with when it was made, or when it was sent once it went.
public struct OutboxReport: Hashable, Sendable, Identifiable {
    public var id: UUID
    public var kind: ReportKind
    public var date: Date
    public var data: Data

    public init(id: UUID, kind: ReportKind, date: Date, data: Data) {
        self.id = id
        self.kind = kind
        self.date = date
        self.data = data
    }
}

// Why reports wait, as the Privacy pane says it.
public enum ReportWaiting: String, Codable, Hashable, Sendable {
    // 404 or 503: the site has no endpoint yet, or takes no reports now.
    case notTaken
    // No connection, or another answer.
    case unreachable
}

public struct ReporterState: Codable, Hashable, Sendable {
    // The crash reports modified before it were read.
    public var lastScan: Date?
    // Each incident made into a summary, with when, for 30 days.
    public var incidents: [String: Date]
    public var lastUsageDay: String?
    public var retryAfter: Date?
    public var lastSent: Date?
    public var waiting: ReportWaiting?

    public init(
        lastScan: Date? = nil, incidents: [String: Date] = [:], lastUsageDay: String? = nil, retryAfter: Date? = nil,
        lastSent: Date? = nil, waiting: ReportWaiting? = nil
    ) {
        self.lastScan = lastScan
        self.incidents = incidents
        self.lastUsageDay = lastUsageDay
        self.retryAfter = retryAfter
        self.lastSent = lastSent
        self.waiting = waiting
    }
}
