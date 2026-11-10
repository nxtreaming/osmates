import OSMatesDomain

// The Mac's thermal state: the current one, then each change (ADR-0170).
public protocol HostThermalState: Sendable {
    var levels: AsyncStream<ThermalLevel> { get }
}
