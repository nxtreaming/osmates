import OSMatesDomain

// The process's own footprint and its lifetime peak; nil when the read fails (ADR-0149).
public protocol ProcessMemory: Sendable {
    func footprint() -> ProcessFootprint?
}
