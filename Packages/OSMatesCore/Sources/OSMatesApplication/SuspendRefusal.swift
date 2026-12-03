import Foundation
import OSMatesDomain

// Why a machine cannot suspend now, which a quit's question words for the person (ADR-0064, ADR-0091).
public enum SuspendRefusal: Codable, Hashable, Sendable, CustomStringConvertible {
    // A throwaway clone, an installation or a spec without a suspension place.
    case noPlace
    // The engine cannot save this machine's configuration, with its reason.
    case unsupported(String)
    case starting
    case notRunning
    // The host holds the guest; the person's own pause is no refusal.
    case held(PauseReason)
    case shuttingDown
    // Its saved memory would not load (ADR-0079 point 13).
    case memoryRefused(SavedMemoryRefusal)

    public var description: String {
        switch self {
        case .noPlace: "it has no place for its memory, as a temporary machine, an installation or a spec without one"
        case .unsupported(let reason): reason
        case .starting: "it is still starting"
        case .notRunning: "it is not running"
        case .held(let reason): "it is paused: \(reason.cause)"
        case .shuttingDown: "it is shutting down"
        case .memoryRefused(let refusal): refusal.description
        }
    }
}
