import Foundation
import OSMatesApplication
import OSMatesDomain

// A worker from an earlier version can outlive an update, so every message carries a version.
public enum DaemonContract {
    public static let version = 1
    // Must match MachServices in OSMatesDaemon/com.osmates.OSMates.Daemon.plist.
    public static let machServiceName = "com.osmates.OSMates.Daemon"
}

// The first group serves VirtualMachineService, the second WorkerCoordinator.
public enum DaemonRequest: Codable, Sendable {
    case status
    case start(VirtualMachineSpec)
    case stop(VirtualMachineID)
    case listVirtualMachines
    case screenshot(VirtualMachineID)
    case perform([InputAction], machine: VirtualMachineID)
    case run(GuestCommand, machine: VirtualMachineID)
    case readFile(path: String, offset: UInt64, length: Int, machine: VirtualMachineID)
    case writeFile(GuestFileWrite, machine: VirtualMachineID)
    case guestInfo(VirtualMachineID)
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
    case commandResult(GuestCommandResult)
    case fileChunk(GuestFileChunk)
    case guestInfo(GuestInfo)
    case images([GuestImage])
    case machine(MachineConfiguration)
    case snapshot(SnapshotRecord)
    case snapshots([SnapshotRecord])
    // Carries the shared network's system object as an attachment when sharedNetwork is set.
    case assignment(MachineAssignment)
    case done
    case failure(ServiceError)
    case rejected(String)
}

// Sent on the session the worker opened.
public enum WorkerRequest: Codable, Sendable {
    case screenshot
    case perform([InputAction])
    case snapshot(into: URL, includingMemory: Bool)
    case run(GuestCommand)
    case readFile(path: String, offset: UInt64, length: Int)
    case writeFile(GuestFileWrite)
    case guestInfo
}

public enum WorkerReply: Codable, Sendable {
    case screenshot(Screenshot)
    case commandResult(GuestCommandResult)
    case fileChunk(GuestFileChunk)
    case guestInfo(GuestInfo)
    case done
    case failure(ServiceError)
    case rejected(String)
}
