import Foundation
import OSMatesApplication
import OSMatesDomain

/// The published language between `osmatesd` and the processes that talk to it (ADR-0007).
///
/// Every process ships in the same app bundle, but a worker started by an earlier version can outlive an
/// update, so each message carries `version` and the daemon rejects versions it does not speak.
public enum DaemonContract {
    public static let version = 1
    /// Mach service of the daemon's LaunchAgent. It must match the `MachServices` key of
    /// `OSMatesDaemon/com.osmates.OSMates.Daemon.plist`.
    public static let machServiceName = "com.osmates.OSMates.Daemon"
}

/// A request to `osmatesd`. The first group serves `VirtualMachineService`, the second `WorkerCoordinator`.
public enum DaemonRequest: Codable, Sendable {
    case status
    case start(VirtualMachineSpec)
    case stop(VirtualMachineID)
    case listVirtualMachines
    case screenshot(VirtualMachineID)
    case perform([InputAction], machine: VirtualMachineID)
    case listImages
    case createMachine(MachineRequest)
    case startMachine(named: String)
    case deleteMachine(named: String)
    case createSnapshot(machine: String, name: String?, includingMemory: Bool)
    case listSnapshots(machine: String)
    case revertSnapshot(machine: String, snapshot: String)
    case deleteSnapshot(machine: String, snapshot: String)

    case checkIn(VirtualMachineID, worker: Int32)
    case rejoin(MachineAssignment, state: VirtualMachineState, worker: Int32)
    case report(VirtualMachineState, detail: String?, machine: VirtualMachineID)
}

public enum DaemonReply: Codable, Sendable {
    case status(ServiceStatus)
    case virtualMachine(VirtualMachineStatus)
    case virtualMachines([VirtualMachineStatus])
    case screenshot(Screenshot)
    case images([GuestImage])
    case machine(MachineConfiguration)
    case snapshot(SnapshotRecord)
    case snapshots([SnapshotRecord])
    /// Answers `checkIn` and `rejoin`. Carries the shared network's system object as a message attachment when
    /// `sharedNetwork` is set.
    case assignment(MachineAssignment)
    case done
    case failure(ServiceError)
    /// The daemon could not process the message at all, for example because of a version mismatch.
    case rejected(String)
}

/// A request from `osmatesd` to a worker, sent on the session the worker opened. It serves `MachineControl`.
public enum WorkerRequest: Codable, Sendable {
    case screenshot
    case perform([InputAction])
    case snapshot(into: URL, includingMemory: Bool)
}

public enum WorkerReply: Codable, Sendable {
    case screenshot(Screenshot)
    case done
    case failure(ServiceError)
    /// The worker could not process the message at all.
    case rejected(String)
}
