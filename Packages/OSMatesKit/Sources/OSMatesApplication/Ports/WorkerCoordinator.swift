import Foundation
import OSMatesDomain

// The conversation between a worker and the supervisor that launched it.
public protocol WorkerCoordinator: Sendable {
    // Called once by a newly launched worker, which hands over `control` for the supervisor to reach the
    // machine. Returns the machine to run and, for a machine on a shared network, the lease on that network.
    func checkIn(_ id: VirtualMachineID, worker: Int32, control: any MachineControl) async throws -> MachineAssignment
    // Called by a worker whose connection to the supervisor was interrupted, for example because `osmatesd`
    // restarted. A supervisor that no longer knows the machine adopts it, an installation only while its creation is
    // live; otherwise it throws `ServiceError.installationEnded` (ADR-0063). Returns the machine's assignment; its
    // `sharedNetwork` differs from `assignment.sharedNetwork` when the supervisor had to create the network
    // again, and the worker then moves the machine to the new network.
    func rejoin(
        _ assignment: MachineAssignment,
        state: VirtualMachineState,
        worker: Int32,
        control: any MachineControl
    ) async throws -> MachineAssignment
    // `pauseReason` says why a paused machine holds its guest, and `shutdownWait` what a stopping one waits for
    // (ADR-0060).
    func report(
        _ state: VirtualMachineState, detail: String?, pauseReason: PauseReason?, shutdownWait: ShutdownWait?,
        for id: VirtualMachineID
    ) async throws
    // How far a macOS installation is, from 0 to 1.
    func reportProgress(_ fraction: Double, for id: VirtualMachineID) async throws
    // What the worker saw of the guest: its agent coming and going, the login screen, prompts.
    func record(_ event: VirtualMachineEvent.Kind, for id: VirtualMachineID) async throws
}

public struct MachineAssignment: Codable, Hashable, Sendable {
    // The worker installs a creation's system, holds `lock` until it ends and ends with the creation (ADR-0063).
    public struct Installation: Codable, Hashable, Sendable {
        public var lock: URL

        public init(lock: URL) {
            self.lock = lock
        }
    }

    public var spec: VirtualMachineSpec
    // Set when the machine joins a network that the supervisor owns (`NetworkOwnership.daemon`).
    public var sharedNetwork: NetworkLease?
    // Folders no share may hold or be inside, as osmatesd has them: the machine library and the image cache
    // (ADR-0043).
    public var protectedFolders: [URL]
    public var installation: Installation?
    // False: the worker builds the machine's window without showing it (ADR-0071).
    public var opensWindow: Bool
    // The agent's lease the window shows, which a worker hands a restarted osmatesd (ADR-0077 point 9).
    public var control: MachineLease?
    public var canUndo: Bool

    public init(
        spec: VirtualMachineSpec, sharedNetwork: NetworkLease? = nil, protectedFolders: [URL] = [],
        installation: Installation? = nil, opensWindow: Bool = true, control: MachineLease? = nil,
        canUndo: Bool = false
    ) {
        self.spec = spec
        self.sharedNetwork = sharedNetwork
        self.protectedFolders = protectedFolders
        self.installation = installation
        self.opensWindow = opensWindow
        self.control = control
        self.canUndo = canUndo
    }

    public var isInstallation: Bool { installation != nil }
}
