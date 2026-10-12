import Foundation
import OSMatesApplication
import OSMatesDomain

// A worker from an earlier version can outlive an update, so every message carries a version.
public enum DaemonContract {
    public static let version = 1
    // Must match MachServices in OSMatesDaemon/com.osmates.OSMates.Daemon.plist.
    public static let machServiceName = "com.osmates.OSMates.Daemon"
}

// The first group serves VirtualMachineService, the second JobService, the third WorkerCoordinator.
public enum DaemonRequest: Codable, Sendable {
    case status
    case start(VirtualMachineSpec)
    case stop(VirtualMachineID)
    case listVirtualMachines
    case info(machine: String)
    case changeSetting(MachineSettingChange, machine: String)
    case screenshot(VirtualMachineID)
    case displayState(VirtualMachineID)
    case waitForDisplay(VirtualMachineID, until: DisplayCondition, timeout: Duration)
    case perform([InputAction], machine: VirtualMachineID)
    case resizeDisplay(machine: String, width: Int, height: Int, scale: Int?)
    case guest(GuestRequest, machine: VirtualMachineID)
    case signIn(machine: String, assumingLocked: Bool)
    case setPassword(String, machine: String)
    case listImages
    case createMachine(MachineRequest)
    case cloneMachine(CloneRequest)
    case startMachine(named: String)
    case deleteMachine(named: String)
    case createSnapshot(machine: String, name: String?, includingMemory: Bool)
    case listSnapshots(machine: String)
    case revertSnapshot(machine: String, snapshot: String)
    case deleteSnapshot(machine: String, snapshot: String)
    case log(MachineLogSource, machine: String, limit: Int)
    case events(after: UInt64?, machine: VirtualMachineID?, wait: Duration)

    case startJob(JobRequest)
    case job(JobID, wait: Duration)
    case jobOutput(JobID, stream: GuestOutputStream, offset: UInt64, length: Int, wait: Duration)
    case cancelJob(JobID)
    case listJobs

    case checkIn(VirtualMachineID, worker: Int32)
    case rejoin(MachineAssignment, state: VirtualMachineState, worker: Int32)
    case report(VirtualMachineState, detail: String?, machine: VirtualMachineID)
    case record(VirtualMachineEvent.Kind, machine: VirtualMachineID)
    case requestChange(MachineSettingChange, machine: VirtualMachineID)
}

public enum DaemonReply: Codable, Sendable {
    case status(ServiceStatus)
    case virtualMachine(VirtualMachineStatus)
    case virtualMachines([VirtualMachineStatus])
    case info(MachineInfo)
    case screenshot(Screenshot)
    case displayState(DisplayState)
    case displayWait(DisplayWait)
    case displayResize(DisplayResizeResult)
    case guest(GuestReply)
    case verification(Verification)
    case images([GuestImage])
    case machine(MachineConfiguration)
    case snapshot(SnapshotRecord)
    case snapshots([SnapshotRecord])
    case log(String)
    case events([VirtualMachineEvent])
    case job(JobStatus)
    case jobs([JobStatus])
    case output(GuestOutputChunk)
    // Carries the shared network's system object as an attachment when sharedNetwork is set.
    case assignment(MachineAssignment)
    case done
    case failure(ServiceError)
    case rejected(String)
}

// Sent on the session the worker opened.
public enum WorkerRequest: Codable, Sendable {
    case screenshot
    case displayState
    case waitForDisplay(DisplayCondition, timeout: Duration)
    case perform([InputAction])
    case resizeDisplay(DisplaySpec)
    case snapshot(into: URL, includingMemory: Bool)
    case guest(GuestRequest)
    case agentStatus
    case workerLog
    case apply(MachineSettingChange)
    case clipboardStatus
    case shares
}

public enum WorkerReply: Codable, Sendable {
    case screenshot(Screenshot)
    case displayState(DisplayState)
    case displayWait(DisplayWait)
    case displayResize(DisplayResizeResult)
    case guest(GuestReply)
    case agentStatus(GuestAgentStatus)
    case clipboardStatus(ClipboardStatus)
    case shares([ShareStatus])
    case log(String)
    case snapshot(isWhole: Bool)
    case done
    case failure(ServiceError)
    case rejected(String)
}
