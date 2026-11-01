import Foundation

// Cut there, Windows can be left unable to start (ADR-0060).
public struct ShutdownWait: Codable, Hashable, Sendable {
    public enum Work: String, Codable, Sendable, CaseIterable {
        // Windows took the shutdown or restarted in it; the screen shows no update work.
        case shuttingDown
        case installingUpdates
    }

    public var work: Work
    public var percent: Int?
    public var since: Date

    public init(work: Work, percent: Int? = nil, since: Date) {
        self.work = work
        self.percent = percent
        self.since = since
    }
}
