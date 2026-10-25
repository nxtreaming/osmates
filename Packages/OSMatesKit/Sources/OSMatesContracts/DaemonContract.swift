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
    case stop(VirtualMachineID, force: Bool)
    case pause(VirtualMachineID)
    case resume(VirtualMachineID)
    case listVirtualMachines
    case info(machine: String)
    case changeSetting(MachineSettingChange, machine: String)
    case screenshot(VirtualMachineID)
    case displayState(VirtualMachineID)
    case waitForDisplay(VirtualMachineID, until: DisplayCondition, timeout: Duration)
    case perform([InputAction], machine: VirtualMachineID)
    case resizeDisplay(machine: String, width: Int, height: Int, scale: Int?)
    case guest(GuestRequest, machine: VirtualMachineID)
    case waitForGuestAgent(VirtualMachineID, wait: Duration)
    case signIn(machine: String, assumingLocked: Bool)
    case setPassword(String, machine: String)
    case sshEndpoint(machine: String, user: String?, renewHostKey: Bool)
    case listTemplates
    case latestRestoreImage
    case library
    case thumbnail(VirtualMachineID)
    // The file travels as the message's attachment, a descriptor; `name` is the one it shows the person (ADR-0047).
    case inspectInstallationFile(template: String, name: String)
    case storageEstimate(template: String, diskSize: UInt64, file: InstallationFileInfo?)
    case cloneMachine(CloneRequest)
    case startMachine(named: String, opensWindow: Bool)
    case deleteMachine(named: String)
    case createSnapshot(machine: String, name: String?, includingMemory: Bool)
    case listSnapshots(machine: String)
    case revertSnapshot(machine: String, snapshot: String)
    case deleteSnapshot(machine: String, snapshot: String)
    case log(MachineLogSource, machine: String, limit: Int)
    case events(after: UInt64?, machine: String?, wait: Duration)

    // With `file`, the installation file travels as the message's attachment.
    case startJob(JobRequest, file: String?)
    case job(JobID, wait: Duration)
    case jobOutput(JobID, stream: GuestOutputStream, offset: UInt64, length: Int, wait: Duration)
    case cancelJob(JobID)
    case listJobs

    case checkIn(VirtualMachineID, worker: Int32)
    case rejoin(MachineAssignment, state: VirtualMachineState, worker: Int32)
    case report(
        VirtualMachineState, detail: String?, pauseReason: PauseReason?, shutdownWait: ShutdownWait?,
        machine: VirtualMachineID)
    case reportProgress(Double, machine: VirtualMachineID)
    case record(VirtualMachineEvent.Kind, machine: VirtualMachineID)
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
    case guestAgentWait(GuestAgentWait)
    case verification(Verification)
    case sshEndpoint(SSHEndpoint)
    case templates([MachineTemplate])
    case restoreImage(RestoreImage)
    case library(LibraryListing)
    case thumbnail(MachineThumbnail?)
    case installationFile(InstallationFileInfo)
    case estimate(StorageEstimate)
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
    case screenshot(maxPixelSize: Int?)
    case displayState
    case waitForDisplay(DisplayCondition, timeout: Duration)
    case perform([InputAction])
    case resizeDisplay(DisplaySpec)
    case snapshot(into: URL, includingMemory: Bool)
    case guest(GuestRequest)
    case waitForAgent(Duration)
    case agentStatus
    case workerLog
    case apply(MachineSettingChange)
    case clipboardStatus
    case shares
    case pause
    case resume
    // A forced stop, and a creation's end, turn the machine off at once (ADR-0060, ADR-0063).
    case powerOff
}

public enum WorkerReply: Codable, Sendable {
    case screenshot(Screenshot)
    case displayState(DisplayState)
    case displayWait(DisplayWait)
    case displayResize(DisplayResizeResult)
    case guest(GuestReply)
    case guestAgentWait(GuestAgentWait)
    case agentStatus(GuestAgentStatus)
    case clipboardStatus(ClipboardStatus)
    case shares([ShareStatus])
    case log(String)
    case snapshot(isWhole: Bool)
    case done
    case failure(ServiceError)
    case rejected(String)
}
