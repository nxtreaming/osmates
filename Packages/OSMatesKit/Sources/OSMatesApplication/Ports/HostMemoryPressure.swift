import OSMatesDomain

// The Mac's memory pressure as macOS tells a process each change of it (ADR-0170).
public protocol HostMemoryPressure: Sendable {
    var levels: AsyncStream<MemoryPressureLevel> { get }
}
