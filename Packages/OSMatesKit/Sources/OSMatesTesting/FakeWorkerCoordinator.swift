import OSMatesApplication
import OSMatesDomain
import Synchronization

/// A `WorkerCoordinator` that assigns one machine and records every state report.
public final class FakeWorkerCoordinator: WorkerCoordinator {
    public struct Report: Equatable, Sendable {
        public var state: VirtualMachineState
        public var detail: String?

        public init(state: VirtualMachineState, detail: String? = nil) {
            self.state = state
            self.detail = detail
        }
    }

    private let assignment: MachineAssignment
    private let state = Mutex<(checkIns: [Int32], reports: [Report])>(([], []))

    public init(assignment: MachineAssignment) {
        self.assignment = assignment
    }

    public var checkIns: [Int32] {
        state.withLock { $0.checkIns }
    }

    public var reports: [Report] {
        state.withLock { $0.reports }
    }

    public var reportedStates: [VirtualMachineState] {
        reports.map(\.state)
    }

    public func checkIn(_ id: VirtualMachineID, worker: Int32) async throws -> MachineAssignment {
        state.withLock { $0.checkIns.append(worker) }
        return assignment
    }

    public func report(_ state: VirtualMachineState, detail: String?, for id: VirtualMachineID) async throws {
        self.state.withLock { $0.reports.append(Report(state: state, detail: detail)) }
    }
}
