import Foundation
import OSMatesDomain

// Takes every event the supervisor records, in its order, without making it wait (ADR-0110).
public protocol MachineEventSink: Sendable {
    nonisolated func note(_ event: VirtualMachineEvent)
}
