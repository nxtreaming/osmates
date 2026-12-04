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
    // Taken only from the machine's current worker (ADR-0078).
    func report(_ report: WorkerReport, for id: VirtualMachineID) async throws
    // How far a macOS installation is, from 0 to 1.
    func reportProgress(_ fraction: Double, for id: VirtualMachineID) async throws
    // Where a macOS creation's set-up is, as its worker `worker` says (ADR-0080).
    func reportStep(_ step: CreationStep, worker: Int32, for id: VirtualMachineID) async throws
    // What a macOS set-up's guest did not set of its locale, which the staged machine keeps (ADR-0125).
    func reportSetUp(_ notSet: MacOSLocale.NotSet, worker: Int32, for id: VirtualMachineID) async throws
    // What the worker saw of the guest: its agent coming and going, the login screen, prompts.
    func record(_ event: VirtualMachineEvent.Kind, for id: VirtualMachineID) async throws
    // A program's request in the guest, relayed by the machine's current worker `worker`. Nil once osmatesd answered
    // through `MachineControl.answerGuest`, as a revert and a restart do before the machine goes (ADR-0131).
    func guestAsks(_ call: GuestHostCall, worker: Int32, for id: VirtualMachineID) async throws -> GuestHostAnswer?
    // The machine's credential routes once its filtered network is up, with `gateway` the address its guest reaches the
    // Mac at, which the leaf names for its revocation list; nil without grants. Asked again on a new network and
    // after a rejoin (ADR-0160).
    func credentialRoutes(gateway: IPAddress, worker: Int32, for id: VirtualMachineID) async throws
        -> CredentialRoutes?
    // The filter of the machine's current worker connected from `sourcePort` to the machine's listener with a guest's
    // flow to `host`.
    func admitCredentialFlow(sourcePort: UInt16, host: CredentialHost, worker: Int32, for id: VirtualMachineID)
        async throws
    // A view osmatesd opened ended in the machine's current worker `worker`, and why (ADR-0174).
    func remoteViewEnded(_ view: UUID, _ end: RemoteViewEnd, worker: Int32, for id: VirtualMachineID) async throws
}

public struct WorkerReport: Codable, Hashable, Sendable {
    public var state: VirtualMachineState
    public var detail: String?
    // Why a paused machine holds its guest, and what a stopping one waits for (ADR-0060).
    public var pauseReason: PauseReason?
    public var shutdownWait: ShutdownWait?
    // Why a failed start failed, which osmatesd words with what only it knows (ADR-0104).
    public var startFailure: StartFailure?
    public var worker: Int32
    // The worker ends with this report, as with a machine it could not stop that is still starting (ADR-0078).
    public var endsWorker: Bool
    // Why saved memory did not load, which leaves the machine stopped for osmatesd to start from its disk (ADR-0079).
    public var restoreFailure: String?
    // What a suspended machine saved (ADR-0064).
    public var suspension: Suspension?
    // The sound streams the worker built for a run on Virtualization.framework, its source included (ADR-0144 point 8).
    public var frameworkSound: FrameworkSound?

    public init(
        _ state: VirtualMachineState, detail: String? = nil, pauseReason: PauseReason? = nil,
        shutdownWait: ShutdownWait? = nil, startFailure: StartFailure? = nil, worker: Int32,
        endsWorker: Bool = false, restoreFailure: String? = nil, suspension: Suspension? = nil,
        frameworkSound: FrameworkSound? = nil
    ) {
        self.state = state
        self.detail = detail
        self.pauseReason = pauseReason
        self.shutdownWait = shutdownWait
        self.startFailure = startFailure
        self.worker = worker
        self.endsWorker = endsWorker
        self.restoreFailure = restoreFailure
        self.suspension = suspension
        self.frameworkSound = frameworkSound
    }
}

public struct MachineAssignment: Codable, Hashable, Sendable {
    // The worker installs a creation's system and ends with the creation (ADR-0063).
    public struct Installation: Codable, Hashable, Sendable {
        // A macOS set-up's last step, which a rejoin carries to a restarted osmatesd (ADR-0080).
        public var setUpStep: CreationStep?

        public init(setUpStep: CreationStep? = nil) {
            self.setUpStep = setUpStep
        }

        public var setsUpMacOS: Bool { setUpStep != nil }
    }

    public var spec: VirtualMachineSpec
    // The bundle's `worker.lock`, which the worker holds from before it builds the machine until it exits: a library
    // machine's, or an installation's staging bundle's (ADR-0063, ADR-0093 point 14).
    public var lock: URL?
    // Set when the machine joins a network that the supervisor owns (`NetworkOwnership.daemon`).
    public var sharedNetwork: NetworkLease?
    // Folders no share may hold or be inside, as osmatesd has them: OSMates' own (ADR-0043, ADR-0098).
    public var protectedFolders: [URL]
    // OSMates' own discs in the library, by their exact paths, which a required drive may hold (ADR-0152).
    public var ownDiscs: [URL]
    // The machine's copy of an ISO in its bundle, which drive 1, the person's, may hold inside the library (ADR-0204).
    public var copiedDisc: URL?
    // Where Virtualization.framework's clones of the run's discs go, inside OSMates' own folders, which no share
    // reaches: the bundle's `discs`, or a spec file's machine's folder in OSMates' caches. Nil clones none (ADR-0152).
    public var discClones: URL?
    // The machine's disk was never written, so it boots only from its disc: one that does not go in fails the start
    // as a required one does, and its record stays (ADR-0204).
    public var startsFromDisc: Bool
    public var installation: Installation?
    // False: the worker builds the machine's window without showing it (ADR-0071).
    public var opensWindow: Bool
    // The agent's lease the window shows, which a worker hands a restarted osmatesd (ADR-0077 point 9).
    public var control: MachineLease?
    public var canUndo: Bool
    // A run's throwaway clone osmatesd kept for the person after its run, also once its lease ended (ADR-0085).
    public var keptForThePerson: Bool
    // Why a rejoin has no lease on the machine's shared network; the next rejoin makes the network again (ADR-0078).
    public var networkProblem: HostNetworkProblem?
    // What the guest agent hears on each connection, stripped already while programs in the guest may not ask
    // (ADR-0131).
    public var guestNotice: GuestNotice?
    // This Mac's macOS as osmatesd read it, which the worker's gates follow (ADR-0221).
    public var macOS: HostMacOS

    public init(
        spec: VirtualMachineSpec, lock: URL? = nil, sharedNetwork: NetworkLease? = nil, protectedFolders: [URL] = [],
        installation: Installation? = nil, opensWindow: Bool = true, control: MachineLease? = nil,
        canUndo: Bool = false, keptForThePerson: Bool = false, networkProblem: HostNetworkProblem? = nil,
        guestNotice: GuestNotice? = nil, ownDiscs: [URL] = [], copiedDisc: URL? = nil, discClones: URL? = nil,
        startsFromDisc: Bool = false, macOS: HostMacOS = .everyFeature
    ) {
        self.spec = spec
        self.lock = lock
        self.sharedNetwork = sharedNetwork
        self.protectedFolders = protectedFolders
        self.ownDiscs = ownDiscs
        self.copiedDisc = copiedDisc
        self.discClones = discClones
        self.startsFromDisc = startsFromDisc
        self.installation = installation
        self.opensWindow = opensWindow
        self.control = control
        self.canUndo = canUndo
        self.keptForThePerson = keptForThePerson
        self.networkProblem = networkProblem
        self.guestNotice = guestNotice
        self.macOS = macOS
    }

    public var isInstallation: Bool { installation != nil }
}
