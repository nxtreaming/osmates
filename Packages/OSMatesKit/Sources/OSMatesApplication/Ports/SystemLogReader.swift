import Foundation
import OSMatesDomain

// The unified log, read by the client that gathers diagnostics (ADR-0100 point 4).
public protocol SystemLogReader: Sendable {
    func entries(in interval: DateInterval, predicate: String, within limit: Duration) async throws
        -> [SystemLogEntry]
}

public enum SystemLogProblem: Error, Hashable, Sendable, CustomStringConvertible {
    // `log` takes administrators only.
    case notAdministrator(String)
    case timedOut
    // Every entry lacked the keys the reader takes: log(1)'s output changed.
    case keysChanged(String)
    case failed(String)

    public var description: String {
        switch self {
        case .notAdministrator: "reading the unified log needs an administrator account"
        case .timedOut: "log show ran out of its time"
        case .keysChanged(let reason): reason
        case .failed(let reason): reason
        }
    }
}
