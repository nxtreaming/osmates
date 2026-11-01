import Foundation
import OSMatesDomain

// osmates.com's reports endpoint: a GET that names the kinds it takes, then one POST per report (ADR-0126 point 10).
public protocol ReportTransport: Sendable {
    func endpoint() async -> ReportDiscovery
    func send(_ data: Data) async -> ReportSendOutcome
}

public enum ReportDiscovery: Hashable, Sendable {
    case accepts(Set<ReportKind>, maxBytes: Int)
    // 404: no endpoint yet.
    case missing
    // 429 or 503, with its Retry-After when it gave one.
    case wait(Duration?)
    // No connection, or another answer.
    case unreachable(String)
}

public enum ReportSendOutcome: Hashable, Sendable {
    // 201.
    case stored
    // 200: the site has its id or incident.
    case duplicate
    // 400, 413 or 415: the report goes no further.
    case refused(Int)
    // 429 or 503.
    case wait(Duration?)
    // 404, another answer or no connection: every report stays.
    case unavailable(String)
}
