import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The events a sink was handed, in order.
public final class FakeMachineEventSink: MachineEventSink {
    private let noted = Mutex<[VirtualMachineEvent]>([])

    public init() {}

    public var events: [VirtualMachineEvent] {
        noted.withLock { $0 }
    }

    public func note(_ event: VirtualMachineEvent) {
        noted.withLock { $0.append(event) }
    }
}
